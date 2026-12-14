#!/usr/bin/env bash
# Applies every migration to a throwaway database and checks quote_price()
# against the published pricelist totals. Requires Postgres — a local
# cluster, or a service container reachable through the PG* environment.
set -euo pipefail

DB="${1:-spotless_verify}"
PSQL="psql -v ON_ERROR_STOP=1 -q"
# Match hosted Supabase: extension functions live outside public, while SQL
# sessions can resolve them. SECURITY DEFINER routines keep their own paths.
export PGOPTIONS="${PGOPTIONS:+$PGOPTIONS }-c search_path=public,extensions"

# Two ways to reach a superuser. On a developer machine Postgres runs locally
# and the way in is the `postgres` system account. In CI it is a service
# container over TCP, where no such account exists to sudo to — so PGHOST being
# set means "the PG* environment already points at a superuser, just run psql".
if [ -n "${PGHOST:-}" ]; then
  as_super() { "$@"; }
else
  as_super() { sudo -u postgres "$@"; }
fi

as_super dropdb --if-exists "$DB"
as_super createdb "$DB"

# Supabase provides auth.uid() at runtime. Stub it so RLS policies compile
# locally; the real thing is supplied by Supabase in every deployed
# environment. This stub exists only for verification and is not a migration.
as_super $PSQL -d "$DB" <<'SQL'
create schema if not exists auth;
create schema if not exists extensions;
create extension if not exists "uuid-ossp" with schema extensions;
set search_path=public,extensions;

-- Exercise access controls with Supabase-like client and server roles. These
-- are cluster roles, so a second verification run must reuse them.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    create role anon nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    create role authenticated nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    create role service_role nologin bypassrls;
  end if;
end $$;
grant usage on schema extensions to anon,authenticated,service_role;

-- Model both PUBLIC's default EXECUTE and explicit client-role defaults.
-- Migration 0007 must revoke both sources of privilege.
alter default privileges in schema public
  grant execute on functions to anon, authenticated, service_role;

-- Minimal stand-in for Supabase's auth.users, enough for the FK and the signup
-- trigger in 0004 to be exercised. The real table has many more columns.
create table if not exists auth.users (
  id                 uuid primary key default gen_random_uuid(),
  email              text unique,
  raw_user_meta_data jsonb not null default '{}'::jsonb,
  created_at         timestamptz not null default now()
);

create or replace function auth.uid() returns uuid language sql stable as $f$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
$f$;
SQL

