-- ============================================================================
-- Quoted prices must be strictly positive on new writes.
--
-- A $0 or missing quote is not a booking. Application paths now refuse those
-- totals before they write; this migration is the database backstop.
--
-- Existing rows are left untouched. Historical leads may have a null
-- quoted_price_cents (the column has been nullable since 0023), and imported
-- or legacy jobs may carry a zero. Each CHECK is therefore added NOT VALID:
-- Postgres still enforces it on INSERT and UPDATE, and does not scan or
-- rewrite existing rows. Do not VALIDATE these constraints until a separate,
-- reviewed cleanup of any remaining 0/null rows.
-- ============================================================================

create or replace function record_lead(
  p_first_name text,
  p_last_name  text,
  p_email      text,
  p_phone      text,
  p_raw_address text,
  p_zip        text,
  p_service    text,
  p_service_type text,
  p_freq       frequency,
  p_bedrooms   integer,
  p_bathrooms  integer,
  p_half_baths integer,
  p_quoted_price_cents integer,
  p_estimated_minutes  integer,
  p_message    text default null,
  p_sms_consent_text text default null,
  p_attribution jsonb default null,
  p_source     lead_source default 'website'
) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if p_quoted_price_cents is null or p_quoted_price_cents <= 0 then
    raise exception 'a quoted price greater than zero is required'
      using errcode = '22023';
  end if;

  insert into leads (
    source, status, first_name, last_name, email, phone, raw_address, zip,
    service, service_type, freq, bedrooms, bathrooms, half_baths,
    quoted_price_cents, estimated_minutes, message,
    sms_consent_at, sms_consent_text, attribution
  ) values (
    p_source, 'new', p_first_name, p_last_name, p_email, p_phone, p_raw_address, p_zip,
    p_service, p_service_type, p_freq,
    greatest(0, coalesce(p_bedrooms, 0)),
    greatest(0, coalesce(p_bathrooms, 0)),
    greatest(0, coalesce(p_half_baths, 0)),
    p_quoted_price_cents, p_estimated_minutes, p_message,
    case when p_sms_consent_text is not null and p_phone is not null then now() end,
    p_sms_consent_text,
    p_attribution
  )
  returning id into v_id;

  return v_id;
end $$;

revoke all on function record_lead(text, text, text, text, text, text, text, text, frequency,
                                   integer, integer, integer, integer, integer, text, text,
                                   jsonb, lead_source)
  from public, anon, authenticated;
grant execute on function record_lead(text, text, text, text, text, text, text, text, frequency,
                                      integer, integer, integer, integer, integer, text, text,
                                      jsonb, lead_source)
  to service_role;

alter table leads
  add constraint leads_quoted_price_cents_positive
  check (quoted_price_cents is not null and quoted_price_cents > 0)
  not valid;

alter table jobs
  add constraint jobs_price_cents_positive
  check (price_cents > 0)
  not valid;

alter table recurring_plans
  add constraint recurring_plans_agreed_price_cents_positive
  check (agreed_price_cents > 0)
  not valid;

alter table quotes
  add constraint quotes_total_cents_positive
  check (total_cents > 0)
  not valid;

comment on constraint leads_quoted_price_cents_positive on leads is
  'New leads must carry a quoted price above zero. NOT VALID so existing null/zero rows are left in place.';
comment on constraint jobs_price_cents_positive on jobs is
  'New jobs must carry a price above zero. NOT VALID so existing zero-price rows are left in place.';
comment on constraint recurring_plans_agreed_price_cents_positive on recurring_plans is
  'New recurring plans must carry an agreed price above zero. NOT VALID so existing rows are left in place.';
comment on constraint quotes_total_cents_positive on quotes is
  'New quotes must carry a total above zero. NOT VALID so existing zero-total rows are left in place.';