for f in supabase/migrations/*.sql; do
  echo "  applying $(basename "$f")"
  as_super $PSQL -d "$DB" -f "$f"
done
echo "  all migrations applied"

as_super $PSQL -d "$DB" -f scripts/verify-function-paths.sql

# Historical Storage migrations intentionally skip the provider-owned schema
# on bare Postgres. Add only the metadata model after those migrations.
as_super $PSQL -d "$DB" <<'SQL'
-- Metadata-only model of the provider-owned Storage catalog. This is only
-- the disposable verifier; deployed migrations never create Storage tables.
create schema if not exists storage;
create table storage.objects (
 id uuid primary key default gen_random_uuid(),bucket_id text not null,name text not null,
 archived_at timestamptz,is_delete_marker boolean not null default false,
 unique(bucket_id,name)
);

SQL

# Explicit workflow conflicts must never masquerade as transaction retries.
as_super $PSQL -d "$DB" -f scripts/verify-stale-review-conflicts.sql

# Run the actual generated preview fixture against the still-empty verifier.
# It checks prerequisites, role records and backup consent, then rolls back.
node scripts/check-node.mjs
node --experimental-strip-types scripts/verify-preview-setup.ts | as_super $PSQL -d "$DB"

# --- golden check: quote_price() must reproduce the published pricelist ------
echo "  checking quote_price() against the 9 Aug 2026 pricelist"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  r record; v_actual integer; v_fail integer := 0; v_ok integer := 0;
begin
  for r in select * from (values
    (1,1,15700,25800,32400),(2,1,17700,29200,36300),(2,2,19900,32800,40800),
    (3,2,21900,36200,44700),(3,3,24100,39800,49200),(4,2,23900,39600,48600),
    (4,3,26100,43200,53100),(5,3,28100,46600,57000),(6,4,32300,53600,65400)
  ) as t(beds,baths,std,deep,mio) loop
    select total_cents into v_actual from quote_price('standard','one_time',r.beds,r.baths);
    if v_actual = r.std then v_ok := v_ok+1; else v_fail := v_fail+1;
      raise warning 'standard %bd/%ba: got %, want %', r.beds,r.baths,v_actual,r.std; end if;
    select total_cents into v_actual from quote_price('deep','one_time',r.beds,r.baths);
    if v_actual = r.deep then v_ok := v_ok+1; else v_fail := v_fail+1;
      raise warning 'deep %bd/%ba: got %, want %', r.beds,r.baths,v_actual,r.deep; end if;
    select total_cents into v_actual from quote_price('move_in_out','one_time',r.beds,r.baths);
    if v_actual = r.mio then v_ok := v_ok+1; else v_fail := v_fail+1;
      raise warning 'move_in_out %bd/%ba: got %, want %', r.beds,r.baths,v_actual,r.mio; end if;
  end loop;

  -- a service/frequency pair that does not exist must raise, not quote $0
  begin
    perform * from quote_price('move_in_out','weekly',3,2);
    v_fail := v_fail + 1;
    raise warning 'move_in_out/weekly returned a quote instead of raising';
  exception when sqlstate 'P0001' then v_ok := v_ok + 1;
  end;

  raise notice '% passed, % failed', v_ok, v_fail;
  if v_fail > 0 then raise exception '% price book assertions failed', v_fail; end if;
end $$;
SQL
echo "  price book verified"

# --- extras catalog (0027) ---------------------------------------------------
# Additive extras live in later migrations, not a rewrite of 0002. Lock the
# blinds / high dusting row against the TypeScript PRICE_BOOK_EXTRAS constant.
echo "  checking price_book_extras catalog"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_row price_book_extras%rowtype;
  v_fail integer := 0;
begin
  select * into v_row from price_book_extras where item_key = 'blinds_high_dusting';
  if not found then
    raise exception 'blinds_high_dusting extra is missing';
  end if;
  if v_row.name <> 'Blinds / High Dusting' then v_fail := v_fail+1;
    raise warning 'blinds name: got %, want Blinds / High Dusting', v_row.name; end if;
  if v_row.price_cents <> 3000 then v_fail := v_fail+1;
    raise warning 'blinds price: got %, want 3000', v_row.price_cents; end if;
  if v_row.unit_label <> 'flat' then v_fail := v_fail+1;
    raise warning 'blinds unit: got %, want flat', v_row.unit_label; end if;
  if v_row.clean_minutes <> 20 then v_fail := v_fail+1;
    raise warning 'blinds minutes: got %, want 20', v_row.clean_minutes; end if;
  if v_row.sort_order <> 11 then v_fail := v_fail+1;
    raise warning 'blinds sort: got %, want 11', v_row.sort_order; end if;
  if v_fail > 0 then raise exception '% extras catalog assertions failed', v_fail; end if;
  raise notice 'extras catalog passed';
end $$;
SQL
echo "  extras catalog verified"

# --- billing invariants (0006) ----------------------------------------------
# The money rules that lib/billing/amounts.ts assumes. If these and the
# TypeScript ever disagree, the database is right and the tests are wrong.
echo "  checking billing invariants"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_inv uuid; v_bal integer; v_fail integer := 0;
begin
  insert into customers (first_name, last_name) values ('Verify','Only')
    returning id into v_cust;
  insert into invoices (customer_id, subtotal_cents, tip_cents, total_cents)
    values (v_cust, 17000, 2000, 19000) returning id into v_inv;

  -- balance_cents = total - paid + refunded, generated, never hand-written
  select balance_cents into v_bal from invoices where id = v_inv;
  if v_bal <> 19000 then v_fail := v_fail+1;
    raise warning 'unpaid balance: got %, want 19000', v_bal; end if;

  update invoices set amount_paid_cents = 19000 where id = v_inv;
  select balance_cents into v_bal from invoices where id = v_inv;
  if v_bal <> 0 then v_fail := v_fail+1;
    raise warning 'paid balance: got %, want 0', v_bal; end if;

  -- a refund RESTORES balance rather than shrinking the invoice
  update invoices set refunded_cents = 19000 where id = v_inv;
  select balance_cents into v_bal from invoices where id = v_inv;
  if v_bal <> 19000 then v_fail := v_fail+1;
    raise warning 'refunded balance: got %, want 19000', v_bal; end if;

  begin
    update invoices set refunded_cents = 19001 where id = v_inv;
    v_fail := v_fail+1; raise warning 'refund beyond captured was accepted';
  exception when check_violation then null; end;

  -- autopay cannot be enabled without recorded consent
  begin
    update customers set autopay_enabled = true where id = v_cust;
    v_fail := v_fail+1; raise warning 'autopay without consent was accepted';
  exception when check_violation then null; end;
  update customers set autopay_enabled = true, autopay_authorized_at = now()
    where id = v_cust;

  -- one default card per customer, enforced against the click race
  insert into payment_methods (customer_id, stripe_payment_method_id, last4, is_default)
    values (v_cust, 'pm_verify_a', '4242', true);
  begin
    insert into payment_methods (customer_id, stripe_payment_method_id, last4, is_default)
      values (v_cust, 'pm_verify_b', '1881', true);
    v_fail := v_fail+1; raise warning 'second default card was accepted';
  exception when unique_violation then null; end;

  -- the webhook dedupe guarantee
  insert into stripe_events (id, type) values ('evt_verify', 'checkout.session.completed');
  begin
    insert into stripe_events (id, type) values ('evt_verify', 'checkout.session.completed');
    v_fail := v_fail+1; raise warning 'duplicate webhook event was accepted';
  exception when unique_violation then null; end;

  if v_fail > 0 then raise exception '% billing assertions failed', v_fail; end if;
  raise notice 'billing invariants passed';
end $$;
SQL
echo "  billing verified"

# --- money mutations (0006) --------------------------------------------------
# record_payment / record_refund / record_autocharge_failure are the only paths
# that move money, and both of their callers can fire twice for the same event.
# These assertions are the proof that the second call is a no-op.
echo "  checking money mutations"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_inv uuid; v_pay uuid; v_again uuid;
  v_paid integer; v_tip integer; v_total integer; v_bal integer; v_credit integer;
  v_status invoice_status; v_attempts integer; v_fail integer := 0;
begin
  insert into customers (first_name, last_name) values ('Money','Path')
    returning id into v_cust;
  insert into invoices (customer_id, status, subtotal_cents, total_cents, due_on)
    values (v_cust, 'sent', 17000, 17000, current_date - 1) returning id into v_inv;

  -- a capture with a tip settles the invoice and folds the tip into the total
  v_pay := record_payment(v_inv, 19000, 2000, 'pi_money_1', 'ch_money_1', null, false, 'card');
  if v_pay is null then v_fail := v_fail+1; raise warning 'first capture returned null'; end if;

  select amount_paid_cents, tip_cents, total_cents, balance_cents, status
    into v_paid, v_tip, v_total, v_bal, v_status from invoices where id = v_inv;
  if v_paid <> 19000 then v_fail := v_fail+1; raise warning 'paid: got %, want 19000', v_paid; end if;
  if v_tip  <> 2000  then v_fail := v_fail+1; raise warning 'tip: got %, want 2000', v_tip; end if;
  if v_total<> 19000 then v_fail := v_fail+1; raise warning 'total: got %, want 19000', v_total; end if;
  if v_bal  <> 0     then v_fail := v_fail+1; raise warning 'balance: got %, want 0', v_bal; end if;
  if v_status <> 'paid' then v_fail := v_fail+1; raise warning 'status: got %, want paid', v_status; end if;

  -- THE REPLAY: the same payment_intent must not be applied twice
  v_again := record_payment(v_inv, 19000, 2000, 'pi_money_1', 'ch_money_1', null, false, 'card');
  if v_again is not null then v_fail := v_fail+1; raise warning 'replayed webhook created a second payment'; end if;
  select amount_paid_cents, tip_cents into v_paid, v_tip from invoices where id = v_inv;
  if v_paid <> 19000 or v_tip <> 2000 then
    v_fail := v_fail+1; raise warning 'replay moved the money: paid %, tip %', v_paid, v_tip; end if;

  -- the same idempotency key must not be applied twice either
  perform record_payment(v_inv, 100, 0, null, null, 'autocharge:x:1', true, 'card');
  v_again := record_payment(v_inv, 100, 0, null, null, 'autocharge:x:1', true, 'card');
  if v_again is not null then v_fail := v_fail+1; raise warning 'replayed idempotency key created a second payment'; end if;

  -- a goodwill refund gives money back WITHOUT making it owed again. The
  -- gross figures still move, so reporting is untouched; the matching credit
  -- is what stops the sweep charging the customer for our own apology.
  -- (This invoice is already 100 overpaid from the idempotency-key capture
  -- above, so the balance stays at -100 rather than returning to 0.)
  perform record_refund('pi_money_1', 5000, 're_money_1', null, 'sorry about the shower',
                        'goodwill');
  select refunded_cents, credit_cents, balance_cents, status
    into v_paid, v_credit, v_bal, v_status from invoices where id = v_inv;
  if v_paid <> 5000 then v_fail := v_fail+1; raise warning 'refunded: got %, want 5000', v_paid; end if;
  if v_credit <> 5000 then v_fail := v_fail+1; raise warning 'credit: got %, want 5000', v_credit; end if;
  if v_bal <> -100 then v_fail := v_fail+1; raise warning 'balance after goodwill: got %, want -100', v_bal; end if;
  if v_status <> 'paid' then v_fail := v_fail+1; raise warning 'status after goodwill: got %, want paid', v_status; end if;

  -- refunds are idempotent on the Stripe refund id
  v_again := record_refund('pi_money_1', 5000, 're_money_1', null, null);
  if v_again is not null then v_fail := v_fail+1; raise warning 'replayed refund applied twice'; end if;
  select credit_cents into v_credit from invoices where id = v_inv;
  if v_credit <> 5000 then v_fail := v_fail+1;
    raise warning 'a replayed refund credited twice: %', v_credit; end if;

  -- and cannot exceed what that payment captured
  begin
    perform record_refund('pi_money_1', 14001, 're_money_2', null, null);
    v_fail := v_fail+1; raise warning 'over-refund of a payment was accepted';
  exception when others then null; end;

  -- a failed auto-charge spends exactly one attempt
  select attempt_count into v_attempts from invoices where id = v_inv;
  perform record_autocharge_failure(v_inv, 'Your card was declined.', now() + interval '1 day');
  select attempt_count into v_attempts from invoices where id = v_inv;
  if v_attempts <> 1 then v_fail := v_fail+1; raise warning 'attempts: got %, want 1', v_attempts; end if;

  -- a draft is never resettled into 'sent' by a money movement
  declare v_draft uuid;
  begin
    insert into invoices (customer_id, status, subtotal_cents, total_cents)
      values (v_cust, 'draft', 5000, 5000) returning id into v_draft;
    perform resettle_invoice(v_draft);
    select status into v_status from invoices where id = v_draft;
    if v_status <> 'draft' then v_fail := v_fail+1; raise warning 'draft was resettled to %', v_status; end if;
  end;

  if v_fail > 0 then raise exception '% money-path assertions failed', v_fail; end if;
  raise notice 'money mutations passed';
end $$;
SQL
echo "  money paths verified"

# --- the business calendar (0008) -------------------------------------------
# `resettle_invoice` used to decide overdue with `current_date`, which is the
# SESSION's date. On a UTC server that rolled an invoice to overdue at 7pm the
# previous evening in Dallas. The session zone is deliberately set to two very
# different values below: the answer must not move.
echo "  checking the business calendar"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_inv uuid; v_status invoice_status; v_fail integer := 0;
  v_today date; v_utc_today date;
begin
  insert into customers (first_name, last_name) values ('Calendar','Check')
    returning id into v_cust;

  -- Due TODAY in Dallas. Not overdue, in any session zone.
  insert into invoices (customer_id, status, subtotal_cents, total_cents, due_on)
    values (v_cust, 'sent', 17000, 17000, business_today()) returning id into v_inv;

  set local timezone = 'UTC';
  perform resettle_invoice(v_inv);
  select status into v_status from invoices where id = v_inv;
  if v_status <> 'sent' then v_fail := v_fail+1;
    raise warning 'due today read as % with the session in UTC', v_status; end if;

  set local timezone = 'America/Chicago';
  perform resettle_invoice(v_inv);
  select status into v_status from invoices where id = v_inv;
  if v_status <> 'sent' then v_fail := v_fail+1;
    raise warning 'due today read as % with the session in Chicago', v_status; end if;

  -- Far enough east that the session date is tomorrow while Dallas is still
  -- on today. This is the case a `current_date` comparison gets wrong.
  set local timezone = 'Pacific/Auckland';
  perform resettle_invoice(v_inv);
  select status into v_status from invoices where id = v_inv;
  if v_status <> 'sent' then v_fail := v_fail+1;
    raise warning 'due today read as % with the session in Auckland', v_status; end if;
  reset timezone;

  -- Yesterday in Dallas really is overdue, and stays overdue everywhere.
  update invoices set due_on = business_today() - 1 where id = v_inv;
  set local timezone = 'UTC';
  perform resettle_invoice(v_inv);
  select status into v_status from invoices where id = v_inv;
  if v_status <> 'overdue' then v_fail := v_fail+1;
    raise warning 'a day past due read as %', v_status; end if;
  reset timezone;

  -- And business_today() itself does not follow the session.
  set local timezone = 'Pacific/Auckland';
  v_today := business_today();
  set local timezone = 'UTC';
  v_utc_today := business_today();
  reset timezone;
  if v_today <> v_utc_today then v_fail := v_fail+1;
    raise warning 'business_today() moved with the session: % vs %', v_today, v_utc_today; end if;

  if v_fail > 0 then raise exception '% calendar assertions failed', v_fail; end if;
  raise notice 'business calendar passed';
end $$;
SQL
echo "  business calendar verified"

# --- saved cards (0009) ------------------------------------------------------
# The replay case that the first attempt at this fix got wrong: with TWO cards
# on file, redelivering the DEFAULT card's attach event used to clear its own
# default flag, leaving a customer with saved cards, autopay on, and nothing
# for the sweep to charge.
echo "  checking saved cards"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_other uuid; v_default text; v_fail integer := 0;
  v_is_default boolean; v_count integer;
begin
  insert into customers (first_name, last_name, autopay_enabled, autopay_authorized_at)
    values ('Cards','Onfile', true, now()) returning id into v_cust;

  -- The first card becomes the default, so a customer who has just added one
  -- and switched autopay on is chargeable with no second, invisible step.
  if save_payment_method(v_cust, 'pm_a', 'visa', '4242', 12, 2030) is not true then
    v_fail := v_fail+1; raise warning 'the first card did not become the default'; end if;

  -- The second does not steal the position.
  if save_payment_method(v_cust, 'pm_b', 'visa', '1881', 1, 2031) is not false then
    v_fail := v_fail+1; raise warning 'the second card took the default'; end if;

  -- THE BUG. Stripe redelivers A's attach event. A must stay default.
  if save_payment_method(v_cust, 'pm_a', 'visa', '4242', 12, 2030) is not true then
    v_fail := v_fail+1; raise warning 'replaying the default card cleared its default'; end if;
  select is_default into v_is_default from payment_methods where stripe_payment_method_id = 'pm_a';
  if not v_is_default then v_fail := v_fail+1;
    raise warning 'card A is no longer the default after its own replay'; end if;

  -- Replaying the NON-default card must not promote it either.
  if save_payment_method(v_cust, 'pm_b', 'visa', '1881', 1, 2031) is not false then
    v_fail := v_fail+1; raise warning 'replaying the non-default card promoted it'; end if;

  -- Exactly one default, always.
  select count(*) into v_count from payment_methods
    where customer_id = v_cust and is_default and detached_at is null;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'expected exactly one default card, found %', v_count; end if;

  -- A metadata update (a card re-issued with a new expiry) keeps the default
  -- and actually updates the metadata.
  perform save_payment_method(v_cust, 'pm_a', 'visa', '4242', 6, 2032);
  select is_default into v_is_default from payment_methods where stripe_payment_method_id = 'pm_a';
  if not v_is_default then v_fail := v_fail+1;
    raise warning 'a metadata update cleared the default'; end if;
  if not exists (select 1 from payment_methods
                 where stripe_payment_method_id = 'pm_a' and exp_year = 2032) then
    v_fail := v_fail+1; raise warning 'the metadata update did not apply'; end if;

  -- Detaching the default promotes the remaining card rather than leaving
  -- the customer unchargeable.
  v_default := detach_payment_method('pm_a');
  if v_default is distinct from 'pm_b' then v_fail := v_fail+1;
    raise warning 'detaching the default promoted % instead of pm_b', v_default; end if;
  if exists (select 1 from payment_methods
             where stripe_payment_method_id = 'pm_a' and detached_at is null) then
    v_fail := v_fail+1; raise warning 'the detached card is still active'; end if;

  -- Replacement: a new card arrives while B holds the default. B keeps it.
  if save_payment_method(v_cust, 'pm_c', 'amex', '0005', 3, 2033) is not false then
    v_fail := v_fail+1; raise warning 'a replacement card seized the default'; end if;

  -- Re-attaching a previously detached card does not seize the default back.
  if save_payment_method(v_cust, 'pm_a', 'visa', '4242', 6, 2032) is not false then
    v_fail := v_fail+1; raise warning 're-attaching an old card seized the default'; end if;

  -- Detaching a NON-default card leaves the default where it is.
  v_default := detach_payment_method('pm_c');
  if v_default is distinct from 'pm_b' then v_fail := v_fail+1;
    raise warning 'detaching a non-default card moved the default to %', v_default; end if;

  -- Detaching an unknown card is a no-op, not an error.
  if detach_payment_method('pm_never_seen') is not null then
    v_fail := v_fail+1; raise warning 'detaching an unmirrored card returned a default'; end if;

  -- THE LAST CARD. Consent is WITHDRAWN with it (0013): an authorisation to
  -- charge a card the customer has removed is stale, and stale consent is not
  -- a position to defend a dispute from. The reason is recorded so the screen
  -- can explain itself rather than just showing "Off".
  perform detach_payment_method('pm_b');
  perform detach_payment_method('pm_a');
  if exists (select 1 from payment_methods
             where customer_id = v_cust and detached_at is null) then
    v_fail := v_fail+1; raise warning 'a card survived detaching them all'; end if;
  if not exists (select 1 from customers where id = v_cust
                 and autopay_enabled = false
                 and autopay_authorized_at is null
                 and autopay_ended_at is not null
                 and autopay_ended_reason is not null) then
    v_fail := v_fail+1;
    raise warning 'removing the last card did not withdraw autopay consent'; end if;

  -- And saving a card does NOT resurrect it. Opting back in is a fresh
  -- decision the customer makes; nothing here may make it for them.
  perform save_payment_method(v_cust, 'pm_d', 'visa', '4444', 9, 2034);
  if exists (select 1 from customers where id = v_cust
             and (autopay_enabled or autopay_authorized_at is not null)) then
    v_fail := v_fail+1;
    raise warning 'saving a card silently re-enabled autopay without consent'; end if;

  -- A card moving to a different customer keeps that customer''s default
  -- arrangement intact rather than inheriting the old one''s.
  insert into customers (first_name, last_name) values ('Second','Customer')
    returning id into v_other;
  perform save_payment_method(v_other, 'pm_e', 'visa', '7777', 4, 2035);
  select count(*) into v_count from payment_methods
    where customer_id = v_other and is_default and detached_at is null;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a second customer ended up with % defaults', v_count; end if;

  if v_fail > 0 then raise exception '% saved-card assertions failed', v_fail; end if;
  raise notice 'saved cards passed';
end $$;
SQL
echo "  saved cards verified"

# --- saved cards under concurrency (0009) ------------------------------------
# The single-session assertions above cannot show that the lock is doing
# anything. This runs two real connections that overlap: the first holds a
# transaction open after saving a card, the second saves a different card for
# the same customer while it is held.
#
# With the lock, the second blocks, then sees a default already exists and
# writes itself non-default. Without it, both read "no default yet", both
# claim it, and one of two things happens — two defaults, or a unique
# violation from payment_methods_one_default. Either is a failure here.
echo "  checking saved cards under concurrent saves"
CONCURRENT_CUSTOMER=$(as_super $PSQL -d "$DB" -tAc \
  "insert into customers (first_name, last_name) values ('Concurrent','Save') returning id")

as_super $PSQL -d "$DB" -c "begin;
  select save_payment_method('$CONCURRENT_CUSTOMER', 'pm_race_a', 'visa', '1111', 1, 2030);
  select pg_sleep(2);
  commit;" >/dev/null &
FIRST_SESSION=$!

# Long enough that the first transaction is certainly holding the row.
sleep 0.5
as_super $PSQL -d "$DB" -c \
  "select save_payment_method('$CONCURRENT_CUSTOMER', 'pm_race_b', 'visa', '2222', 1, 2030);" \
  >/dev/null
wait $FIRST_SESSION

as_super $PSQL -d "$DB" <<SQL
do \$\$
declare v_defaults integer; v_cards integer;
begin
  select count(*) into v_defaults from payment_methods
    where customer_id = '$CONCURRENT_CUSTOMER' and is_default and detached_at is null;
  select count(*) into v_cards from payment_methods
    where customer_id = '$CONCURRENT_CUSTOMER' and detached_at is null;
  if v_cards <> 2 then
    raise exception 'concurrent saves stored % cards, want 2', v_cards; end if;
  if v_defaults <> 1 then
    raise exception 'concurrent saves left % default cards, want 1', v_defaults; end if;
  raise notice 'concurrent saves passed';
end \$\$;
SQL
echo "  concurrent saves verified"

# --- webhook event leases (0010) ---------------------------------------------
# 0006's primary key told us an event had been seen. It did not tell us
# whether it had been FINISHED, and the route acknowledged both cases the
# same way — so a retry arriving while the first handler was still running
# was answered "duplicate", Stripe stopped retrying, and if that handler then
# died the payment was never applied.
echo "  checking webhook event leases"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_a uuid := gen_random_uuid();  -- handler A
  v_b uuid := gen_random_uuid();  -- handler B
  v_result text; v_fail integer := 0; v_attempts integer; v_state stripe_event_state;
begin
  -- A first delivery claims.
  if claim_stripe_event('evt_lease_1', 'payment_intent.succeeded', '{}'::jsonb, v_a)
     <> 'claimed' then
    v_fail := v_fail+1; raise warning 'a first delivery did not claim'; end if;

  -- A retry arriving while A holds a live lease is NOT a duplicate. This is
  -- the case that used to be acknowledged and lost.
  v_result := claim_stripe_event('evt_lease_1', 'payment_intent.succeeded', '{}'::jsonb, v_b);
  if v_result <> 'processing' then v_fail := v_fail+1;
    raise warning 'a retry inside the lease reported %, want processing', v_result; end if;

  -- B cannot finish work it does not own, nor release A's claim.
  if finish_stripe_event('evt_lease_1', v_b, 'applied') then
    v_fail := v_fail+1; raise warning 'a non-owner completed another handler''s event'; end if;
  if release_stripe_event('evt_lease_1', v_b) then
    v_fail := v_fail+1; raise warning 'a non-owner released another handler''s claim'; end if;
  select state into v_state from stripe_events where id = 'evt_lease_1';
  if v_state <> 'processing' then v_fail := v_fail+1;
    raise warning 'a non-owner moved the event to %', v_state; end if;

  -- The owner finishes it.
  if not finish_stripe_event('evt_lease_1', v_a, 'applied') then
    v_fail := v_fail+1; raise warning 'the lease owner could not finish its own event'; end if;

  -- Now, and only now, a redelivery is a duplicate — for as long as Stripe
  -- keeps retrying, which is days.
  if claim_stripe_event('evt_lease_1', 'payment_intent.succeeded', '{}'::jsonb, v_b)
     <> 'completed' then
    v_fail := v_fail+1; raise warning 'a redelivery of a finished event was not completed'; end if;

  -- A stale handler waking up after the fact cannot un-finish it.
  if finish_stripe_event('evt_lease_1', v_a, 'applied') then
    v_fail := v_fail+1; raise warning 'a surrendered lease could still finish the event'; end if;

  -- PROCESS TERMINATION. A claims with a one-second lease and never returns.
  perform claim_stripe_event('evt_lease_2', 'checkout.session.completed', '{}'::jsonb, v_a, 1);

  -- A retry BEFORE the lease expires still gets "come back later".
  if claim_stripe_event('evt_lease_2', 'checkout.session.completed', '{}'::jsonb, v_b, 1)
     <> 'processing' then
    v_fail := v_fail+1; raise warning 'a retry before lease expiry was not held off'; end if;

  perform pg_sleep(1.2);

  -- AFTER expiry, the next delivery takes it over rather than being told it
  -- is a duplicate of work that never happened.
  if claim_stripe_event('evt_lease_2', 'checkout.session.completed', '{}'::jsonb, v_b, 60)
     <> 'claimed' then
    v_fail := v_fail+1; raise warning 'an abandoned event was not taken over'; end if;
  select attempts into v_attempts from stripe_events where id = 'evt_lease_2';
  if v_attempts <> 2 then v_fail := v_fail+1;
    raise warning 'takeover recorded % attempts, want 2', v_attempts; end if;

  -- And the handler that died can no longer touch it.
  if finish_stripe_event('evt_lease_2', v_a, 'applied') then
    v_fail := v_fail+1; raise warning 'the dead handler completed an event it had lost'; end if;
  if release_stripe_event('evt_lease_2', v_a) then
    v_fail := v_fail+1; raise warning 'the dead handler released a claim it had lost'; end if;

  -- A DATABASE FAILURE mid-processing: the handler releases, and the retry
  -- picks it up immediately rather than waiting out the lease.
  if not release_stripe_event('evt_lease_2', v_b, 'connection terminated') then
    v_fail := v_fail+1; raise warning 'the owner could not release its own claim'; end if;
  select state into v_state from stripe_events where id = 'evt_lease_2';
  if v_state <> 'failed' then v_fail := v_fail+1;
    raise warning 'a released event is in state %, want failed', v_state; end if;
  if claim_stripe_event('evt_lease_2', 'checkout.session.completed', '{}'::jsonb, v_a, 60)
     <> 'claimed' then
    v_fail := v_fail+1; raise warning 'a released event was not immediately reclaimable'; end if;

  -- The row survives a release, so the audit trail and the attempt count do
  -- too. Deleting it — the old behaviour — lost both.
  select attempts into v_attempts from stripe_events where id = 'evt_lease_2';
  if v_attempts <> 3 then v_fail := v_fail+1;
    raise warning 'attempts after release and reclaim: %, want 3', v_attempts; end if;

  -- OUT OF ORDER: distinct event ids are distinct claims, whatever order
  -- they arrive in.
  if claim_stripe_event('evt_lease_3', 'charge.refunded', '{}'::jsonb, v_b) <> 'claimed' then
    v_fail := v_fail+1; raise warning 'a second distinct event could not be claimed'; end if;

  if v_fail > 0 then raise exception '% webhook lease assertions failed', v_fail; end if;
  raise notice 'webhook leases passed';
end $$;
SQL
echo "  webhook leases verified"

# --- concurrent webhook deliveries (0010) ------------------------------------
# Two connections claiming the same event at the same moment. Exactly one may
# be told to process it; the other must be held off, NOT acknowledged.
echo "  checking concurrent webhook deliveries"
as_super $PSQL -d "$DB" -tAc \
  "select claim_stripe_event('evt_race', 'payment_intent.succeeded', '{}'::jsonb,
                             gen_random_uuid(), 30)" > /tmp/spotless_claim_a.txt &
CLAIM_A=$!
as_super $PSQL -d "$DB" -tAc \
  "select claim_stripe_event('evt_race', 'payment_intent.succeeded', '{}'::jsonb,
                             gen_random_uuid(), 30)" > /tmp/spotless_claim_b.txt &
CLAIM_B=$!
wait $CLAIM_A
wait $CLAIM_B

CLAIMED_COUNT=$(cat /tmp/spotless_claim_a.txt /tmp/spotless_claim_b.txt | grep -c '^claimed$' || true)
HELD_COUNT=$(cat /tmp/spotless_claim_a.txt /tmp/spotless_claim_b.txt | grep -c '^processing$' || true)
rm -f /tmp/spotless_claim_a.txt /tmp/spotless_claim_b.txt

if [ "$CLAIMED_COUNT" != "1" ] || [ "$HELD_COUNT" != "1" ]; then
  echo "  concurrent deliveries: $CLAIMED_COUNT claimed, $HELD_COUNT held — want 1 and 1" >&2
  exit 1
fi
echo "  concurrent deliveries verified"

# --- refund policy (0011) ----------------------------------------------------
# The distinction 0006 did not make: giving money back is not the same as
# deciding it is owed again. Under the old single rule a goodwill refund
# restored the balance, and with autopay on the sweep took it straight back
# off the customer's card — the apology became a second charge.
echo "  checking the refund policy"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_inv uuid; v_refund uuid; v_fail integer := 0;
  v_paid integer; v_ref integer; v_credit integer; v_bal integer; v_net integer;
  v_status invoice_status; v_paused timestamptz; v_settled text;
begin
  ----------------------------------------------------------------------
  -- THE REQUIRED CASE: $170 invoice, paid in full, $50 goodwill credit
  -- and refund. $120 net retained, $0 outstanding, no new charge.
  ----------------------------------------------------------------------
  insert into customers (first_name, last_name, autopay_enabled, autopay_authorized_at)
    values ('Goodwill','Case', true, now()) returning id into v_cust;
  insert into invoices (customer_id, status, subtotal_cents, total_cents, due_on)
    values (v_cust, 'sent', 17000, 17000, business_today()) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_goodwill', 'ch_goodwill', null, false, 'card');

  select balance_cents, status into v_bal, v_status from invoices where id = v_inv;
  if v_bal <> 0 or v_status <> 'paid' then v_fail := v_fail+1;
    raise warning 'paid in full read as balance %, status %', v_bal, v_status; end if;

  perform record_refund('pi_goodwill', 5000, 're_goodwill', null,
                        'goodwill for the missed bathroom', 'goodwill');

  select amount_paid_cents, refunded_cents, credit_cents, balance_cents, status
    into v_paid, v_ref, v_credit, v_bal, v_status from invoices where id = v_inv;
  v_net := v_paid - v_ref;

  if v_net <> 12000 then v_fail := v_fail+1;
    raise warning 'net retained: got %, want 12000', v_net; end if;
  if v_bal <> 0 then v_fail := v_fail+1;
    raise warning 'outstanding after a goodwill refund: got %, want 0', v_bal; end if;
  if v_status <> 'paid' then v_fail := v_fail+1;
    raise warning 'status after a goodwill refund: got %, want paid', v_status; end if;
  if v_credit <> 5000 then v_fail := v_fail+1;
    raise warning 'credit raised: got %, want 5000', v_credit; end if;
  -- Gross figures survive: reporting still sees a 17000 job with 5000 given
  -- back, which is what job costing needs.
  if v_paid <> 17000 or v_ref <> 5000 then v_fail := v_fail+1;
    raise warning 'gross figures moved: paid %, refunded %', v_paid, v_ref; end if;

  -- And the sweep has nothing to find. This is the whole point.
  if exists (select 1 from invoices where id = v_inv and balance_cents > 0) then
    v_fail := v_fail+1; raise warning 'a goodwill refund left a collectible balance'; end if;

  ----------------------------------------------------------------------
  -- FULL goodwill refund: nothing retained, nothing owed.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_full', null, null, false, 'card');
  perform record_refund('pi_full', 17000, 're_full', null, 'clean redone elsewhere', 'goodwill');
  select balance_cents, amount_paid_cents - refunded_cents into v_bal, v_net
    from invoices where id = v_inv;
  if v_bal <> 0 or v_net <> 0 then v_fail := v_fail+1;
    raise warning 'full goodwill refund: balance %, net %', v_bal, v_net; end if;

  ----------------------------------------------------------------------
  -- PARTIAL PAYMENT then a goodwill refund. 17000 job, 10000 paid, 5000
  -- back: they owe 12000 - 5000 = 7000, unchanged by the gesture.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 10000, 0, 'pi_partial', null, null, false, 'card');
  perform record_refund('pi_partial', 5000, 're_partial', null, null, 'goodwill');
  select balance_cents into v_bal from invoices where id = v_inv;
  if v_bal <> 7000 then v_fail := v_fail+1;
    raise warning 'partial payment then goodwill: balance %, want 7000', v_bal; end if;

  ----------------------------------------------------------------------
  -- A TIP refunded. The tip is in the total, so crediting it back leaves
  -- the invoice settled rather than owing the tip again.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 19000, 2000, 'pi_tip', null, null, false, 'card');
  perform record_refund('pi_tip', 2000, 're_tip', null, 'tip added by mistake', 'goodwill');
  select balance_cents, amount_paid_cents - refunded_cents into v_bal, v_net
    from invoices where id = v_inv;
  if v_bal <> 0 then v_fail := v_fail+1;
    raise warning 'refunding a tip left balance %, want 0', v_bal; end if;
  if v_net <> 17000 then v_fail := v_fail+1;
    raise warning 'refunding a tip left net %, want 17000', v_net; end if;

  ----------------------------------------------------------------------
  -- OVERPAYMENT returned. Balance was negative; returning the excess
  -- brings it to zero, and no credit is raised because nothing was
  -- written off.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 20000, 0, 'pi_over', null, null, false, 'card');
  select balance_cents into v_bal from invoices where id = v_inv;
  if v_bal <> -3000 then v_fail := v_fail+1;
    raise warning 'overpaid invoice balance: got %, want -3000', v_bal; end if;

  perform record_refund('pi_over', 3000, 're_over', null, 'returned overpayment', 'overpayment');
  select balance_cents, credit_cents into v_bal, v_credit from invoices where id = v_inv;
  if v_bal <> 0 then v_fail := v_fail+1;
    raise warning 'returning an overpayment left balance %, want 0', v_bal; end if;
  if v_credit <> 0 then v_fail := v_fail+1;
    raise warning 'returning an overpayment raised a credit of %', v_credit; end if;

  -- Returning more than was overpaid is refused: that is a goodwill refund
  -- wearing the wrong label, and would silently make the invoice collectible.
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_notover', null, null, false, 'card');
  begin
    perform record_refund('pi_notover', 5000, 're_notover', null, null, 'overpayment');
    v_fail := v_fail+1; raise warning 'a non-overpayment was returned as one';
  exception when others then null; end;

  ----------------------------------------------------------------------
  -- CORRECTION. Deliberately collectible again — the money is still owed,
  -- it was just taken the wrong way.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_corr', null, null, false, 'card');
  perform record_refund('pi_corr', 17000, 're_corr', null, 'charged the wrong card', 'correction');
  select balance_cents, credit_cents, status into v_bal, v_credit, v_status
    from invoices where id = v_inv;
  if v_bal <> 17000 then v_fail := v_fail+1;
    raise warning 'a correction left balance %, want 17000', v_bal; end if;
  if v_credit <> 0 then v_fail := v_fail+1;
    raise warning 'a correction raised a credit of %', v_credit; end if;

  ----------------------------------------------------------------------
  -- DISPUTE. Balance restored, automatic collection paused.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_disp', null, null, false, 'card');
  perform record_refund('pi_disp', 17000, 're_disp', null, 'customer disputed', 'dispute');
  select balance_cents, autocharge_paused_at into v_bal, v_paused
    from invoices where id = v_inv;
  if v_bal <> 17000 then v_fail := v_fail+1;
    raise warning 'a dispute refund left balance %, want 17000', v_bal; end if;
  if v_paused is null then v_fail := v_fail+1;
    raise warning 'a dispute refund did not pause automatic collection'; end if;
  perform resume_invoice_autocharge(v_inv);
  if exists (select 1 from invoices where id = v_inv and autocharge_paused_at is not null) then
    v_fail := v_fail+1; raise warning 'a collection pause could not be lifted'; end if;

  ----------------------------------------------------------------------
  -- PENDING refunds touch nothing until Stripe says they succeeded.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_pending', null, null, false, 'card');

  v_refund := record_refund('pi_pending', 5000, 're_pending', null, null, 'goodwill', 'pending');
  select refunded_cents, credit_cents into v_ref, v_credit from invoices where id = v_inv;
  if v_ref <> 0 or v_credit <> 0 then v_fail := v_fail+1;
    raise warning 'a pending refund moved money: refunded %, credit %', v_ref, v_credit; end if;

  v_settled := settle_refund('re_pending', 'succeeded');
  if v_settled <> 'succeeded' then v_fail := v_fail+1;
    raise warning 'settling a pending refund reported %', v_settled; end if;
  select refunded_cents, credit_cents into v_ref, v_credit from invoices where id = v_inv;
  if v_ref <> 5000 or v_credit <> 5000 then v_fail := v_fail+1;
    raise warning 'settling did not apply: refunded %, credit %', v_ref, v_credit; end if;

  -- Settling twice is a webhook replay, and a no-op.
  if settle_refund('re_pending', 'succeeded') <> 'unchanged' then v_fail := v_fail+1;
    raise warning 'settling an already-settled refund was not a no-op'; end if;
  select refunded_cents into v_ref from invoices where id = v_inv;
  if v_ref <> 5000 then v_fail := v_fail+1;
    raise warning 'a replayed settlement refunded twice: %', v_ref; end if;

  ----------------------------------------------------------------------
  -- FAILED refunds move nothing, and free the amount up again.
  ----------------------------------------------------------------------
  perform record_refund('pi_pending', 4000, 're_failing', null, null, 'goodwill', 'pending');
  if settle_refund('re_failing', 'failed') <> 'failed' then v_fail := v_fail+1;
    raise warning 'settling a refund as failed reported the wrong outcome'; end if;
  select refunded_cents, credit_cents into v_ref, v_credit from invoices where id = v_inv;
  if v_ref <> 5000 or v_credit <> 5000 then v_fail := v_fail+1;
    raise warning 'a failed refund moved money: refunded %, credit %', v_ref, v_credit; end if;

  -- A refund Stripe never heard of is reported, not invented.
  if settle_refund('re_never_existed', 'succeeded') <> 'unknown' then v_fail := v_fail+1;
    raise warning 'settling an unknown refund did not report unknown'; end if;

  ----------------------------------------------------------------------
  -- A credit on its own — a discount agreed after the fact.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_invoice_credit(v_inv, 2000, 'agreed discount');
  select balance_cents, status into v_bal, v_status from invoices where id = v_inv;
  if v_bal <> 15000 then v_fail := v_fail+1;
    raise warning 'a standalone credit left balance %, want 15000', v_bal; end if;

  if v_fail > 0 then raise exception '% refund-policy assertions failed', v_fail; end if;
  raise notice 'refund policy passed';
end $$;
SQL
echo "  refund policy verified"

# --- payment operations (0012) -----------------------------------------------
# Nothing used to record that a collection attempt was in flight, so anything
# that looked at the invoice saw an unpaid invoice and started another one:
# two Checkout tabs, a repeated submission, or the nightly sweep landing on
# an invoice a customer was in the middle of paying.
# --- refund attribution (0013) ------------------------------------------------
# A refund nobody explained is still fully credited and still never
# re-collected — the money rule from 0011 is unchanged. What 0013 adds is
# honest attribution: recording every unexplained refund as pure goodwill
# hides the ones that were a service failure, and those are the ones a
# marketplace has to be able to see.
echo "  checking refund attribution"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_inv uuid; v_fail integer := 0;
  v_bal integer; v_credit integer; v_service integer; v_goodwill integer;
begin
  insert into customers (first_name, last_name) values ('Attribute','Refund')
    returning id into v_cust;

  ----------------------------------------------------------------------
  -- UNATTRIBUTED (the Stripe-dashboard default): 50/50, fully credited.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_attr_1', null, null, false, 'card');
  perform record_refund('pi_attr_1', 5000, 're_attr_1');   -- kind defaults

  if not exists (select 1 from refunds
                 where stripe_refund_id = 're_attr_1' and kind = 'unattributed') then
    v_fail := v_fail+1; raise warning 'an unstated refund was not recorded as unattributed'; end if;

  select coalesce(sum(amount_cents) filter (where category = 'service_refund'), 0),
         coalesce(sum(amount_cents) filter (where category = 'goodwill'), 0)
    into v_service, v_goodwill
  from invoice_adjustments where invoice_id = v_inv;

  if v_service <> 2500 then v_fail := v_fail+1;
    raise warning 'service share: got %, want 2500', v_service; end if;
  if v_goodwill <> 2500 then v_fail := v_fail+1;
    raise warning 'goodwill share: got %, want 2500', v_goodwill; end if;

  -- The money rule is untouched: fully credited, nothing collectible.
  select credit_cents, balance_cents into v_credit, v_bal from invoices where id = v_inv;
  if v_credit <> 5000 then v_fail := v_fail+1;
    raise warning 'total credit: got %, want 5000', v_credit; end if;
  if v_bal <> 0 then v_fail := v_fail+1;
    raise warning 'an unattributed refund left % collectible, want 0', v_bal; end if;

  -- Replay must not credit either half twice.
  perform record_refund('pi_attr_1', 5000, 're_attr_1');
  select credit_cents into v_credit from invoices where id = v_inv;
  if v_credit <> 5000 then v_fail := v_fail+1;
    raise warning 'a replayed unattributed refund credited twice: %', v_credit; end if;
  if (select count(*) from invoice_adjustments where invoice_id = v_inv) <> 2 then
    v_fail := v_fail+1; raise warning 'a replay produced extra adjustment rows'; end if;

  ----------------------------------------------------------------------
  -- The ODD CENT goes to goodwill, so the service-failure figure — which
  -- is what drives quality work — is never overstated.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_attr_odd', null, null, false, 'card');
  perform record_refund('pi_attr_odd', 501, 're_attr_odd');

  select coalesce(sum(amount_cents) filter (where category = 'service_refund'), 0),
         coalesce(sum(amount_cents) filter (where category = 'goodwill'), 0)
    into v_service, v_goodwill
  from invoice_adjustments where invoice_id = v_inv;
  if v_service <> 250 or v_goodwill <> 251 then v_fail := v_fail+1;
    raise warning 'odd split: service %, goodwill %, want 250/251', v_service, v_goodwill; end if;
  select credit_cents into v_credit from invoices where id = v_inv;
  if v_credit <> 501 then v_fail := v_fail+1;
    raise warning 'odd split lost a cent: credited %, refunded 501', v_credit; end if;

  ----------------------------------------------------------------------
  -- An admin who KNOWS the clean was the problem gets an undiluted number.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_attr_svc', null, null, false, 'card');
  perform record_refund('pi_attr_svc', 5000, 're_attr_svc', null,
                        'bathroom was missed', 'service_refund');

  select coalesce(sum(amount_cents) filter (where category = 'service_refund'), 0),
         coalesce(sum(amount_cents) filter (where category = 'goodwill'), 0)
    into v_service, v_goodwill
  from invoice_adjustments where invoice_id = v_inv;
  if v_service <> 5000 or v_goodwill <> 0 then v_fail := v_fail+1;
    raise warning 'a stated service refund split: service %, goodwill %', v_service, v_goodwill; end if;
  select balance_cents into v_bal from invoices where id = v_inv;
  if v_bal <> 0 then v_fail := v_fail+1;
    raise warning 'a service refund left % collectible, want 0', v_bal; end if;

  ----------------------------------------------------------------------
  -- A stated goodwill refund is still wholly goodwill.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_attr_gw', null, null, false, 'card');
  perform record_refund('pi_attr_gw', 5000, 're_attr_gw', null, 'thanks for your patience',
                        'goodwill');
  select coalesce(sum(amount_cents) filter (where category = 'goodwill'), 0)
    into v_goodwill from invoice_adjustments where invoice_id = v_inv;
  if v_goodwill <> 5000 then v_fail := v_fail+1;
    raise warning 'a stated goodwill refund credited % to goodwill, want 5000', v_goodwill; end if;

  ----------------------------------------------------------------------
  -- The kinds that deliberately stay collectible raise no credit at all.
  ----------------------------------------------------------------------
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;
  perform record_payment(v_inv, 17000, 0, 'pi_attr_corr', null, null, false, 'card');
  perform record_refund('pi_attr_corr', 17000, 're_attr_corr', null, 'wrong card', 'correction');
  select credit_cents, balance_cents into v_credit, v_bal from invoices where id = v_inv;
  if v_credit <> 0 or v_bal <> 17000 then v_fail := v_fail+1;
    raise warning 'a correction credited % and left balance %', v_credit, v_bal; end if;

  if v_fail > 0 then raise exception '% refund-attribution assertions failed', v_fail; end if;
  raise notice 'refund attribution passed';
end $$;
SQL
echo "  refund attribution verified"

echo "  checking payment operations"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_inv uuid; v_other uuid; v_fail integer := 0;
  v_op record; v_count integer;
begin
  insert into customers (first_name, last_name) values ('Collect','Once')
    returning id into v_cust;
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_inv;

  -- TWO CHECKOUT TABS. Same invoice, same balance, same key: the second must
  -- join the first, not open a second chargeable page.
  select * into v_op from begin_payment_operation(v_inv, 'checkout', 'checkout:a:17000:0', 17000);
  if v_op.outcome <> 'started' then v_fail := v_fail+1;
    raise warning 'the first tab reported %', v_op.outcome; end if;
  perform attach_payment_operation('checkout:a:17000:0', 'checkout_session', 'cs_1',
                                   'https://checkout.test/cs_1');

  select * into v_op from begin_payment_operation(v_inv, 'checkout', 'checkout:a:17000:0', 17000);
  if v_op.outcome <> 'existing' then v_fail := v_fail+1;
    raise warning 'the second tab reported %, want existing', v_op.outcome; end if;
  if v_op.redirect_url is distinct from 'https://checkout.test/cs_1' then v_fail := v_fail+1;
    raise warning 'the second tab was not sent to the existing session'; end if;

  -- CHECKOUT OVERLAPPING AUTOCHARGE. Different channel, different Stripe
  -- idempotency key — Stripe would see two unrelated charges. Refused here.
  select * into v_op from begin_payment_operation(v_inv, 'autocharge', 'autocharge:x:1', 17000);
  if v_op.outcome <> 'blocked' then v_fail := v_fail+1;
    raise warning 'the sweep reported % while Checkout was open, want blocked', v_op.outcome; end if;
  if v_op.channel <> 'checkout' then v_fail := v_fail+1;
    raise warning 'the block named the wrong channel: %', v_op.channel; end if;

  -- Exactly one attempt, whatever anyone asked for.
  select count(*) into v_count from payment_operations
    where invoice_id = v_inv and state = 'open';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'expected one open attempt, found %', v_count; end if;

  -- REPEATED SUBMISSION after the first finished. Not a fresh attempt.
  perform resolve_payment_operation('checkout:a:17000:0', 'succeeded');
  select * into v_op from begin_payment_operation(v_inv, 'checkout', 'checkout:a:17000:0', 17000);
  if v_op.outcome <> 'existing' then v_fail := v_fail+1;
    raise warning 'a resubmitted key started a new attempt (%)', v_op.outcome; end if;
  select count(*) into v_count from payment_operations
    where idempotency_key = 'checkout:a:17000:0';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a resubmitted key produced % rows', v_count; end if;

  -- THE SWEEP GOES FIRST. Mirror image: Checkout must be refused while an
  -- off-session charge is outstanding, because we cannot yet know it failed.
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_other;
  perform begin_payment_operation(v_other, 'autocharge', 'autocharge:y:1', 17000);
  select * into v_op from begin_payment_operation(v_other, 'checkout', 'checkout:y:17000:0', 17000);
  if v_op.outcome <> 'blocked' then v_fail := v_fail+1;
    raise warning 'Checkout was allowed alongside an off-session charge'; end if;

  -- A local deadline cannot prove that a provider request failed.
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_other;
  perform begin_payment_operation(v_other, 'checkout', 'checkout:z:17000:0', 17000, 1);
  perform pg_sleep(1.2);
  select * into v_op from begin_payment_operation(v_other, 'autocharge', 'autocharge:z:1', 17000);
  if v_op.outcome <> 'blocked' then v_fail := v_fail+1;
    raise warning 'an expired unresolved attempt allowed another collector (%)', v_op.outcome; end if;
  if not exists (select 1 from payment_operations
                 where idempotency_key = 'checkout:z:17000:0' and state = 'open') then
    v_fail := v_fail+1; raise warning 'the expired unresolved attempt was lost'; end if;
  if (open_payment_operation(v_other)).id is null then v_fail := v_fail+1;
    raise warning 'reconciliation hid the expired unresolved attempt'; end if;
  -- Fixture: provider has now confirmed that no money can move.
  perform resolve_payment_operation('checkout:z:17000:0','failed','Fixture confirmed expired Checkout');
  select * into v_op from begin_payment_operation(v_other,'autocharge','autocharge:z:1',17000);
  if v_op.outcome <> 'started' then v_fail := v_fail+1; raise warning 'confirmed terminal attempt did not release invoice'; end if;

  -- The database, not just the code, enforces one open attempt per invoice.
  begin
    insert into payment_operations (invoice_id, channel, idempotency_key, amount_cents, expires_at)
    values (v_other, 'checkout', 'checkout:z:sneak', 17000, now() + interval '1 hour');
    v_fail := v_fail+1; raise warning 'a second open attempt was inserted directly';
  exception when unique_violation then null; end;

  -- A settled payment closes its attempt, by whichever reference we hold.
  insert into invoices (customer_id, status, subtotal_cents, total_cents)
    values (v_cust, 'sent', 17000, 17000) returning id into v_other;
  perform begin_payment_operation(v_other, 'checkout', 'checkout:w:17000:0', 17000);
  perform attach_payment_operation('checkout:w:17000:0', 'checkout_session', 'cs_w');
  if not settle_payment_operation_by_ref(v_other, 'cs_w') then v_fail := v_fail+1;
    raise warning 'settling by session reference did not close the attempt'; end if;
  if exists (select 1 from payment_operations where idempotency_key = 'checkout:w:17000:0'
             and state <> 'succeeded') then
    v_fail := v_fail+1; raise warning 'the settled attempt is not succeeded'; end if;

  -- Settling something with no attempt behind it is a no-op, not an error:
  -- plenty of payments predate this table.
  if settle_payment_operation_by_ref(v_other, 'cs_never_seen') then v_fail := v_fail+1;
    raise warning 'settling an unknown reference reported success'; end if;

  if v_fail > 0 then raise exception '% payment-operation assertions failed', v_fail; end if;
  raise notice 'payment operations passed';
end $$;
SQL
echo "  payment operations verified"

# --- concurrent collection attempts (0012) -----------------------------------
# Two connections asking to collect the same invoice at the same instant.
# Exactly one may start; the other must be told to join or wait.
echo "  checking concurrent collection attempts"
COLLECT_INVOICE=$(as_super $PSQL -d "$DB" -tAc \
  "with c as (insert into customers (first_name, last_name)
              values ('Race','Collect') returning id)
   insert into invoices (customer_id, status, subtotal_cents, total_cents)
   select id, 'sent', 17000, 17000 from c returning id")

as_super $PSQL -d "$DB" -tAc \
  "select outcome from begin_payment_operation('$COLLECT_INVOICE', 'checkout',
                                               'checkout:race:a', 17000)" \
  > /tmp/spotless_collect_a.txt 2>&1 &
RACE_A=$!
as_super $PSQL -d "$DB" -tAc \
  "select outcome from begin_payment_operation('$COLLECT_INVOICE', 'autocharge',
                                               'autocharge:race:1', 17000)" \
  > /tmp/spotless_collect_b.txt 2>&1 &
RACE_B=$!
wait $RACE_A
wait $RACE_B

STARTED=$(cat /tmp/spotless_collect_a.txt /tmp/spotless_collect_b.txt | grep -c '^started$' || true)
BLOCKED=$(cat /tmp/spotless_collect_a.txt /tmp/spotless_collect_b.txt | grep -c '^blocked$' || true)
rm -f /tmp/spotless_collect_a.txt /tmp/spotless_collect_b.txt

if [ "$STARTED" != "1" ] || [ "$BLOCKED" != "1" ]; then
  echo "  concurrent collection: $STARTED started, $BLOCKED blocked — want 1 and 1" >&2
  exit 1
fi
echo "  concurrent collection verified"

# --- recurring generation (0014) ----------------------------------------------
# A recurring customer is the relationship the business is built on, so the
# two failures that matter both repeat every cycle: a visit generated twice
# is a double booking and a double charge, and a visit never generated is a
# customer in a dirty house. The unique index on (plan, occurrence date) is
# what makes the first impossible.
echo "  checking recurring generation"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_plan uuid; v_cleaner uuid;
  v_job uuid; v_again uuid; v_count integer; v_fail integer := 0;
  v_price integer; v_status job_status; v_freq frequency;
  v_created boolean; v_created_again boolean;
begin
  insert into customers (first_name, last_name) values ('Recur','Ring')
    returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '18 Cedar Bend', 'Plano', '75024', 2, 2) returning id into v_prop;

  insert into recurring_plans (customer_id, property_id, freq, service,
                               agreed_price_cents, estimated_minutes, anchor_date,
                               start_time)
  values (v_cust, v_prop, 'biweekly', 'standard', 15900, 120, date '2026-09-15', '09:30')
  returning id into v_plan;

  -- Generating an occurrence creates exactly one job at the PLAN's rate.
  select job_id, created into v_job, v_created
    from materialise_recurring_job(v_plan, date '2026-09-15',
                                   timestamptz '2026-09-15 14:30:00+00');
  if v_job is null then v_fail := v_fail+1;
    raise warning 'the first generation produced no job'; end if;
  -- 0015: the sweep has to be able to tell a visit it MADE from one it merely
  -- re-saw, or its own counters overstate it fortyfold over a six-week horizon.
  if not v_created then v_fail := v_fail+1;
    raise warning 'the first generation did not report itself as a creation'; end if;

  select price_cents, status, freq into v_price, v_status, v_freq
    from jobs where id = v_job;
  if v_price <> 15900 then v_fail := v_fail+1;
    raise warning 'job priced at %, want the plan rate 15900', v_price; end if;
  if v_status <> 'scheduled' then v_fail := v_fail+1;
    raise warning 'generated job status %, want scheduled', v_status; end if;
  if v_freq <> 'biweekly' then v_fail := v_fail+1;
    raise warning 'generated job freq %, want biweekly', v_freq; end if;

  -- THE GUARANTEE. The sweep runs daily across a six-week horizon, so every
  -- occurrence is seen dozens of times before it happens. All no-ops.
  select job_id, created into v_again, v_created_again
    from materialise_recurring_job(v_plan, date '2026-09-15',
                                   timestamptz '2026-09-15 14:30:00+00');
  if v_again is distinct from v_job then v_fail := v_fail+1;
    raise warning 'regenerating returned % instead of the existing %', v_again, v_job; end if;
  if v_created_again then v_fail := v_fail+1;
    raise warning 're-seeing an existing visit reported itself as a creation'; end if;
  select count(*) into v_count from jobs
    where recurring_plan_id = v_plan and occurrence_date = date '2026-09-15';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'one occurrence produced % jobs', v_count; end if;

  -- The price on an ALREADY GENERATED job is not rewritten when the plan
  -- rate changes. What they agreed to for that visit is what they pay.
  update recurring_plans set agreed_price_cents = 20000 where id = v_plan;
  perform * from materialise_recurring_job(v_plan, date '2026-09-15',
                                           timestamptz '2026-09-15 14:30:00+00');
  select price_cents into v_price from jobs where id = v_job;
  if v_price <> 15900 then v_fail := v_fail+1;
    raise warning 'a plan price change rewrote an existing visit to %', v_price; end if;
  update recurring_plans set agreed_price_cents = 15900 where id = v_plan;

  -- A RESCHEDULE moves the visit without freeing its slot to be regenerated.
  update jobs set scheduled_start = timestamptz '2026-09-16 15:00:00+00' where id = v_job;
  perform * from materialise_recurring_job(v_plan, date '2026-09-15',
                                           timestamptz '2026-09-15 14:30:00+00');
  select count(*) into v_count from jobs where recurring_plan_id = v_plan;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'rescheduling a visit let its original slot regenerate (% jobs)', v_count; end if;

  -- A SKIP cancels the visit and stops it coming back.
  perform * from materialise_recurring_job(v_plan, date '2026-09-29',
                                           timestamptz '2026-09-29 14:30:00+00');
  perform skip_recurring_occurrence(v_plan, date '2026-09-29', 'customer away');
  select status into v_status from jobs
    where recurring_plan_id = v_plan and occurrence_date = date '2026-09-29';
  if v_status <> 'canceled' then v_fail := v_fail+1;
    raise warning 'a skipped visit is %, want canceled', v_status; end if;

  select job_id into v_job from materialise_recurring_job(v_plan, date '2026-09-29',
                                  timestamptz '2026-09-29 14:30:00+00');
  if v_job is not null then
    v_fail := v_fail+1; raise warning 'a skipped occurrence was regenerated'; end if;

  -- Skipping twice is a no-op, not an error: a person clicking twice, or a
  -- retry, must not blow up.
  perform skip_recurring_occurrence(v_plan, date '2026-09-29', 'customer away');
  select count(*) into v_count from recurring_plan_skips
    where plan_id = v_plan and occurrence_date = date '2026-09-29';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'skipping twice produced % rows', v_count; end if;

  -- The skip is a ROW, so "why was there no clean on the 29th" has an answer
  -- months later.
  if not exists (select 1 from recurring_plan_skips
                 where plan_id = v_plan and occurrence_date = date '2026-09-29'
                   and reason = 'customer away') then
    v_fail := v_fail+1; raise warning 'the skip did not record why'; end if;

  -- UNSKIP puts it back in play.
  if not unskip_recurring_occurrence(v_plan, date '2026-09-29') then
    v_fail := v_fail+1; raise warning 'unskipping a skipped occurrence reported nothing'; end if;
  select job_id into v_job from materialise_recurring_job(v_plan, date '2026-09-29',
                                  timestamptz '2026-09-29 14:30:00+00');
  if v_job is null then
    v_fail := v_fail+1; raise warning 'an unskipped occurrence did not regenerate'; end if;

  -- A visit that has already happened is not skippable. Cancelling a
  -- completed clean is a different act with different money attached.
  perform * from materialise_recurring_job(v_plan, date '2026-10-13',
                                           timestamptz '2026-10-13 14:30:00+00');
  update jobs set status = 'complete'
    where recurring_plan_id = v_plan and occurrence_date = date '2026-10-13';
  begin
    perform skip_recurring_occurrence(v_plan, date '2026-10-13', 'too late');
    v_fail := v_fail+1; raise warning 'a completed visit was skipped';
  exception when others then null; end;

  -- An inactive plan generates nothing.
  update recurring_plans set active = false where id = v_plan;
  begin
    perform * from materialise_recurring_job(v_plan, date '2026-10-27',
                                             timestamptz '2026-10-27 14:30:00+00');
    v_fail := v_fail+1; raise warning 'an inactive plan generated a visit';
  exception when others then null; end;
  update recurring_plans set active = true where id = v_plan;

  -- A plan cannot be active with no anchor: it could not say when anything
  -- happens, and a silent no-op is worse than a refused write.
  begin
    update recurring_plans set anchor_date = null where id = v_plan;
    v_fail := v_fail+1; raise warning 'an active plan was allowed with no anchor';
  exception when check_violation then null; end;

  if v_fail > 0 then raise exception '% recurring assertions failed', v_fail; end if;
  raise notice 'recurring generation passed';
end $$;
SQL
echo "  recurring generation verified"

# --- concurrent recurring generation (0014) -----------------------------------
# Two sweeps landing on the same occurrence at the same moment. The unique
# index must leave exactly one job — a double booking here is a double charge
# to a customer who has one every fortnight.
echo "  checking concurrent recurring generation"
RECUR_PLAN=$(as_super $PSQL -d "$DB" -tAc \
  "with c as (insert into customers (first_name, last_name)
              values ('Race','Recur') returning id),
        p as (insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
              select id, '2 Race Way', 'Plano', '75024', 2, 2 from c returning id, customer_id)
   insert into recurring_plans (customer_id, property_id, freq, service,
                               agreed_price_cents, estimated_minutes, anchor_date, start_time)
   select p.customer_id, p.id, 'weekly', 'standard', 15900, 120, date '2026-09-15', '09:30'
   from p returning id")

for i in 1 2 3; do
  as_super $PSQL -d "$DB" -tAc \
    "select job_id from materialise_recurring_job('$RECUR_PLAN', date '2026-09-22',
                                      timestamptz '2026-09-22 14:30:00+00')" \
    > /dev/null 2>&1 &
done
wait

RECUR_JOBS=$(as_super $PSQL -d "$DB" -tAc \
  "select count(*) from jobs where recurring_plan_id = '$RECUR_PLAN'
   and occurrence_date = date '2026-09-22'")

if [ "$RECUR_JOBS" != "1" ]; then
  echo "  three concurrent sweeps created $RECUR_JOBS jobs for one occurrence — want 1" >&2
  exit 1
fi
echo "  concurrent recurring generation verified"

# --- the offer lifecycle (0015) ------------------------------------------------
# Until this migration the dispatch engine decided who should get every job and
# then threw the answer away when the request ended, so nothing was ever
# offered and nothing could be accepted. These assert the half that cannot be
# proved in TypeScript: that responding is atomic, that the payout comes from
# the offer rather than the caller, and that two cleaners tapping Accept in the
# same second produce one assignment.
echo "  checking the offer lifecycle"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_job uuid; v_dec uuid;
  v_sarah uuid; v_stranger uuid; v_barred uuid;
  v_offer uuid; v_offer2 uuid; v_same uuid;
  v_result text; v_count integer; v_fail integer := 0;
  v_payout integer; v_status job_status; v_offer_status offer_status;
begin
  insert into customers (first_name, last_name) values ('Offer','Ledger')
    returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '9 Offer Lane', 'Plano', '75024', 2, 2) returning id into v_prop;

  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Sarah', 'contractor_1099', 'active', 4.6, true) returning id into v_sarah;
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Stranger', 'contractor_1099', 'active', 4.5, true) returning id into v_stranger;
  -- Below the 3.9 floor. The gate from 0003 is a CHECK on offers, so this
  -- cleaner must be unofferable however the offer is written.
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Barred', 'contractor_1099', 'active', 3.1, true) returning id into v_barred;

  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '9 days', 17000, 138)
    returning id into v_job;

  insert into dispatch_decisions (job_id, kind, cleaner_id, continuity_status,
                                  continuity_basis, rationale)
    values (v_job, 'hold_for_incumbent', v_sarah, 'held', 'preferred',
            'Sarah is this customer''s requested cleaner.')
    returning id into v_dec;

  -- The intervention marker defaults to "the engine did it". The north-star
  -- metric is manager interventions per 100 cleans and this column is its
  -- whole numerator, so a decision nobody touched must not look touched.
  if exists (select 1 from dispatch_decisions where id = v_dec and decided_by is not null) then
    v_fail := v_fail+1; raise warning 'an engine decision recorded a human decider'; end if;

  -- THE GATE. 0003 makes eligibility a CHECK on offers, so an offer below the
  -- rating floor cannot be written -- not by the engine, not by hand.
  begin
    perform record_offer(v_job, v_barred, v_dec, 'waterfall', 1, 0.33, 5610, 138,
                         now() + interval '20 minutes', false);
    v_fail := v_fail+1; raise warning 'an offer was written to an ineligible cleaner';
  exception when check_violation then null; end;

  v_offer := record_offer(v_job, v_sarah, v_dec, 'direct_assign', 1, 0.33, 5610, 138,
                          now() + interval '20 minutes', true);
  if v_offer is null then v_fail := v_fail+1;
    raise warning 'recording an offer produced nothing'; end if;

  -- Sending an offer moves the job off the board and onto the wire.
  select status into v_status from jobs where id = v_job;
  if v_status <> 'dispatching' then v_fail := v_fail+1;
    raise warning 'a job with a live offer is %, want dispatching', v_status; end if;

  -- IDEMPOTENT while live. A re-run of the sweep must re-present the SAME
  -- offer, not a second one she could accept twice.
  v_same := record_offer(v_job, v_sarah, v_dec, 'direct_assign', 1, 0.33, 5610, 138,
                         now() + interval '20 minutes', true);
  if v_same is distinct from v_offer then v_fail := v_fail+1;
    raise warning 're-recording an offer produced % instead of %', v_same, v_offer; end if;
  select count(*) into v_count from offers where job_id = v_job and cleaner_id = v_sarah;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'one cleaner has % live offers on one job', v_count; end if;

  -- Somebody else's offer is not hers to answer, and the failure is a flat
  -- "no such offer" rather than anything that confirms it exists.
  v_result := respond_to_offer(v_offer, v_stranger, true);
  if v_result <> 'not_found' then v_fail := v_fail+1;
    raise warning 'answering another cleaner''s offer returned %', v_result; end if;

  -- DECLINING records the reason and assigns nobody.
  v_offer2 := record_offer(v_job, v_stranger, v_dec, 'waterfall', 2, 0.33, 5610, 138,
                           now() + interval '20 minutes', false);
  v_result := respond_to_offer(v_offer2, v_stranger, false, 'too far that morning');
  if v_result <> 'declined' then v_fail := v_fail+1;
    raise warning 'declining returned %', v_result; end if;
  if not exists (select 1 from offers where id = v_offer2 and status = 'declined'
                 and decline_reason = 'too far that morning') then
    v_fail := v_fail+1; raise warning 'a decline did not record its reason'; end if;
  if exists (select 1 from job_assignments where job_id = v_job) then
    v_fail := v_fail+1; raise warning 'a decline created an assignment'; end if;

  -- Answering twice changes nothing. A stale screen with a live button is the
  -- ordinary case, not an edge case.
  v_result := respond_to_offer(v_offer2, v_stranger, true);
  if v_result <> 'superseded' then v_fail := v_fail+1;
    raise warning 're-answering an offer returned %', v_result; end if;

  -- ACCEPTING. The payout on the assignment comes from the OFFER ROW: 0007
  -- removed the cleaner's UPDATE permission on offers precisely because it
  -- doubled as permission to rewrite her own payout, and respond_to_offer
  -- takes no amount at all.
  v_result := respond_to_offer(v_offer, v_sarah, true);
  if v_result <> 'accepted' then v_fail := v_fail+1;
    raise warning 'accepting a live offer returned %', v_result; end if;

  select payout_cents into v_payout from job_assignments
    where job_id = v_job and cleaner_id = v_sarah;
  if v_payout is distinct from 5610 then v_fail := v_fail+1;
    raise warning 'the assignment paid %, want the offered 5610', v_payout; end if;

  select status into v_status from jobs where id = v_job;
  if v_status <> 'assigned' then v_fail := v_fail+1;
    raise warning 'an accepted job is %, want assigned', v_status; end if;

  select dispatch_channel::text into v_result from jobs where id = v_job;
  if v_result <> 'direct_assign' then v_fail := v_fail+1;
    raise warning 'the job recorded channel %, want the accepted offer''s', v_result; end if;

  -- EXPIRY is checked against the database clock under the lock, so a device
  -- with a slow clock cannot accept a countdown that ran out elsewhere.
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '9 days', 17000, 138)
    returning id into v_job;
  insert into offers (job_id, cleaner_id, channel, tier, hourly_rate_cents,
                      payout_cents, payout_pct, estimated_minutes, expires_at)
    values (v_job, v_sarah, 'waterfall', 1, 2439, 5610, 0.33, 138,
            now() - interval '1 minute')
    returning id into v_offer;

  v_result := respond_to_offer(v_offer, v_sarah, true);
  if v_result <> 'expired' then v_fail := v_fail+1;
    raise warning 'accepting a lapsed offer returned %', v_result; end if;
  if exists (select 1 from job_assignments where job_id = v_job) then
    v_fail := v_fail+1; raise warning 'a lapsed offer was accepted into an assignment'; end if;

  -- The sweep times out countdowns so a lapsed exclusive hold is seen as
  -- unheld rather than still waiting on somebody who never answered.
  insert into offers (job_id, cleaner_id, channel, tier, hourly_rate_cents,
                      payout_cents, payout_pct, estimated_minutes, expires_at)
    values (v_job, v_stranger, 'waterfall', 1, 2439, 5610, 0.33, 138,
            now() - interval '1 minute');
  if expire_stale_offers() < 1 then v_fail := v_fail+1;
    raise warning 'the expiry sweep timed out nothing'; end if;
  select status into v_offer_status from offers
    where job_id = v_job and cleaner_id = v_stranger;
  if v_offer_status <> 'expired' then v_fail := v_fail+1;
    raise warning 'a lapsed offer is %, want expired', v_offer_status; end if;

  -- A LOSER is withdrawn, not declined. Counting "declined work that no
  -- longer existed" against a cleaner's acceptance rate would punish exactly
  -- the cleaners who answer fastest, and acceptance rate drives ranking.
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '10 days', 17000, 138)
    returning id into v_job;
  v_offer := record_offer(v_job, v_sarah, null, 'waterfall', 1, 0.33, 5610, 138,
                          now() + interval '20 minutes', false);
  v_offer2 := record_offer(v_job, v_stranger, null, 'waterfall', 1, 0.33, 5610, 138,
                           now() + interval '20 minutes', false);

  perform respond_to_offer(v_offer, v_sarah, true);
  select status into v_offer_status from offers where id = v_offer2;
  if v_offer_status <> 'withdrawn' then v_fail := v_fail+1;
    raise warning 'the other cleaner''s offer is %, want withdrawn', v_offer_status; end if;

  v_result := respond_to_offer(v_offer2, v_stranger, true);
  if v_result <> 'superseded' then v_fail := v_fail+1;
    raise warning 'answering a withdrawn offer returned %', v_result; end if;

  if v_fail > 0 then raise exception '% offer lifecycle assertions failed', v_fail; end if;
  raise notice 'offer lifecycle passed';
end $$;
SQL
echo "  offer lifecycle verified"

# --- continuity inputs and direct assignment (0016) ----------------------------
# Incumbency is per PROPERTY, not per customer: a customer with a house and a
# rental has two relationships, and the cleaner who does the rental every
# fortnight has no claim on the house. Getting that wrong holds a visit for
# somebody who has never been to the address.
echo "  checking continuity inputs"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_house uuid; v_rental uuid;
  v_ada uuid; v_ben uuid; v_job uuid; v_old uuid;
  v_incumbent uuid; v_visits integer; v_pref uuid; v_fail integer := 0;
begin
  insert into customers (first_name, last_name) values ('Two','Homes')
    returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '1 House Way', 'Plano', '75024', 3, 2) returning id into v_house;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '2 Rental Rd', 'Plano', '75024', 2, 1) returning id into v_rental;

  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Ada', 'contractor_1099', 'active', 4.7, true) returning id into v_ada;
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Ben', 'contractor_1099', 'active', 4.7, true) returning id into v_ben;

  -- Ada has done the RENTAL twice. Ben has done the HOUSE once.
  for i in 1..2 loop
    insert into jobs (customer_id, property_id, status, service, freq,
                      scheduled_start, price_cents, estimated_clean_minutes)
      values (v_cust, v_rental, 'complete', 'standard', 'biweekly',
              now() - (i || ' weeks')::interval, 15900, 120)
      returning id into v_old;
    insert into job_assignments (job_id, cleaner_id, payout_cents)
      values (v_old, v_ada, 5000);
  end loop;

  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_house, 'complete', 'standard', 'biweekly',
            now() - interval '1 week', 17000, 138)
    returning id into v_old;
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_old, v_ben, 5750);

  -- A new visit at the HOUSE. Ben is the incumbent there; Ada's two rental
  -- visits must not reach across.
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_house, 'scheduled', 'standard', 'biweekly',
            now() + interval '9 days', 17000, 138)
    returning id into v_job;

  select incumbent_cleaner_id, prior_visits into v_incumbent, v_visits
    from job_continuity where job_id = v_job;
  if v_incumbent is distinct from v_ben then v_fail := v_fail+1;
    raise warning 'the house incumbent is %, want Ben', v_incumbent; end if;
  if v_visits <> 1 then v_fail := v_fail+1;
    raise warning 'the house incumbent has % prior visits, want 1', v_visits; end if;

  -- A visit that was ASSIGNED but never completed is not a relationship.
  -- Counting it would hold future visits for a cleaner the customer may have
  -- asked never to see again.
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_house, 'canceled', 'standard', 'biweekly',
            now() - interval '2 days', 17000, 138)
    returning id into v_old;
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_old, v_ada, 5750);

  select incumbent_cleaner_id into v_incumbent from job_continuity where job_id = v_job;
  if v_incumbent is distinct from v_ben then v_fail := v_fail+1;
    raise warning 'an uncompleted visit made % the incumbent', v_incumbent; end if;

  -- A brand new property has no incumbent and no visits -- not a null count.
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_rental, 'scheduled', 'standard', 'biweekly',
            now() + interval '9 days', 15900, 120)
    returning id into v_old;
  select prior_visits into v_visits from job_continuity where job_id = v_old;
  if v_visits <> 2 then v_fail := v_fail+1;
    raise warning 'the rental incumbent has % prior visits, want 2', v_visits; end if;

  -- 0015: the stated preference is a SNAPSHOT on the visit. A customer who
  -- changes cleaners in March must not rewrite what February was dispatched
  -- against, or every continuity number measures the current roster instead
  -- of what actually happened.
  update jobs set preferred_cleaner_id = v_ada where id = v_job;
  select preferred_cleaner_id into v_pref from job_continuity where job_id = v_job;
  if v_pref is distinct from v_ada then v_fail := v_fail+1;
    raise warning 'the stated preference read back as %', v_pref; end if;

  -- DIRECT ASSIGNMENT still answers the eligibility gate. It bypasses the
  -- offers table entirely, so without its own check the gate would have a
  -- hole exactly the width of every W-2 assignment the engine makes.
  update cleaners set rating = 3.1 where id = v_ben;
  begin
    perform assign_job_directly(v_job, v_ben, 5750);
    v_fail := v_fail+1; raise warning 'an ineligible cleaner was assigned directly';
  exception when others then null; end;
  update cleaners set rating = 4.7 where id = v_ben;

  if not assign_job_directly(v_job, v_ben, 5750) then v_fail := v_fail+1;
    raise warning 'assigning an unclaimed job reported failure'; end if;
  if not exists (select 1 from jobs where id = v_job and status = 'assigned'
                   and dispatch_channel = 'direct_assign') then
    v_fail := v_fail+1; raise warning 'a directly assigned job is not assigned'; end if;

  -- Somebody claimed it between the decision and the write. An ordinary race
  -- on a board being swept, not an error.
  if assign_job_directly(v_job, v_ada, 5750) then v_fail := v_fail+1;
    raise warning 'a job was assigned twice'; end if;
  select count(*) into v_visits from job_assignments where job_id = v_job;
  if v_visits <> 1 then v_fail := v_fail+1;
    raise warning 'a claimed job has % assignments, want 1', v_visits; end if;

  if v_fail > 0 then raise exception '% continuity assertions failed', v_fail; end if;
  raise notice 'continuity inputs passed';
end $$;
SQL
echo "  continuity inputs verified"

# --- two cleaners accepting at once (0015) ------------------------------------
# The race the whole function exists for. respond_to_offer locks the JOB, not
# the offer: locking each cleaner's own row would let both through and book two
# people onto one house.
echo "  checking concurrent offer acceptance"
RACE_SETUP=$(as_super $PSQL -d "$DB" -tAc \
  "with c as (insert into customers (first_name, last_name)
              values ('Race','Accept') returning id),
        p as (insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
              select id, '4 Race Way', 'Plano', '75024', 2, 2 from c returning id, customer_id)
   insert into jobs (customer_id, property_id, status, service, freq,
                     scheduled_start, price_cents, estimated_clean_minutes)
   select p.customer_id, p.id, 'scheduled', 'standard', 'biweekly',
          now() + interval '9 days', 17000, 138
   from p returning id")

RACE_A_ID=$(as_super $PSQL -d "$DB" -tAc \
  "insert into cleaners (full_name, type, status, rating, background_check_cleared)
   values ('Race A', 'contractor_1099', 'active', 4.6, true) returning id")
RACE_B_ID=$(as_super $PSQL -d "$DB" -tAc \
  "insert into cleaners (full_name, type, status, rating, background_check_cleared)
   values ('Race B', 'contractor_1099', 'active', 4.6, true) returning id")

RACE_OFFER_A=$(as_super $PSQL -d "$DB" -tAc \
  "select record_offer('$RACE_SETUP', '$RACE_A_ID', null, 'waterfall', 1, 0.33, 5610, 138,
                       now() + interval '20 minutes', false)")
RACE_OFFER_B=$(as_super $PSQL -d "$DB" -tAc \
  "select record_offer('$RACE_SETUP', '$RACE_B_ID', null, 'waterfall', 1, 0.33, 5610, 138,
                       now() + interval '20 minutes', false)")

as_super $PSQL -d "$DB" -tAc \
  "begin; set local application_name='offer_same_job_winner';
   select respond_to_offer('$RACE_OFFER_A', '$RACE_A_ID', true);
   select pg_sleep(2); commit;" \
  > /tmp/spotless_accept_a.txt 2>&1 &
ACCEPT_A=$!
# Observe the accepted-but-uncommitted winner. The second caller reads its
# still-sent offer, then waits on the SAME job lock, rather than arriving late.
OFFER_BARRIER=0
for _ in $(seq 1 100); do
  OFFER_SEEN=$(as_super $PSQL -d "$DB" -tAc "select count(*) from pg_stat_activity where datname=current_database() and application_name='offer_same_job_winner' and wait_event='PgSleep'")
  if [ "$OFFER_SEEN" = 1 ]; then OFFER_BARRIER=1; break; fi
  sleep .05
done
if [ "$OFFER_BARRIER" != 1 ]; then
  echo "same-job acceptance did not reach its lock barrier" >&2
  exit 1
fi
as_super $PSQL -d "$DB" -tAc \
  "select respond_to_offer('$RACE_OFFER_B', '$RACE_B_ID', true)" \
  > /tmp/spotless_accept_b.txt 2>&1 &
ACCEPT_B=$!
wait $ACCEPT_A
wait $ACCEPT_B

ACCEPTED=$(cat /tmp/spotless_accept_a.txt /tmp/spotless_accept_b.txt | grep -c '^accepted$' || true)
TAKEN=$(cat /tmp/spotless_accept_a.txt /tmp/spotless_accept_b.txt | grep -c '^taken$' || true)
rm -f /tmp/spotless_accept_a.txt /tmp/spotless_accept_b.txt

ASSIGNMENTS=$(as_super $PSQL -d "$DB" -tAc \
  "select count(*) from job_assignments where job_id = '$RACE_SETUP'")

if [ "$ACCEPTED" != "1" ] || [ "$TAKEN" != "1" ]; then
  echo "  concurrent acceptance: $ACCEPTED accepted, $TAKEN taken — want 1 and 1" >&2
  exit 1
fi
if [ "$ASSIGNMENTS" != "1" ]; then
  echo "  two cleaners accepting produced $ASSIGNMENTS assignments — want 1" >&2
  exit 1
fi
echo "  concurrent offer acceptance verified"

# --- relationships end for a reason (0017) ------------------------------------
# The policy is that a cleaner who has been to a house keeps going to that
# house, and what ends it is a reason -- the customer asks for somebody else,
# the customer complains, she cannot take it, or she turns it down. Never a
# price. These assert the reasons are recordable and that they actually bite.
echo "  checking relationship blocks and the locked spread"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_plan uuid;
  v_ada uuid; v_ben uuid; v_job uuid; v_old uuid;
  v_incumbent uuid; v_rate integer; v_pref uuid; v_created boolean;
  v_share numeric; v_fail integer := 0;
begin
  insert into customers (first_name, last_name) values ('Block','Test')
    returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '7 Block Way', 'Plano', '75024', 3, 2) returning id into v_prop;

  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Ada Block', 'contractor_1099', 'active', 4.7, true) returning id into v_ada;
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Ben Block', 'contractor_1099', 'active', 4.7, true) returning id into v_ben;

  -- Ada has cleaned it three times. She is the incumbent.
  for i in 1..3 loop
    insert into jobs (customer_id, property_id, status, service, freq,
                      scheduled_start, price_cents, estimated_clean_minutes)
      values (v_cust, v_prop, 'complete', 'standard', 'biweekly',
              now() - (i || ' weeks')::interval, 17000, 138)
      returning id into v_old;
    insert into job_assignments (job_id, cleaner_id, payout_cents)
      values (v_old, v_ada, 5750);
  end loop;

  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes,
                    preferred_cleaner_id)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '9 days', 17000, 138, v_ada)
    returning id into v_job;

  select incumbent_cleaner_id into v_incumbent from job_continuity where job_id = v_job;
  if v_incumbent is distinct from v_ada then v_fail := v_fail+1;
    raise warning 'before any block the incumbent is %, want Ada', v_incumbent; end if;

  -- THE COMPLAINT. This is the thing that should end a relationship and had
  -- nowhere to live before 0017.
  perform block_cleaner_from_property(v_prop, v_ada, 'customer_complaint',
                                      'left the back door unlocked');

  select incumbent_cleaner_id into v_incumbent from job_continuity where job_id = v_job;
  if v_incumbent is not null then v_fail := v_fail+1;
    raise warning 'a blocked cleaner is still the incumbent (%)', v_incumbent; end if;

  -- The stated preference goes with it. Leaving it pointing at somebody who
  -- is not coming back would report "their requested cleaner is unavailable"
  -- on every future visit for ever, which is true and useless.
  select preferred_cleaner_id into v_pref from jobs where id = v_job;
  if v_pref is not null then v_fail := v_fail+1;
    raise warning 'the block left a stated preference pointing at the blocked cleaner'; end if;

  -- The reason is on the record.
  if not exists (select 1 from property_cleaner_blocks
                 where property_id = v_prop and cleaner_id = v_ada
                   and reason = 'customer_complaint'
                   and note = 'left the back door unlocked') then
    v_fail := v_fail+1; raise warning 'the block did not record why'; end if;

  -- Blocking twice is a no-op, not a second block: "is she blocked" must not
  -- be a question with two answers.
  perform block_cleaner_from_property(v_prop, v_ada, 'customer_complaint');
  select count(*) into v_rate from property_cleaner_blocks
    where property_id = v_prop and cleaner_id = v_ada and lifted_at is null;
  if v_rate <> 1 then v_fail := v_fail+1;
    raise warning 'blocking twice produced % live blocks', v_rate; end if;

  -- A block is per PROPERTY. A cleaner who was wrong for one house is not
  -- thereby wrong for every house, and a blanket block would throw away a
  -- working relationship to settle a different one.
  declare v_other uuid;
  begin
    insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
      values (v_cust, '8 Other St', 'Plano', '75024', 2, 1) returning id into v_other;
    insert into jobs (customer_id, property_id, status, service, freq,
                      scheduled_start, price_cents, estimated_clean_minutes)
      values (v_cust, v_other, 'complete', 'standard', 'biweekly',
              now() - interval '1 week', 15900, 120)
      returning id into v_old;
    insert into job_assignments (job_id, cleaner_id, payout_cents)
      values (v_old, v_ada, 5000);
    insert into jobs (customer_id, property_id, status, service, freq,
                      scheduled_start, price_cents, estimated_clean_minutes)
      values (v_cust, v_other, 'scheduled', 'standard', 'biweekly',
              now() + interval '9 days', 15900, 120)
      returning id into v_old;

    select incumbent_cleaner_id into v_incumbent from job_continuity where job_id = v_old;
    if v_incumbent is distinct from v_ada then v_fail := v_fail+1;
      raise warning 'a block at one property removed her incumbency at another'; end if;
  end;

  -- LIFTING brings her back, and keeps the row.
  if not lift_cleaner_block(v_prop, v_ada) then v_fail := v_fail+1;
    raise warning 'lifting a live block reported nothing'; end if;
  select incumbent_cleaner_id into v_incumbent from job_continuity where job_id = v_job;
  if v_incumbent is distinct from v_ada then v_fail := v_fail+1;
    raise warning 'lifting the block did not restore her incumbency'; end if;
  if not exists (select 1 from property_cleaner_blocks
                 where property_id = v_prop and cleaner_id = v_ada
                   and lifted_at is not null) then
    v_fail := v_fail+1; raise warning 'a lifted block was deleted rather than kept'; end if;

  -- Lifting twice reports nothing to lift rather than failing.
  if lift_cleaner_block(v_prop, v_ada) then v_fail := v_fail+1;
    raise warning 'lifting an already-lifted block reported a change'; end if;

  -- ------------------------------------------------------- the spread -----
  -- 0018: the spread is fixed by construction -- agreed_price_cents locks what
  -- the customer pays and the share is a constant, so a recurring visit's
  -- payout cannot drift. What the plan carries now is a NEGOTIATED share, for
  -- the pairing that was agreed off-standard.
  insert into recurring_plans (customer_id, property_id, freq, service,
                               agreed_price_cents, estimated_minutes, anchor_date,
                               start_time, preferred_cleaner_id,
                               agreed_payout_share)
  values (v_cust, v_prop, 'weekly', 'standard', 17000, 138, current_date + 7,
          '09:30', v_ben, 0.45)
  returning id into v_plan;

  select job_id, created into v_job, v_created
    from materialise_recurring_job(v_plan, current_date + 7,
                                   (current_date + 7)::timestamptz + interval '9.5 hours');
  if not v_created then v_fail := v_fail+1;
    raise warning 'the spread-locked plan generated nothing'; end if;

  select price_cents into v_rate from jobs where id = v_job;
  if v_rate <> 17000 then v_fail := v_fail+1;
    raise warning 'the customer half of the spread is %, want 17000', v_rate; end if;

  select agreed_payout_share into v_share from jobs where id = v_job;
  if v_share is distinct from 0.450 then v_fail := v_fail+1;
    raise warning 'the negotiated share on the visit is %, want 0.450', v_share; end if;

  select agreed_payout_share into v_share from job_continuity where job_id = v_job;
  if v_share is distinct from 0.450 then v_fail := v_fail+1;
    raise warning 'the view reports a negotiated share of %, want 0.450', v_share; end if;

  -- Renegotiating the plan does NOT rewrite a visit already generated, the
  -- same guarantee agreed_price_cents has had since 0014.
  update recurring_plans set agreed_payout_share = 0.5 where id = v_plan;
  perform * from materialise_recurring_job(v_plan, current_date + 7,
                                           (current_date + 7)::timestamptz + interval '9.5 hours');
  select agreed_payout_share into v_share from jobs where id = v_job;
  if v_share is distinct from 0.450 then v_fail := v_fail+1;
    raise warning 'a share renegotiation rewrote an existing visit to %', v_share; end if;

  -- A share of zero is not "standard", it is a mistake, and a share above 1
  -- pays the cleaner more than the customer paid. Null is standard.
  begin
    update recurring_plans set agreed_payout_share = 0 where id = v_plan;
    v_fail := v_fail+1; raise warning 'a zero agreed payout share was accepted';
  exception when check_violation then null; end;
  begin
    update recurring_plans set agreed_payout_share = 1.5 where id = v_plan;
    v_fail := v_fail+1; raise warning 'an agreed payout share above 1 was accepted';
  exception when check_violation then null; end;

  if v_fail > 0 then raise exception '% relationship assertions failed', v_fail; end if;
  raise notice 'relationship blocks and locked spread passed';
end $$;
SQL
echo "  relationship blocks and locked spread verified"

# --- offer notifications (0019) -----------------------------------------------
# The dispatch sweep runs hourly and is deliberately safe to re-run. A
# notification has no natural identity, so without a constraint a re-run texts
# a cleaner again about a clean she is already looking at. Texting a contractor
# four times about one job is how a platform gets muted, and a muted cleaner is
# an unreachable one.
echo "  checking offer notifications"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_job uuid; v_cleaner uuid; v_profile uuid;
  v_offer uuid; v_msg uuid; v_again uuid; v_count integer; v_fail integer := 0;
  v_delivered timestamptz; v_reason text; v_opted timestamptz; v_opted2 timestamptz;
begin
  insert into customers (first_name, last_name) values ('Notify','Test')
    returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '3 Notify Way', 'Plano', '75024', 2, 2) returning id into v_prop;
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Notify Cleaner', 'contractor_1099', 'active', 4.6, true) returning id into v_cleaner;
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '9 days', 17000, 138)
    returning id into v_job;

  v_offer := record_offer(v_job, v_cleaner, null, 'waterfall', 1, 0.33, 5610, 138,
                          now() + interval '20 minutes', false);

  -- FIRST SEND. Claimed before the provider is called, so a crash between
  -- sending and recording cannot leave the next sweep sending again.
  v_msg := record_outbound_message(v_offer, 'offer.sent', v_cleaner, v_job,
                                   'sms', 'body', '+12145550100');
  if v_msg is null then v_fail := v_fail+1;
    raise warning 'the first notification recorded nothing'; end if;

  -- THE GUARANTEE. Every sweep after the first must get null and send nothing.
  v_again := record_outbound_message(v_offer, 'offer.sent', v_cleaner, v_job,
                                     'sms', 'body', '+12145550100');
  if v_again is not null then v_fail := v_fail+1;
    raise warning 're-announcing an offer produced a second message (%)', v_again; end if;

  select count(*) into v_count from messages
    where offer_id = v_offer and kind = 'offer.sent';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'one offer produced % announcements', v_count; end if;

  -- A DIFFERENT KIND about the same offer is legitimate: announcing it and
  -- later saying it was withdrawn are two real messages about one row.
  v_again := record_outbound_message(v_offer, 'offer.withdrawn', v_cleaner, v_job,
                                     'sms', 'gone', '+12145550100');
  if v_again is null then v_fail := v_fail+1;
    raise warning 'a withdrawal notice was blocked by the announcement'; end if;

  -- SETTLING. Delivered and failed are different states, and the difference
  -- matters: a cleaner we could not reach must not look like one who ignored
  -- us, because acceptance rate drives ranking.
  perform settle_outbound_message(v_msg, 'SM123');
  select delivered_at, failed_reason into v_delivered, v_reason
    from messages where id = v_msg;
  if v_delivered is null then v_fail := v_fail+1;
    raise warning 'a delivered message has no delivered_at'; end if;
  if v_reason is not null then v_fail := v_fail+1;
    raise warning 'a delivered message recorded a failure reason'; end if;

  perform settle_outbound_message(v_msg, null, 'unreachable number');
  select delivered_at, failed_reason into v_delivered, v_reason
    from messages where id = v_msg;
  if v_delivered is not null then v_fail := v_fail+1;
    raise warning 'a failed message still reads as delivered'; end if;
  if v_reason is distinct from 'unreachable number' then v_fail := v_fail+1;
    raise warning 'the failure reason is %, want it recorded', v_reason; end if;

  -- WHERE THE PHONE COMES FROM. A cleaner has no phone column of her own --
  -- the number lives on her profile, created by the 0004 signup trigger. This
  -- signs one up the way a real cleaner does, because the messaging store reads
  -- the number from exactly here and an offer to somebody with no number on
  -- file must never be written.
  v_profile := uuid_generate_v4();
  insert into auth.users (id, email, raw_user_meta_data)
  values (v_profile, 'optout@example.com',
          '{"role":"cleaner","full_name":"Opted Out","phone":"+12145550199"}'::jsonb);

  select phone into v_reason from profiles where id = v_profile;
  if v_reason is distinct from '+12145550199' then v_fail := v_fail+1;
    raise warning 'signup put the phone at %, want it on the profile', v_reason; end if;

  update cleaners set profile_id = v_profile where id = v_cleaner;

  -- OPT-OUT. Carrier rules make honouring STOP mandatory; the reason to model
  -- it is narrower -- an unreachable cleaner must not be offered work.

  perform set_sms_opt_out(v_profile, true, 'replied STOP');
  select sms_opted_out_at into v_opted from profiles where id = v_profile;
  if v_opted is null then v_fail := v_fail+1;
    raise warning 'STOP did not record an opt-out'; end if;

  -- Replying twice is not twice as opted out, and must not move the timestamp:
  -- when they opted out is the evidence if it is ever questioned.
  perform set_sms_opt_out(v_profile, true, 'replied STOP again');
  select sms_opted_out_at into v_opted2 from profiles where id = v_profile;
  if v_opted2 <> v_opted then v_fail := v_fail+1;
    raise warning 'a second STOP moved the opt-out timestamp'; end if;

  perform set_sms_opt_out(v_profile, false);
  select sms_opted_out_at into v_opted from profiles where id = v_profile;
  if v_opted is not null then v_fail := v_fail+1;
    raise warning 'START did not clear the opt-out'; end if;

  if v_fail > 0 then raise exception '% notification assertions failed', v_fail; end if;
  raise notice 'offer notifications passed';
end $$;
SQL
echo "  offer notifications verified"

# --- job completion and the invoice gate (0020) -------------------------------
# Nothing in the codebase could set a job to complete, which meant the
# continuity engine could never engage: job_continuity counts incumbency from
# completed visits, so every property reported zero prior visits for ever.
# These assert the loop closes and that finishing a job is what turns
# continuity on.
echo "  checking job completion"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_flat uuid; v_job uuid; v_next uuid;
  v_cleaner uuid; v_other uuid; v_invoice uuid; v_again uuid;
  v_status job_status; v_dist integer; v_count integer; v_fail integer := 0;
  v_started timestamptz; v_started2 timestamptz; v_incumbent uuid; v_visits integer;
  v_closed boolean;
  r record;
begin
  insert into customers (first_name, last_name) values ('Done','Test')
    returning id into v_cust;
  -- A one-bed flat with no utility room: kitchen, bath, living, bedroom = 4.
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms,
                          utility_rooms, latitude, longitude)
    values (v_cust, '5 Done Way', 'Plano', '75024', 1, 1, 0, 33.0198, -96.6989)
    returning id into v_prop;

  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Done Cleaner', 'contractor_1099', 'active', 4.6, true) returning id into v_cleaner;
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Other Cleaner', 'contractor_1099', 'active', 4.6, true) returning id into v_other;

  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'assigned', 'standard', 'biweekly',
            now() - interval '2 hours', 17000, 138)
    returning id into v_job;
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_job, v_cleaner, 5610);

  -- ONLY THE ASSIGNED CLEANER. An offer she never accepted is not a job she
  -- can start or finish.
  if start_job(v_job, v_other) then v_fail := v_fail+1;
    raise warning 'a cleaner started a job she was not assigned'; end if;
  if complete_job(v_job, v_other) then v_fail := v_fail+1;
    raise warning 'a cleaner completed a job she was not assigned'; end if;

  -- ARRIVAL. Idempotent: when she arrived is the fact, and a second tap is a
  -- person checking the button worked.
  if not start_job(v_job, v_cleaner) then v_fail := v_fail+1;
    raise warning 'starting an assigned job reported failure'; end if;
  select status, started_at into v_status, v_started from jobs where id = v_job;
  if v_status <> 'in_progress' then v_fail := v_fail+1;
    raise warning 'a started job is %, want in_progress', v_status; end if;

  perform pg_sleep(0.01);
  perform start_job(v_job, v_cleaner);
  select started_at into v_started2 from jobs where id = v_job;
  if v_started2 <> v_started then v_fail := v_fail+1;
    raise warning 'a second start moved started_at'; end if;

  -- COMPLETION IS NEVER BLOCKED BY EVIDENCE. She has left and the house is
  -- clean; nothing should stop her closing out her day.
  if not complete_job(v_job, v_cleaner, 33.0199, -96.6990) then v_fail := v_fail+1;
    raise warning 'completing a started job reported failure'; end if;
  select status, completed_at, completion_distance_m into v_status, v_started, v_dist
    from jobs where id = v_job;
  if v_status <> 'complete' then v_fail := v_fail+1;
    raise warning 'a finished job is %, want complete', v_status; end if;
  if v_started is null then v_fail := v_fail+1;
    raise warning 'a complete job has no completed_at'; end if;

  -- GPS IS AN ATTESTATION, NOT A TRACK. One reading, reduced to a distance,
  -- coordinate discarded. Roughly 17 metres for that offset.
  if v_dist is null or v_dist > 100 then v_fail := v_fail+1;
    raise warning 'the completion distance is %, want a small number', v_dist; end if;

  -- The clock closed itself and recorded a duration.
  select clock_out_at is not null, clean_minutes into v_closed, v_count
    from time_entries where job_id = v_job;
  if not coalesce(v_closed, false) then v_fail := v_fail+1;
    raise warning 'completion left the clock running'; end if;
  if v_count is null or v_count < 1 then v_fail := v_fail+1;
    raise warning 'completion recorded % clean minutes', v_count; end if;

  -- Completing twice is not a second clean.
  if not complete_job(v_job, v_cleaner) then v_fail := v_fail+1;
    raise warning 're-completing a finished job reported failure'; end if;

  -- THE GATE. Complete is not billable: the photos are the second condition.
  if settle_job_invoice(v_job) is not null then v_fail := v_fail+1;
    raise warning 'a job with no photos was invoiced'; end if;

  -- Two per room, one before and one after. Every room but the last.
  for r in select unnest(array['kitchen_1','bathroom_1','living_room_1']) as k loop
    insert into storage.objects(bucket_id,name) values('job-photos','jobs/'||v_job||'/'||r.k||'-before.jpg'),('job-photos','jobs/'||v_job||'/'||r.k||'-after.jpg');
    perform record_job_photo(v_job, v_cleaner, 'jobs/'||v_job||'/'||r.k||'-before.jpg', 'before', r.k);
    perform record_job_photo(v_job, v_cleaner, 'jobs/'||v_job||'/'||r.k||'-after.jpg', 'after', r.k);
  end loop;

  if settle_job_invoice(v_job) is not null then v_fail := v_fail+1;
    raise warning 'a job missing one room was invoiced'; end if;

  -- An ISSUE photo is extra evidence, never a substitute: a picture of a stain
  -- is not a picture of a clean room.
  insert into storage.objects(bucket_id,name) values('job-photos','jobs/'||v_job||'/bedroom_1-issue.jpg'),('job-photos','jobs/'||v_job||'/bedroom_1-before.jpg'),('job-photos','jobs/'||v_job||'/bedroom_1-after.jpg');
  perform record_job_photo(v_job, v_cleaner, 'jobs/'||v_job||'/bedroom_1-issue.jpg', 'issue', 'bedroom_1');
  perform record_job_photo(v_job, v_cleaner, 'jobs/'||v_job||'/bedroom_1-before.jpg', 'before', 'bedroom_1');
  if settle_job_invoice(v_job) is not null then v_fail := v_fail+1;
    raise warning 'an issue photo stood in for an after'; end if;

  -- THE LAST PHOTO RAISES THE INVOICE, from the photo path rather than the
  -- completion path -- which is the whole reason the gate is checked on both.
  perform record_job_photo(v_job, v_cleaner, 'jobs/'||v_job||'/bedroom_1-after.jpg', 'after', 'bedroom_1');
  select id into v_invoice from invoices where job_id = v_job;
  if v_invoice is null then v_fail := v_fail+1;
    raise warning 'the final photo did not raise the invoice'; end if;

  select total_cents into v_count from invoices where id = v_invoice;
  if v_count <> 17000 then v_fail := v_fail+1;
    raise warning 'the invoice is for %, want the job price 17000', v_count; end if;

  -- Never twice. A retrying offline queue must not bill a customer again.
  perform record_job_photo(v_job, v_cleaner, 'jobs/'||v_job||'/bedroom_1-after.jpg', 'after', 'bedroom_1');
  v_again := settle_job_invoice(v_job);
  select count(*) into v_count from invoices where job_id = v_job;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'one job raised % invoices', v_count; end if;
  if v_again is distinct from v_invoice then v_fail := v_fail+1;
    raise warning 're-settling returned % instead of the existing invoice', v_again; end if;

  -- A duplicate upload is not new evidence.
  select count(*) into v_count from job_photos
    where job_id = v_job and room_key = 'bedroom_1' and kind = 'after';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a re-upload produced % after photos for one room', v_count; end if;

  -- ------------------------------------------------- continuity unblocked --
  -- THE POINT OF ALL OF THIS. Before 0020 nothing could write `complete`, so
  -- job_continuity counted zero prior visits for every property for ever and
  -- the incumbent hold could never engage.
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '9 days', 17000, 138)
    returning id into v_next;

  select incumbent_cleaner_id, prior_visits into v_incumbent, v_visits
    from job_continuity where job_id = v_next;
  if v_incumbent is distinct from v_cleaner then v_fail := v_fail+1;
    raise warning 'a completed clean did not make her the incumbent (got %)', v_incumbent; end if;
  if v_visits <> 1 then v_fail := v_fail+1;
    raise warning 'the incumbent has % prior visits after one clean, want 1', v_visits; end if;

  -- GPS NEVER BLOCKS. Cleaners work indoors, which is where a fix is worst,
  -- and a job stuck in `assigned` because a phone could not see satellites is
  -- a support call and a furious contractor.
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'assigned', 'standard', 'biweekly',
            now() - interval '1 hour', 17000, 138)
    returning id into v_next;
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_next, v_cleaner, 5610);

  if not complete_job(v_next, v_cleaner) then v_fail := v_fail+1;
    raise warning 'a job with no GPS fix could not be completed'; end if;
  select status, completion_distance_m into v_status, v_dist from jobs where id = v_next;
  if v_status <> 'complete' then v_fail := v_fail+1;
    raise warning 'no GPS fix left the job at %', v_status; end if;
  if v_dist is not null then v_fail := v_fail+1;
    raise warning 'a job with no fix recorded a distance of %', v_dist; end if;

  if v_fail > 0 then raise exception '% completion assertions failed', v_fail; end if;
  raise notice 'job completion passed';
end $$;
SQL
echo "  job completion verified"

echo "  checking two-way messaging and the automation queue"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_job uuid; v_cleaner uuid; v_profile uuid;
  v_msg uuid; v_again uuid; v_auto uuid; v_auto2 uuid; v_owner uuid := gen_random_uuid();
  v_claimed integer; v_count integer; v_fail integer := 0;
  v_opted timestamptz; v_cust_opted timestamptz; v_rating uuid; v_score numeric;
  v_when timestamptz; v_fired timestamptz; v_ok boolean;
begin
  -- Signed up the way a real cleaner is: the 0004 trigger on auth.users makes
  -- the profile, and the number lives there rather than on `cleaners`.
  v_profile := uuid_generate_v4();
  insert into auth.users (id, email, raw_user_meta_data)
  values (v_profile, 'reply@example.com',
          '{"role":"cleaner","full_name":"Reply Cleaner","phone":"(214) 555-0143"}'::jsonb);
  insert into cleaners (profile_id, full_name, type, status, rating, background_check_cleared)
    values (v_profile, 'Reply Cleaner', 'contractor_1099', 'active', 4.6, true)
    returning id into v_cleaner;
  -- The SAME number on a customer record. A cleaner who is also a customer is
  -- an ordinary thing in a two-person business, and it is the case that decides
  -- whether STOP is honoured per number or per role.
  insert into customers (first_name, last_name, phone)
    values ('Reply','Customer', '+1 214-555-0143') returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '9 Reply Road', 'Plano', '75024', 2, 2) returning id into v_prop;
  insert into jobs (customer_id, property_id, status, service, freq,
                    scheduled_start, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '3 days', 17000, 138)
    returning id into v_job;

  -- ---------------------------------------------------------------- phones --
  -- Every format the same number arrives in has to reduce to one key, or an
  -- inbound message matches nobody and lands in the inbox attached to no one.
  if normalize_phone('+12145550143') <> '2145550143' then v_fail := v_fail+1;
    raise warning 'E.164 did not normalise'; end if;
  if normalize_phone('(214) 555-0143') <> normalize_phone('+1 214.555.0143') then
    v_fail := v_fail+1; raise warning 'two spellings of one number did not agree'; end if;

  -- ---------------------------------------------------------------- inbound --
  v_msg := record_inbound_message('SM-verify-1', '+12145550143', '+19725550100', 'Can we move Tuesday?');
  if v_msg is null then v_fail := v_fail+1;
    raise warning 'an inbound message was not recorded'; end if;

  -- Attached to BOTH, from the number alone.
  select count(*) into v_count from messages
   where id = v_msg and customer_id = v_cust and cleaner_id = v_cleaner;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'an inbound message was not attached to the people it came from'; end if;

  -- TWILIO RETRIES. The same MessageSid arriving twice must not show the
  -- customer's sentence twice in the thread.
  v_again := record_inbound_message('SM-verify-1', '+12145550143', '+19725550100', 'Can we move Tuesday?');
  if v_again is not null then v_fail := v_fail+1;
    raise warning 'a duplicate delivery was recorded a second time'; end if;
  select count(*) into v_count from messages where provider_id = 'SM-verify-1';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a retried webhook produced % rows', v_count; end if;

  -- A number in nobody's record is still recorded. Dropping it would mean a
  -- new customer texting the business disappears.
  v_msg := record_inbound_message('SM-verify-2', '+19725559999', '+19725550100', 'do you do move-outs?');
  if v_msg is null then v_fail := v_fail+1;
    raise warning 'a message from an unknown number was dropped'; end if;
  select count(*) into v_count from messages
   where id = v_msg and customer_id is null and cleaner_id is null;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'an unattached message was attached to somebody'; end if;

  -- ------------------------------------------------------------------- STOP --
  -- The whole point of doing this by number: she is opted out as a cleaner AND
  -- as a customer, because she has one handset and made one request.
  v_count := set_sms_opt_out_by_phone('+12145550143', true, 'replied STOP');
  if v_count < 2 then v_fail := v_fail+1;
    raise warning 'STOP touched only % records', v_count; end if;

  select sms_opted_out_at into v_opted from profiles where id = v_profile;
  select sms_opted_out_at into v_cust_opted from customers where id = v_cust;
  if v_opted is null then v_fail := v_fail+1;
    raise warning 'STOP did not reach the cleaner profile'; end if;
  if v_cust_opted is null then v_fail := v_fail+1;
    raise warning 'STOP did not reach the customer record'; end if;

  -- START is the other half carriers require.
  perform set_sms_opt_out_by_phone('214-555-0143', false, null);
  select sms_opted_out_at into v_opted from profiles where id = v_profile;
  if v_opted is not null then v_fail := v_fail+1;
    raise warning 'START did not clear the opt-out'; end if;

  -- --------------------------------------------------------------- outbound --
  v_msg := record_message('job:' || v_job || ':sms.visit_reminder', 'visit.reminder',
                          'sms', 'reminder body', '+12145550143', v_cust, null, null, v_job);
  if v_msg is null then v_fail := v_fail+1;
    raise warning 'a reminder was not recorded'; end if;

  -- The sweep runs hourly. Without the key it reminds her every hour.
  v_again := record_message('job:' || v_job || ':sms.visit_reminder', 'visit.reminder',
                            'sms', 'reminder body', '+12145550143', v_cust, null, null, v_job);
  if v_again is not null then v_fail := v_fail+1;
    raise warning 'the same reminder was recorded twice'; end if;

  -- A person typing gets no key, and may say the same thing twice on purpose.
  if record_message(null, 'inbox.reply', 'sms', 'on our way', '+12145550143', v_cust) is null
    then v_fail := v_fail+1; raise warning 'a typed reply was refused'; end if;
  if record_message(null, 'inbox.reply', 'sms', 'on our way', '+12145550143', v_cust) is null
    then v_fail := v_fail+1; raise warning 'a repeated typed reply was deduplicated'; end if;

  -- ------------------------------------------------------------ automations --
  v_auto := schedule_automation('job:' || v_job || ':reminder', 'job.reminder',
                                'sms.visit_reminder', 'job', v_job, now() - interval '1 minute');
  if v_auto is null then v_fail := v_fail+1;
    raise warning 'an action could not be scheduled'; end if;

  v_auto2 := schedule_automation('job:' || v_job || ':reminder', 'job.reminder',
                                 'sms.visit_reminder', 'job', v_job, now() - interval '1 minute');
  if v_auto2 is not null then v_fail := v_fail+1;
    raise warning 'the same action was scheduled twice'; end if;

  -- A VISIT THAT MOVES takes its unfired reminder with it.
  if not reschedule_automation('job:' || v_job || ':reminder', now() + interval '2 days')
    then v_fail := v_fail+1; raise warning 'a moved visit did not move its reminder'; end if;
  select scheduled_for into v_when from automations where id = v_auto;
  if v_when < now() then v_fail := v_fail+1;
    raise warning 'the reminder did not move'; end if;

  -- Not due yet: the sweep must leave it alone.
  select count(*) into v_claimed from claim_due_automations(v_owner, 10);
  if v_claimed <> 0 then v_fail := v_fail+1;
    raise warning 'a reminder that is not due was claimed'; end if;

  perform reschedule_automation('job:' || v_job || ':reminder', now() - interval '1 minute');

  select count(*) into v_claimed from claim_due_automations(v_owner, 10);
  if v_claimed <> 1 then v_fail := v_fail+1;
    raise warning 'a due reminder was not claimed (got %)', v_claimed; end if;

  -- THE LEASE. A second sweep — the scheduled one and one somebody kicked by
  -- hand — must not text the customer about the same Tuesday twice.
  select count(*) into v_claimed from claim_due_automations(gen_random_uuid(), 10);
  if v_claimed <> 0 then v_fail := v_fail+1;
    raise warning 'a leased reminder was claimed by a second sweep'; end if;

  -- A settle from somebody who does not hold the lease changes nothing.
  if settle_automation(v_auto, gen_random_uuid(), 'sent') then v_fail := v_fail+1;
    raise warning 'a stranger settled a lease they did not hold'; end if;

  -- Failure releases rather than fires, so the next sweep picks it up.
  if not settle_automation(v_auto, v_owner, 'failed', 'twilio timeout') then v_fail := v_fail+1;
    raise warning 'the lease holder could not settle'; end if;
  select fired_at into v_fired from automations where id = v_auto;
  if v_fired is not null then v_fail := v_fail+1;
    raise warning 'a failed action was marked fired'; end if;

  select count(*) into v_claimed from claim_due_automations(v_owner, 10);
  if v_claimed <> 1 then v_fail := v_fail+1;
    raise warning 'a released action was not picked up again'; end if;

  if not settle_automation(v_auto, v_owner, 'sent', null, v_msg) then v_fail := v_fail+1;
    raise warning 'a sent action could not be settled'; end if;
  select fired_at into v_fired from automations where id = v_auto;
  if v_fired is null then v_fail := v_fail+1;
    raise warning 'a sent action was not marked fired'; end if;

  -- A fired action is history. It does not move and it does not fire again.
  if reschedule_automation('job:' || v_job || ':reminder', now() + interval '1 day')
    then v_fail := v_fail+1; raise warning 'a fired action was rescheduled'; end if;
  select count(*) into v_claimed from claim_due_automations(v_owner, 10);
  if v_claimed <> 0 then v_fail := v_fail+1;
    raise warning 'a fired action was claimed again'; end if;

  -- ---------------------------------------------------------------- ratings --
  -- Not finished yet: nothing to rate, and a link somebody is guessing at
  -- learns nothing.
  if record_rating(v_job, 5) is not null then v_fail := v_fail+1;
    raise warning 'a clean that had not happened was rated'; end if;

  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_job, v_cleaner, 5610);
  update jobs set status = 'complete', completed_at = now() where id = v_job;

  v_rating := record_rating(v_job, 5, 'spotless');
  if v_rating is null then v_fail := v_fail+1;
    raise warning 'a finished clean could not be rated'; end if;

  -- THE RATING IS AN INPUT TO THE ELIGIBILITY GATE, so it has to reach the
  -- column the gate reads — not sit in a table nothing joins to.
  --
  -- Against the prior 0024 introduced, not a plain average: (5*4.2 + 5)/6.
  -- A single review moves her standing without deciding it.
  select rating into v_score from cleaners where id = v_cleaner;
  if v_score <> 4.33 then v_fail := v_fail+1;
    raise warning 'the cleaner standing did not follow the rating (got %)', v_score; end if;

  -- Changing your mind replaces what you said; it does not add a second vote.
  perform record_rating(v_job, 2, 'on reflection');
  select count(*) into v_count from ratings where job_id = v_job;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a second rating from one customer produced % rows', v_count; end if;

  -- (5*4.2 + 2)/6 = 3.83. Marked down hard by one two-star, and NOT ejected
  -- from the marketplace by it — which is the whole argument for the prior.
  select rating into v_score from cleaners where id = v_cleaner;
  if v_score <> 3.83 then v_fail := v_fail+1;
    raise warning 'a revised rating did not reach the gate (got %)', v_score; end if;

  -- A score outside the range is somebody editing a request body.
  perform record_rating(v_job, 11);
  select score into v_score from ratings where job_id = v_job;
  if v_score <> 5 then v_fail := v_fail+1;
    raise warning 'a score of 11 was stored as %', v_score; end if;

  if v_fail > 0 then raise exception '% communications assertions failed', v_fail; end if;
  raise notice 'communications passed';
end $$;
SQL
echo "  two-way messaging and automations verified"

echo "  checking leads, job costing and churn risk"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_job uuid; v_lead uuid; v_auto uuid;
  v_w2 uuid; v_1099 uuid; v_count integer; v_fail integer := 0;
  v_consent timestamptz; v_first timestamptz; v_second timestamptz;
  v_revenue integer; v_cost integer; v_margin integer; v_over integer;
  v_risk boolean; v_days integer; v_plan uuid;
begin
  -- ------------------------------------------------------------------ leads --
  v_lead := record_lead('Dana','Reyes','dana@example.com','(214) 555-0143',
                        '9 Reply Road, Plano TX','75024','standard','standard','biweekly',
                        3, 2, 0, 17000, 138, null, 'I agree to texts', null, 'website');
  if v_lead is null then v_fail := v_fail+1;
    raise warning 'an enquiry could not be recorded'; end if;

  select sms_consent_at into v_consent from leads where id = v_lead;
  if v_consent is null then v_fail := v_fail+1;
    raise warning 'consent language was presented but no timestamp was stored'; end if;

  -- NO LANGUAGE, NO CONSENT. A2P evidence is the wording plus the moment, not
  -- a boolean somebody remembers ticking.
  if (select sms_consent_at from leads
       where id = record_lead('No','Consent',null,'+12145550199','1 A St','75024',
                              'standard','standard','one_time',2,1,0,15000,120,
                              null, null, null, 'website')) is not null then
    v_fail := v_fail+1; raise warning 'consent was recorded with no language presented'; end if;

  -- TIME TO FIRST RESPONSE is the KPI of the whole phase, so it is the FIRST
  -- answer, never the latest: a second reply must not reset the clock.
  if not mark_lead_responded(v_lead, now() - interval '10 minutes') then v_fail := v_fail+1;
    raise warning 'a first response was not recorded'; end if;
  select first_response_at into v_first from leads where id = v_lead;

  if mark_lead_responded(v_lead) then v_fail := v_fail+1;
    raise warning 'a second reply was treated as the first'; end if;
  select first_response_at into v_second from leads where id = v_lead;
  if v_first is distinct from v_second then v_fail := v_fail+1;
    raise warning 'a second reply moved the response clock'; end if;

  -- SETTING A STATUS STOPS THE CHASE. Otherwise the queue texts somebody who
  -- booked yesterday, which is the failure everybody has had from a CRM.
  v_auto := schedule_automation('lead:' || v_lead || ':nudge', 'lead.received',
                                'sms.lead_nudge_1', 'lead', v_lead, now() + interval '2 hours');
  perform set_lead_status(v_lead, 'won');

  select count(*) into v_count from automations
   where id = v_auto and fired_at is not null and outcome = 'canceled';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'winning a lead did not cancel its nudges'; end if;

  select count(*) into v_count from claim_due_automations(gen_random_uuid(), 10);
  if v_count <> 0 then v_fail := v_fail+1;
    raise warning 'a canceled nudge was still claimable'; end if;

  -- ------------------------------------------------------------- costing ----
  insert into customers (first_name, last_name) values ('Costing','Test')
    returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '5 Cost Court', 'Plano', '75024', 3, 2) returning id into v_prop;

  -- A CONTRACTOR COSTS HER PAYOUT AND NOTHING ELSE. She absorbs her own
  -- windshield time -- the durable edge the build plan identifies.
  insert into cleaners (full_name, type, status, rating, background_check_cleared,
                        default_payout_rate)
    values ('Marisol 1099', 'contractor_1099', 'active', 4.8, true, 0.33)
    returning id into v_1099;

  insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                    completed_at, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'complete', 'standard', 'biweekly',
            now() - interval '2 days', now() - interval '2 days', 17000, 138)
    returning id into v_job;
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_job, v_1099, 5610);
  insert into time_entries (job_id, cleaner_id, clock_in_at, clock_out_at,
                            clean_minutes, drive_minutes, drive_miles)
    values (v_job, v_1099, now() - interval '2 days', now() - interval '2 days',
            160, 25, 12);

  select revenue_cents, cost_cents, margin_cents, minutes_over_estimate
    into v_revenue, v_cost, v_margin, v_over
    from job_margins where job_id = v_job;

  if v_cost <> 5610 then v_fail := v_fail+1;
    raise warning 'a contractor clean cost % rather than her payout of 5610', v_cost; end if;
  if v_margin <> 17000 - 5610 then v_fail := v_fail+1;
    raise warning 'contractor margin came out at %', v_margin; end if;
  -- 160 actual against 138 quoted. Persistently positive means we under-quote
  -- time, which is a pricing problem rather than a cleaner problem.
  if v_over <> 22 then v_fail := v_fail+1;
    raise warning 'minutes over estimate came out at %, want 22', v_over; end if;

  -- A W-2 COSTS HOURS x RATE x BURDEN, INCLUDING THE DRIVE, because under the
  -- FLSA that time is owed. This is the number the whole dispatch engine is
  -- comparing against.
  insert into cleaners (full_name, type, status, rating, background_check_cleared,
                        hourly_rate_cents, guaranteed_hours_per_week,
                        employer_burden_rate, uses_company_vehicle, drive_time_paid)
    values ('Shonda W2', 'w2_core', 'active', 4.9, true, 1750, 40, 0.15, true, true)
    returning id into v_w2;

  insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                    completed_at, price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'complete', 'standard', 'biweekly',
            now() - interval '1 day', now() - interval '1 day', 17000, 138)
    returning id into v_job;
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_job, v_w2, 0);
  insert into time_entries (job_id, cleaner_id, clock_in_at, clock_out_at,
                            clean_minutes, drive_minutes, drive_miles)
    values (v_job, v_w2, now() - interval '1 day', now() - interval '1 day',
            120, 30, 18);

  select cost_cents into v_cost from job_margins where job_id = v_job;
  -- (120 + 30) / 60 * 1750 * 1.15 = 5031.25 -> 5031. The company truck means
  -- no mileage: it is a fixed cost and belongs nowhere near a per-job number.
  if v_cost <> 5031 then v_fail := v_fail+1;
    raise warning 'a W-2 clean cost % cents, want 5031', v_cost; end if;

  -- ---------------------------------------------------------------- at risk --
  insert into recurring_plans (customer_id, property_id, freq, service,
                               agreed_price_cents, estimated_minutes, active, anchor_date)
    values (v_cust, v_prop, 'weekly', 'standard', 16000, 138, true, current_date - 21)
    returning id into v_plan;

  -- Two days since the last clean on a weekly plan: not at risk.
  select at_risk into v_risk from customer_at_risk where customer_id = v_cust;
  if v_risk then v_fail := v_fail+1;
    raise warning 'a customer cleaned yesterday was flagged at risk'; end if;

  -- Move the last clean back three weeks. A weekly customer at 21 days has
  -- missed two, which is where churn is still recoverable.
  update jobs set completed_at = now() - interval '21 days'
   where customer_id = v_cust and status = 'complete';

  select at_risk, days_since_last into v_risk, v_days
    from customer_at_risk where customer_id = v_cust;
  if not v_risk then v_fail := v_fail+1;
    raise warning 'a weekly customer at % days was not flagged', v_days; end if;

  -- A VISIT ON THE CALENDAR ENDS IT. However long ago the last one was, a
  -- customer booked for Thursday is not churning.
  insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                    price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'weekly',
            now() + interval '3 days', 16000, 138);

  select at_risk into v_risk from customer_at_risk where customer_id = v_cust;
  if v_risk then v_fail := v_fail+1;
    raise warning 'a customer with a booked visit was flagged at risk'; end if;

  if v_fail > 0 then raise exception '% growth assertions failed', v_fail; end if;
  raise notice 'leads, costing and churn passed';
end $$;
SQL
echo "  leads, job costing and churn risk verified"

echo "  checking the recruiting funnel"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_app uuid; v_app2 uuid; v_cleaner uuid; v_again uuid;
  v_cust uuid; v_prop uuid; v_job uuid; v_status application_status;
  v_rating numeric; v_count integer; v_fail integer := 0; v_eligible boolean;
begin
  v_app := record_application('Nadia','Okafor','nadia@example.com','+12145550177',
                              3.5, true, true, array['75024','75025'],
                              'contractor_1099', true, 'referral',
                              '{"why":"reliable work"}'::jsonb, 'I agree to texts');
  if v_app is null then v_fail := v_fail+1;
    raise warning 'an application could not be recorded'; end if;

  -- ------------------------------------------------------- the state machine
  -- The order of these states IS the hiring process. Skipping one is not a
  -- shortcut, it is hiring somebody whose check never came back.
  if advance_application(v_app, 'background_cleared') then v_fail := v_fail+1;
    raise warning 'an application cleared a check that was never run'; end if;

  if not advance_application(v_app, 'screened', null, null, 78, 'strong answers')
    then v_fail := v_fail+1; raise warning 'a submitted application could not be screened'; end if;
  if not advance_application(v_app, 'background_pending', 'checkr_abc')
    then v_fail := v_fail+1; raise warning 'a screened application could not go to check'; end if;

  -- Not cleared yet: activation must refuse. background_check_cleared is
  -- described in 0003 as never overridable, and this is what keeps that true.
  begin
    v_cleaner := activate_cleaner(v_app);
    v_fail := v_fail+1;
    raise warning 'a cleaner was activated before her check came back';
  exception when check_violation then null;
  end;

  if not advance_application(v_app, 'background_cleared') then v_fail := v_fail+1;
    raise warning 'a pending check could not be cleared'; end if;

  -- A CONTRACTOR WITHOUT INSURANCE. The gate reads the expiry date, so
  -- activating with no date passes the gate for ever instead of failing it.
  update applications set insurance_expires_on = null where id = v_app;
  begin
    v_cleaner := activate_cleaner(v_app);
    v_fail := v_fail+1;
    raise warning 'an uninsured contractor was activated';
  exception when check_violation then null;
  end;
  update applications set insurance_expires_on = current_date + 180 where id = v_app;

  -- ------------------------------------------------------------- activation --
  v_cleaner := activate_cleaner(v_app);
  if v_cleaner is null then v_fail := v_fail+1;
    raise warning 'a cleared application could not be activated'; end if;

  select status into v_status from applications where id = v_app;
  if v_status <> 'activated' then v_fail := v_fail+1;
    raise warning 'activation left the application at %', v_status; end if;

  -- Idempotent: a retried request must not put two of one person on the roster.
  -- Two rows would double-count her hours and let her hold two offers on one job.
  v_again := activate_cleaner(v_app);
  if v_again is distinct from v_cleaner then v_fail := v_fail+1;
    raise warning 'activating twice produced a second cleaner'; end if;
  select count(*) into v_count from cleaners where full_name = 'Nadia Okafor';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning '% roster entries for one person', v_count; end if;

  -- ============================================================ THE POINT ===
  -- THE FUNNEL HAS TO LEAD SOMEWHERE. The 0003 gate reads
  -- coalesce(rating, 0) >= 3.9, so a cleaner with no rating is ineligible for
  -- everything — and a brand-new cleaner has no rating by definition. Without
  -- the provisional seed she is activated, appears on the roster, and is never
  -- offered a single job, silently.
  select rating into v_rating from cleaners where id = v_cleaner;
  if v_rating is null then v_fail := v_fail+1;
    raise warning 'an activated cleaner has no rating and can never be offered work'; end if;
  if v_rating < 3.9 then v_fail := v_fail+1;
    raise warning 'a new cleaner was seeded at %, below the 3.9 floor', v_rating; end if;

  -- And prove it against the gate itself rather than against the number.
  insert into customers (first_name, last_name) values ('Supply','Test')
    returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '1 Supply Street', 'Plano', '75024', 3, 2) returning id into v_prop;
  insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                    price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '4 days', 17000, 138)
    returning id into v_job;

  if not cleaner_is_eligible(v_cleaner, v_job) then v_fail := v_fail+1;
    raise warning 'a freshly activated cleaner is not eligible for any work'; end if;

  -- Her declared zips are honoured: 75024 is hers, 76102 is not.
  update properties set zip = '76102' where id = v_prop;
  if cleaner_is_eligible(v_cleaner, v_job) then v_fail := v_fail+1;
    raise warning 'a cleaner was eligible outside her declared service area'; end if;
  update properties set zip = '75024' where id = v_prop;

  -- -------------------------------------------------------------- the prior --
  -- ONE BAD REVIEW MUST NOT END A CAREER. A floor a single data point can
  -- trigger is a lottery, not a quality bar.
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_job, v_cleaner, 5610);
  update jobs set status = 'complete', completed_at = now() where id = v_job;

  perform record_rating(v_job, 3, 'fine, not great');
  select rating into v_rating from cleaners where id = v_cleaner;
  -- (5*4.2 + 3)/6 = 4.0: marked down, still working.
  if v_rating <> 4.0 then v_fail := v_fail+1;
    raise warning 'one three-star put her at % (want 4.00)', v_rating; end if;
  if not cleaner_is_eligible(v_cleaner, v_job) then v_fail := v_fail+1;
    raise warning 'one three-star review ended a career'; end if;

  -- A PATTERN IS DIFFERENT. Eight more threes and she is under the floor,
  -- which is the outcome the floor exists for.
  for v_count in 1..8 loop
    insert into customers (first_name, last_name) values ('Rater', v_count::text)
      returning id into v_cust;
    insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                      completed_at, price_cents, estimated_clean_minutes)
      values (v_cust, v_prop, 'complete', 'standard', 'biweekly',
              now() - interval '1 day', now() - interval '1 day', 17000, 138)
      returning id into v_job;
    insert into job_assignments (job_id, cleaner_id, payout_cents)
      values (v_job, v_cleaner, 5610);
    perform record_rating(v_job, 3);
  end loop;

  select rating into v_rating from cleaners where id = v_cleaner;
  if v_rating >= 3.9 then v_fail := v_fail+1;
    raise warning 'nine three-star reviews left her at %, above the floor', v_rating; end if;

  -- ------------------------------------------------------------- rejection --
  v_app2 := record_application('Rejected','Applicant',null,'+12145550188',
                               0, false, true, '{}', 'contractor_1099', false, null, null, null);
  if not advance_application(v_app2, 'rejected', 'no transport') then v_fail := v_fail+1;
    raise warning 'an application could not be rejected'; end if;
  -- Rejection is final here. A mistake is a NEW application, which leaves an
  -- honest record rather than an edited one.
  if advance_application(v_app2, 'screened') then v_fail := v_fail+1;
    raise warning 'a rejected application was quietly reopened'; end if;

  -- And an activated one cannot be un-hired by an update either.
  if advance_application(v_app, 'rejected', 'changed our mind') then v_fail := v_fail+1;
    raise warning 'an activated application was rejected after the fact'; end if;

  if v_fail > 0 then raise exception '% recruiting assertions failed', v_fail; end if;
  raise notice 'recruiting funnel passed';
end $$;
SQL
echo "  recruiting funnel verified"

echo "  checking the Housecall Pro import"
as_super $PSQL -d "$DB" -f scripts/verify-imported-visit-replay.sql
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_again uuid; v_prop uuid; v_job uuid; v_plan uuid; v_cleaner uuid;
  v_count integer; v_fail integer := 0; v_price integer; v_notes text;
  v_verdict text; v_one_time boolean; v_locked boolean; v_beds integer;
  v_incumbent uuid;
begin
  -- ------------------------------------------------------------ idempotent --
  -- A migration is run, found wanting, fixed and run again. Often against a
  -- database somebody is already using.
  v_cust := import_customer('HCP-1','Dana','Reyes','dana@example.com','(214) 555-0143',
                            'gate code 1234', current_date - 400);
  v_again := import_customer('HCP-1','Dana','Reyes-Smith','dana@example.com','(214) 555-0143',
                             'gate code 1234', null);
  if v_again is distinct from v_cust then v_fail := v_fail+1;
    raise warning 'a second import created a second customer'; end if;
  select count(*) into v_count from customers where hcp_customer_id = 'HCP-1';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning '% customers for one HCP id', v_count; end if;

  -- The export is the system of record for contact details during the parallel
  -- run, so a changed surname comes across.
  select last_name into v_notes from customers where id = v_cust;
  if v_notes <> 'Reyes-Smith' then v_fail := v_fail+1;
    raise warning 'a re-import did not update the name (got %)', v_notes; end if;

  -- But a note typed HERE is newer than the export and must survive a re-run.
  update customers set notes = notes || E'\n' || 'prefers Thursdays' where id = v_cust;
  perform import_customer('HCP-1','Dana','Reyes-Smith',null,null,'gate code 1234', null);
  select notes into v_notes from customers where id = v_cust;
  if position('prefers Thursdays' in v_notes) = 0 then v_fail := v_fail+1;
    raise warning 'a re-import destroyed a note somebody typed here'; end if;

  -- ------------------------------------------------------------- property ---
  v_prop := import_property('HCP-1:9 reply rd', v_cust, '9 Reply Rd', 'Plano', '75024',
                            'TX', 3, 2, 0);
  if v_prop is null then v_fail := v_fail+1;
    raise warning 'a property could not be imported'; end if;

  -- Somebody counts the rooms on site and corrects them. A re-run of the
  -- importer must not put the export's guess back.
  update properties set bedrooms = 4, size_verified_source = 'onsite' where id = v_prop;
  perform import_property('HCP-1:9 reply rd', v_cust, '9 Reply Rd', 'Plano', '75024',
                          'TX', 3, 2, 0);
  select bedrooms into v_beds from properties where id = v_prop;
  if v_beds <> 4 then v_fail := v_fail+1;
    raise warning 'a re-import overwrote a verified room count with the export''s guess'; end if;

  -- ------------------------------------------------------------ continuity --
  -- WHY HISTORY IS IMPORTED AT ALL. A completed job is what makes a cleaner the
  -- incumbent (0016), and continuity is what stops every existing customer
  -- being re-auctioned to a stranger in week one.
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Marisol Import', 'contractor_1099', 'active', 4.7, true) returning id into v_cleaner;

  v_job := import_job('HCP-JOB-1', v_cust, v_prop, 'standard', 'biweekly', 17000, 138,
                      'complete', now() - interval '10 days', null, now() - interval '10 days');
  perform import_assignment(v_job, v_cleaner);

  insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                    price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '4 days', 17000, 138)
    returning id into v_job;

  select incumbent_cleaner_id into v_incumbent from job_continuity where job_id = v_job;
  if v_incumbent is distinct from v_cleaner then v_fail := v_fail+1;
    raise warning 'imported history did not make her the incumbent (got %)', v_incumbent; end if;

  -- Re-running must not produce a second job for one HCP id.
  perform import_job('HCP-JOB-1', v_cust, v_prop, 'standard', 'biweekly', 17000, 138,
                     'complete', now() - interval '10 days', null, now() - interval '10 days');
  select count(*) into v_count from jobs where hcp_job_id = 'HCP-JOB-1';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning '% jobs for one HCP id', v_count; end if;

  -- ====================================================== THE LEGACY RATE ===
  -- From the build plan's risk list: the 9 August increase applies to NEW
  -- customers only, and the first regenerated quote must not silently raise
  -- every long-standing customer's price.
  v_plan := import_recurring_plan('HCP-PLAN-1', v_cust, v_prop, 'biweekly', 'standard',
                                  15000, 138, current_date - 30, true);
  select agreed_price_cents, price_locked into v_price, v_locked
    from recurring_plans where id = v_plan;

  if v_price <> 15000 then v_fail := v_fail+1;
    raise warning 'the legacy rate came across as % rather than 15000', v_price; end if;
  if not v_locked then v_fail := v_fail+1;
    raise warning 'an imported plan was not price-locked'; end if;

  -- A plan cannot be imported without the price the customer actually pays.
  -- Deriving it from the book is the exact bug this guards against.
  begin
    perform import_recurring_plan('HCP-PLAN-2', v_cust, v_prop, 'weekly', 'standard',
                                  null, 138, current_date, true);
    v_fail := v_fail+1;
    raise warning 'a plan was imported with no agreed price';
  exception when check_violation then null;
  end;

  -- A re-run must not "correct" the locked rate to the current book.
  perform import_recurring_plan('HCP-PLAN-1', v_cust, v_prop, 'biweekly', 'standard',
                                17000, 138, current_date - 30, true);
  select agreed_price_cents into v_price from recurring_plans where id = v_plan;
  if v_price <> 15000 then v_fail := v_fail+1;
    raise warning 'a re-import raised a locked legacy rate to %', v_price; end if;

  -- ---------------------------------------------------------- the audit -----
  -- setup.md item 7 as a list rather than a worry: this customer pays $150
  -- against a book price of $170 for a 3bd/2ba fortnightly.
  select verdict, paying_one_time_rate into v_verdict, v_one_time
    from recurring_price_audit where plan_id = v_plan;
  if v_verdict <> 'undercharged' then v_fail := v_fail+1;
    raise warning 'the audit called a $150 plan against a $170 book price %', v_verdict; end if;

  -- THE SHAPE setup.md NAMES: a recurring customer paying the ONE-TIME rate,
  -- which is what happens when the frequency discount was meant to be applied
  -- by hand after booking and nobody did.
  update recurring_plans
     set agreed_price_cents = (select total_cents from quote_price('standard','one_time',4,2,0,1,1,1))
   where id = v_plan;

  select verdict, paying_one_time_rate into v_verdict, v_one_time
    from recurring_price_audit where plan_id = v_plan;
  if not v_one_time then v_fail := v_fail+1;
    raise warning 'a fortnightly customer on the one-time rate was not flagged'; end if;
  if v_verdict <> 'overcharged' then v_fail := v_fail+1;
    raise warning 'a customer paying the one-time rate was called %', v_verdict; end if;

  -- The audit corrects nothing. Every row is a conversation with a customer,
  -- and a migration that silently re-priced them would be the fault it detects.
  select agreed_price_cents into v_price from recurring_plans where id = v_plan;
  if v_price = 15000 then v_fail := v_fail+1;
    raise warning 'the audit changed a price'; end if;

  if v_fail > 0 then raise exception '% import assertions failed', v_fail; end if;
  raise notice 'Housecall Pro import passed';
end $$;
SQL
echo "  Housecall Pro import verified"

# --- 0029: every room the export states --------------------------------------
echo "  checking imported room counts"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_fail integer := 0; r record;
begin
  v_cust := import_customer('HCP-ROOMS','Room','Counts');

  -- A house with no utility room. Before 0029 it was audited as having one.
  v_prop := import_property('HCP-ROOMS:1 a st', v_cust, '1 A St', 'Plano', '75024', 'TX',
                            3, 2, 0, null, null, 1, 1, 0);
  select * into r from properties where id = v_prop;
  if r.utility_rooms <> 0 or r.kitchens <> 1 or r.living_rooms <> 1 or r.bedrooms <> 3 then
    v_fail := v_fail+1;
    raise warning 'room counts not stored as given: % kitchens, % living, % utility, % beds',
      r.kitchens, r.living_rooms, r.utility_rooms, r.bedrooms; end if;

  -- Not stated is not zero: a re-run without room data keeps what is there.
  perform import_property('HCP-ROOMS:1 a st', v_cust, '1 A St', 'Plano', '75024');
  select * into r from properties where id = v_prop;
  if r.bedrooms <> 3 or r.bathrooms <> 2 or r.utility_rooms <> 0 then v_fail := v_fail+1;
    raise warning 'a re-run with no room counts reset them: % beds, % baths, % utility',
      r.bedrooms, r.bathrooms, r.utility_rooms; end if;

  -- A newer export's counts still apply to an unverified property...
  perform import_property('HCP-ROOMS:1 a st', v_cust, '1 A St', 'Plano', '75024', 'TX',
                          4, 2, 1, null, null, 1, 2, 1);
  select * into r from properties where id = v_prop;
  if r.bedrooms <> 4 or r.living_rooms <> 2 or r.utility_rooms <> 1 then v_fail := v_fail+1;
    raise warning 'a re-run did not update unverified room counts'; end if;

  -- ...and never to one somebody counted on site.
  update properties set kitchens = 2, size_verified_source = 'onsite' where id = v_prop;
  perform import_property('HCP-ROOMS:1 a st', v_cust, '1 A St', 'Plano', '75024', 'TX',
                          1, 1, 0, null, null, 1, 1, 0);
  select * into r from properties where id = v_prop;
  if r.kitchens <> 2 or r.bedrooms <> 4 then v_fail := v_fail+1;
    raise warning 'a re-run overwrote room counts verified on site'; end if;

  -- Defaults for a brand-new property with nothing stated are 0001's.
  v_prop := import_property('HCP-ROOMS:2 b st', v_cust, '2 B St', 'Plano', '75024');
  select * into r from properties where id = v_prop;
  if r.bedrooms <> 0 or r.kitchens <> 1 or r.living_rooms <> 1 or r.utility_rooms <> 1 then
    v_fail := v_fail+1; raise warning 'a property with no counts did not get the column defaults'; end if;

  if v_fail > 0 then raise exception '% room count assertions failed', v_fail; end if;
  raise notice 'imported room counts passed';
end $$;
SQL
echo "  imported room counts verified"

echo "  checking push subscriptions"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_profile uuid; v_cleaner uuid; v_sub uuid; v_again uuid;
  v_count integer; v_fail integer := 0; v_failures integer; v_used timestamptz;
begin
  v_profile := uuid_generate_v4();
  insert into auth.users (id, email, raw_user_meta_data)
  values (v_profile, 'push@example.com',
          '{"role":"cleaner","full_name":"Push Cleaner","phone":"+12145550166"}'::jsonb);
  insert into cleaners (profile_id, full_name, type, status, rating, background_check_cleared)
    values (v_profile, 'Push Cleaner', 'contractor_1099', 'active', 4.6, true)
    returning id into v_cleaner;

  v_sub := save_push_subscription(v_profile, 'https://fcm.googleapis.com/x/1', 'p', 'a', 'iPhone');
  if v_sub is null then v_fail := v_fail+1;
    raise warning 'a subscription could not be saved'; end if;

  -- The subscription is attached to her cleaner row, which is how the sweep
  -- finds it without a second lookup per offer.
  select count(*) into v_count from push_subscriptions
   where id = v_sub and cleaner_id = v_cleaner;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a subscription was not attached to the cleaner'; end if;

  -- A BROWSER RE-SUBSCRIBES ON ITS OWN SCHEDULE. Treating each one as new
  -- leaves a table of dead endpoints that every sweep tries and fails on.
  v_again := save_push_subscription(v_profile, 'https://fcm.googleapis.com/x/1', 'p2', 'a2', 'iPhone');
  if v_again is distinct from v_sub then v_fail := v_fail+1;
    raise warning 're-subscribing created a second row'; end if;
  select count(*) into v_count from push_subscriptions where profile_id = v_profile;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning '% rows for one endpoint', v_count; end if;

  -- One cleaner, two devices: the phone and the tablet in the van. Both ring.
  perform save_push_subscription(v_profile, 'https://web.push.apple.com/y/2', 'p', 'a', 'iPad');
  select count(*) into v_count from push_targets(array[v_cleaner]);
  if v_count <> 2 then v_fail := v_fail+1;
    raise warning 'push_targets returned % endpoints for two devices', v_count; end if;

  -- Failures accumulate, and past the threshold the endpoint is left out
  -- rather than deleted — a push service having a bad week is not a reason to
  -- make a cleaner re-enable notifications.
  for v_count in 1..5 loop
    perform settle_push('https://web.push.apple.com/y/2', false);
  end loop;
  select failures into v_failures from push_subscriptions
   where endpoint = 'https://web.push.apple.com/y/2';
  if v_failures <> 5 then v_fail := v_fail+1;
    raise warning 'failures counted %, want 5', v_failures; end if;

  select count(*) into v_count from push_targets(array[v_cleaner]);
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a repeatedly failing endpoint was still targeted'; end if;

  -- A success resets it and stamps the row: the endpoint came back.
  perform settle_push('https://web.push.apple.com/y/2', true);
  select failures, last_used_at into v_failures, v_used from push_subscriptions
   where endpoint = 'https://web.push.apple.com/y/2';
  if v_failures <> 0 then v_fail := v_fail+1;
    raise warning 'a successful push did not reset the failure count'; end if;
  if v_used is null then v_fail := v_fail+1;
    raise warning 'a successful push did not stamp the row'; end if;

  -- 404 or 410 from the push service: gone for good.
  if not delete_push_subscription('https://web.push.apple.com/y/2') then v_fail := v_fail+1;
    raise warning 'a dead subscription could not be deleted'; end if;
  if delete_push_subscription('https://web.push.apple.com/y/2') then v_fail := v_fail+1;
    raise warning 'deleting a subscription twice reported a second deletion'; end if;

  if v_fail > 0 then raise exception '% push assertions failed', v_fail; end if;
  raise notice 'push subscriptions passed';
end $$;
SQL
echo "  push subscriptions verified"

echo "  checking the client app: profiles, tips and visit progress"
as_super $PSQL -d "$DB" <<'SQL'
do $$
declare
  v_cust uuid; v_prop uuid; v_job uuid; v_cleaner uuid; v_other uuid;
  v_count integer; v_fail integer := 0; v_payout uuid; v_rating uuid;
  v_tip integer; v_fee integer; v_net integer; v_stage text; v_rooms integer;
  v_highlights text[]; v_note text;
begin
  insert into customers (first_name, last_name, phone)
    values ('Alex','Mercer','+12145550222') returning id into v_cust;
  insert into properties (customer_id, street, city, zip, bedrooms, bathrooms)
    values (v_cust, '4 Las Colinas Blvd', 'Irving', '75039', 3, 2) returning id into v_prop;
  insert into cleaners (full_name, type, status, rating, background_check_cleared,
                        bio, specialties, languages, hired_on, profile_published)
    values ('Maria Gonzalez', 'contractor_1099', 'active', 4.9, true,
            'I have cleaned homes in DFW for three years.',
            array['recurring','pet_friendly'], array['es'],
            current_date - 1100, true)
    returning id into v_cleaner;

  -- ------------------------------------------------------------- profiles --
  select count(*) into v_count from cleaner_profiles where id = v_cleaner;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a published cleaner did not appear in the profile view'; end if;

  -- PUBLISHING IS A CHOICE. Being activated puts her on the roster; it does
  -- not put her face in front of customers.
  insert into cleaners (full_name, type, status, rating, background_check_cleared)
    values ('Unpublished Cleaner', 'contractor_1099', 'active', 4.7, true)
    returning id into v_other;
  select count(*) into v_count from cleaner_profiles where id = v_other;
  if v_count <> 0 then v_fail := v_fail+1;
    raise warning 'an unpublished cleaner was shown to customers'; end if;

  -- A cleaner who leaves stops being shown, without anybody unpublishing her.
  update cleaners set status = 'terminated' where id = v_cleaner;
  select count(*) into v_count from cleaner_profiles where id = v_cleaner;
  if v_count <> 0 then v_fail := v_fail+1;
    raise warning 'a terminated cleaner was still on show'; end if;
  update cleaners set status = 'active' where id = v_cleaner;

  -- ============================ THE EXPOSURE BOUNDARY ======================
  -- The whole reason this is a view rather than a policy: a row policy on
  -- `cleaners` would hand a customer her pay terms along with her name.
  select count(*) into v_count
    from information_schema.columns
   where table_name = 'cleaner_profiles'
     and column_name in ('hourly_rate_cents','default_payout_rate','profile_id',
                         'insurance_expires_on','acceptance_rate','guaranteed_hours_per_week',
                         'employer_burden_rate','reliability_score');
  if v_count <> 0 then v_fail := v_fail+1;
    raise warning 'the customer-facing profile view exposes % private column(s)', v_count; end if;

  -- ------------------------------------------------------------- the tip ---
  insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                    price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'assigned', 'standard', 'biweekly',
            now() - interval '2 hours', 17000, 138)
    returning id into v_job;
  insert into job_assignments (job_id, cleaner_id, payout_cents)
    values (v_job, v_cleaner, 5610);

  -- $20.00 tip: 2.9% is 58c, floored. She gets 1942.
  v_payout := record_tip_payout(v_job, 2000);
  if v_payout is null then v_fail := v_fail+1;
    raise warning 'a tip could not be passed through'; end if;

  select tip_cents, tip_fee_cents, tip_net_cents into v_tip, v_fee, v_net
    from payouts where id = v_payout;
  if v_fee <> 58 then v_fail := v_fail+1;
    raise warning 'the fee on a $20 tip came out at %, want 58', v_fee; end if;
  if v_net <> 1942 then v_fail := v_fail+1;
    raise warning 'the cleaner receives % of a $20 tip, want 1942', v_net; end if;

  -- THE ROUNDING GOES TO HER. 2.9% of 1050 is 30.45; the fee is 30, not 31.
  perform record_tip_payout(v_job, 1050);
  select tip_fee_cents, tip_net_cents into v_fee, v_net from payouts where id = v_payout;
  if v_fee <> 30 then v_fail := v_fail+1;
    raise warning 'the fraction of a cent went to the business (fee %)', v_fee; end if;

  -- EDITING A TIP REPLACES IT. A second payout row would pay her twice.
  select count(*) into v_count from payouts where job_id = v_job;
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'editing a tip produced % payout rows', v_count; end if;

  -- A tip too small to attract a whole cent of fee is passed on whole.
  perform record_tip_payout(v_job, 10);
  select tip_fee_cents, tip_net_cents into v_fee, v_net from payouts where id = v_payout;
  if v_fee <> 0 or v_net <> 10 then v_fail := v_fail+1;
    raise warning 'a 10c tip was split % / %', v_fee, v_net; end if;

  -- The constraint that makes this auditable: every cent is hers or the
  -- processor's, and a row that does not add up is one somebody reconciles by
  -- hand.
  begin
    update payouts set tip_net_cents = tip_net_cents + 5 where id = v_payout;
    v_fail := v_fail+1;
    raise warning 'a tip was allowed not to reconcile';
  exception when check_violation then null;
  end;

  -- No assignment, nobody to tip — and the money is not quietly kept.
  insert into jobs (customer_id, property_id, status, service, freq, scheduled_start,
                    price_cents, estimated_clean_minutes)
    values (v_cust, v_prop, 'scheduled', 'standard', 'biweekly',
            now() + interval '3 days', 17000, 138)
    returning id into v_job;
  if record_tip_payout(v_job, 2000) is not null then v_fail := v_fail+1;
    raise warning 'a tip was recorded against a job nobody has been assigned to'; end if;

  -- -------------------------------------------------------- the tracker ----
  select stage, rooms_done into v_stage, v_rooms from visit_progress where job_id = v_job;
  if v_stage <> 'scheduled' then v_fail := v_fail+1;
    raise warning 'an unassigned visit reads as %', v_stage; end if;

  insert into job_assignments (job_id, cleaner_id, payout_cents) values (v_job, v_cleaner, 5610);
  select stage into v_stage from visit_progress where job_id = v_job;
  if v_stage <> 'accepted' then v_fail := v_fail+1;
    raise warning 'an assigned visit reads as %', v_stage; end if;

  update jobs set status = 'in_progress', started_at = now() where id = v_job;
  select stage into v_stage from visit_progress where job_id = v_job;
  if v_stage <> 'cleaning' then v_fail := v_fail+1;
    raise warning 'a started visit reads as %', v_stage; end if;

  -- Rooms are counted from photographic evidence, which is the same number the
  -- invoice gate in 0020 reads. The customer watches the real figure.
  insert into job_photos (job_id, cleaner_id, storage_path, kind, room_key)
    values (v_job, v_cleaner, 'a.jpg', 'after', 'kitchen'),
           (v_job, v_cleaner, 'b.jpg', 'after', 'primary_bath'),
           (v_job, v_cleaner, 'c.jpg', 'before', 'kitchen');
  select rooms_done into v_rooms from visit_progress where job_id = v_job;
  if v_rooms <> 2 then v_fail := v_fail+1;
    raise warning 'rooms done counted % distinct rooms, want 2', v_rooms; end if;

  update jobs set status = 'complete', completed_at = now() where id = v_job;
  select stage into v_stage from visit_progress where job_id = v_job;
  if v_stage <> 'done' then v_fail := v_fail+1;
    raise warning 'a finished visit reads as %', v_stage; end if;

  -- NOT A COORDINATE ANYWHERE. setup.md item 9, and the reason 0020 refused to
  -- store one at completion.
  select count(*) into v_count
    from information_schema.columns
   where table_name = 'visit_progress'
     and (column_name like '%lat%' or column_name like '%lng%'
          or column_name like '%location%' or column_name like '%coord%');
  if v_count <> 0 then v_fail := v_fail+1;
    raise warning 'the customer-facing tracker exposes % location column(s)', v_count; end if;

  -- -------------------------------------------------------- rate and tip ---
  v_rating := record_rating_detailed(v_job, 5, 'Spotless, as always.',
                                     array['on_time','thorough'], 'Gate code changed.');
  if v_rating is null then v_fail := v_fail+1;
    raise warning 'a detailed rating could not be recorded'; end if;

  select highlights, private_note into v_highlights, v_note from ratings where id = v_rating;
  if array_length(v_highlights, 1) <> 2 then v_fail := v_fail+1;
    raise warning 'the highlights were not kept'; end if;
  if v_note <> 'Gate code changed.' then v_fail := v_fail+1;
    raise warning 'the private note was not kept'; end if;

  -- THE PRIVATE NOTE IS PRIVATE. It exists so somebody can say the thing they
  -- would not say publicly, and a profile must never carry it.
  select count(*) into v_count
    from information_schema.columns
   where table_name = 'cleaner_reviews' and column_name = 'private_note';
  if v_count <> 0 then v_fail := v_fail+1;
    raise warning 'the private note reached the public reviews view'; end if;

  -- A review carries a first name and an initial, never a full name.
  select count(*) into v_count from cleaner_reviews
   where cleaner_id = v_cleaner and reviewer_name = 'Alex M.';
  if v_count <> 1 then v_fail := v_fail+1;
    raise warning 'a review did not reduce the reviewer to a first name and initial'; end if;

  -- The rating still reaches the gate, through the 0024 path.
  perform 1 from cleaners where id = v_cleaner and rating is not null;

  -- --------------------------------------------------- the tip on the bill --
  -- The tip is asked for on the rate screen, hours before the card is charged.
  -- It has to be on the invoice by then or the sweep collects the balance
  -- without it and the cleaner's tip is stranded.
  declare v_inv uuid; v_total integer; v_balance integer;
  begin
    insert into invoices (customer_id, job_id, status, subtotal_cents, total_cents)
      values (v_cust, v_job, 'sent', 17000, 17000) returning id into v_inv;

    perform set_invoice_tip(v_inv, 2000);
    select total_cents, balance_cents into v_total, v_balance from invoices where id = v_inv;
    if v_total <> 19000 then v_fail := v_fail+1;
      raise warning 'a tipped invoice totals %, want 19000', v_total; end if;
    if v_balance <> 19000 then v_fail := v_fail+1;
      raise warning 'the tip did not reach the balance the sweep collects (%)', v_balance; end if;

    -- Changing your mind owes the new figure, not the sum of both.
    perform set_invoice_tip(v_inv, 2500);
    select total_cents into v_total from invoices where id = v_inv;
    if v_total <> 19500 then v_fail := v_fail+1;
      raise warning 'editing a tip totalled %, want 19500', v_total; end if;

    -- The fat-finger: $1,700 typed into a $170 clean.
    begin
      perform set_invoice_tip(v_inv, 170000);
      v_fail := v_fail+1;
      raise warning 'a tip larger than the work it thanks was accepted';
    exception when check_violation then null;
    end;
  end;

  if v_fail > 0 then raise exception '% client app assertions failed', v_fail; end if;
  raise notice 'client app passed';
end $$;
SQL
echo "  client app verified"

echo "  checking customer, cleaner and server access"
as_super $PSQL -d "$DB" -f scripts/verify-access.sql
echo "  access controls verified"
echo "  checking cleaner availability saves"
as_super $PSQL -d "$DB" -f scripts/verify-cleaner-availability.sql
echo "  cleaner availability verified"
echo "  checking customer home instruction saves"
as_super $PSQL -d "$DB" -f scripts/verify-home-instructions.sql
echo "  customer home instructions verified"

echo "  checking client cleaner requests and backup approval"
as_super $PSQL -d "$DB" -f scripts/verify-client-cleaner-choice.sql
echo "  client cleaner choice verified"
echo "  checking client cancellations and fee consent"
as_super $PSQL -d "$DB" -f scripts/verify-visit-cancellations.sql
echo "  visit cancellations verified"
echo "  checking client rescheduling and assignment releases"
as_super $PSQL -d "$DB" -f scripts/verify-visit-rescheduling.sql
echo "  visit rescheduling verified"
echo "  checking concurrent rescheduling, starts and stale dispatch"
as_super bash scripts/verify-reschedule-races.sh "$DB"

# Appointment-day fees and current-plan generation guards, isolated fixtures.
as_super $PSQL -d "$DB" -f scripts/verify-reschedule-fees.sql
as_super $PSQL -d "$DB" -f scripts/verify-recurring-generation.sql

as_super $PSQL -d "$DB" -f scripts/verify-recurring-editor.sql
as_super bash scripts/verify-recurring-races.sh "$DB"

# Capacity across different visits: including crews and retained time edits.
as_super $PSQL -d "$DB" -f scripts/verify-cleaner-capacity.sql
as_super bash scripts/verify-cleaner-capacity-races.sh "$DB"

# Replace one declined crew lead while preserving the other agreements.
as_super $PSQL -d "$DB" -f scripts/verify-crew-lead-replacement.sql
as_super bash scripts/verify-crew-lead-races.sh "$DB"

# Exact client quote approval and office booking.
as_super $PSQL -d "$DB" -f scripts/verify-client-quotes.sql

as_super bash scripts/verify-client-quote-races.sh "$DB"

# Owned-home Client requests: exact terms, ownership, saved retry and recurrence.
as_super $PSQL -d "$DB" -f scripts/verify-owned-client-booking.sql
as_super $PSQL -d "$DB" -f scripts/verify-booking-windows.sql
as_super $PSQL -d "$DB" -f scripts/verify-smart-dispatch.sql
as_super bash scripts/verify-owned-booking-races.sh "$DB"

# Appointment readiness is rechecked under the saved job lock.
as_super $PSQL -d "$DB" -f scripts/verify-dispatch-appointments.sql

# Cancellation/collection ordering and explicit fee checkout.
as_super bash scripts/verify-cancellation-collection-races.sh "$DB"

# Dallas weeks, completed/canceled loads and invoker role isolation.
as_super $PSQL -d "$DB" -f scripts/verify-dallas-weekly-matching.sql

# First Client/home setup, access denial, retry and existing-record preservation.
as_super $PSQL -d "$DB" -f scripts/verify-client-home-setup.sql
as_super bash scripts/verify-client-home-setup-races.sh "$DB"
# Management connecting an imported customer's confirmed sign-in.
as_super $PSQL -d "$DB" -f scripts/verify-customer-sign-in-connection.sql
as_super $PSQL -d "$DB" -f scripts/verify-client-booking-matching.sql
as_super $PSQL -d "$DB" -f scripts/verify-matching-worker.sql
as_super bash scripts/verify-matching-worker-races.sh "$DB"
as_super $PSQL -d "$DB" -f scripts/verify-office-matching-health.sql

# Client visit changes must not bypass Management invoice issuance.
as_super $PSQL -d "$DB" -f scripts/verify-change-fee-issuance.sql
as_super bash scripts/verify-change-fee-issue-races.sh "$DB"
