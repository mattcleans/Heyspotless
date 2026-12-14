-- Disposable database: fictional accounts and all mutations rolled back.
begin;
grant usage on schema public,auth,spotless_private to authenticated;
grant execute on function auth.uid() to authenticated;
insert into auth.users(id,email) select ('c9100000-0000-0000-0000-'||lpad(n::text,12,'0'))::uuid,'booking-'||n||'@example.test' from generate_series(1,4)n;
update profiles set role=case when right(id::text,12)::integer=3 then 'cleaner'::user_role when right(id::text,12)::integer=4 then 'admin'::user_role else 'customer'::user_role end where id::text like 'c9100000-%';
insert into customers(id,profile_id,first_name,last_name) values
 ('c9200000-0000-0000-0000-000000000001','c9100000-0000-0000-0000-000000000001','Booking','Client'),
 ('c9200000-0000-0000-0000-000000000002','c9100000-0000-0000-0000-000000000002','Other','Client');
insert into properties(id,customer_id,street,city,zip,bedrooms,bathrooms,gate_code,access_notes) values
 ('c9300000-0000-0000-0000-000000000001','c9200000-0000-0000-0000-000000000001','Owned Booking Test Home','Dallas','75201',2,2,'PRIVATE-GATE','PRIVATE-ACCESS');
insert into properties(id,customer_id,street,city,zip,bedrooms,bathrooms) values
('c9300000-0000-0000-0000-000000000002','c9200000-0000-0000-0000-000000000002','Second Home','Dallas','75201',2,2);
set local role authenticated;
do $$
declare
 t timestamptz:=date_trunc('day',now()+interval '20 days')+interval '15 hours';
 office uuid:='c9100000-0000-0000-0000-000000000004';
 first_client uuid:='c9100000-0000-0000-0000-000000000001';
 second_client uuid:='c9100000-0000-0000-0000-000000000002';
 a uuid:=gen_random_uuid(); b uuid:=gen_random_uuid(); receipt jsonb;
begin
 perform set_config('request.jwt.claim.sub',office::text,true);
 perform publish_booking_window('75201',t,30,1);
 perform set_config('request.jwt.claim.sub',first_client::text,true);
 begin
  perform publish_booking_window('75201',t,240,1);
  raise exception 'Customer changed staffing';
 exception when insufficient_privilege then null;end;
 perform review_my_booking(a,'c9300000-0000-0000-0000-000000000001','standard','one_time',t,false,'[]','');
 begin perform confirm_my_booking(a);raise exception 'Overlong visit accepted';
 exception when sqlstate 'PBS01' then null;end;
 perform set_config('request.jwt.claim.sub',office::text,true);
 perform publish_booking_window('75201',t,240,1);
 perform set_config('request.jwt.claim.sub',second_client::text,true);
 perform review_my_booking(b,'c9300000-0000-0000-0000-000000000002','standard','weekly',t,true,'[]','');
 perform set_config('request.jwt.claim.sub',first_client::text,true);
 receipt:=confirm_my_booking(a);
 if receipt->>'reservedWindow' is distinct from 'true' then raise exception 'Reservation missing';end if;
 if confirm_my_booking(a)<>receipt then raise exception 'Receipt replay failed';end if;
 perform set_config('request.jwt.claim.sub',second_client::text,true);
 if booking_calendar()->'visits'<>'[]'::jsonb or booking_calendar()->'windows'<>'[]'::jsonb then raise exception 'Private or sold out entry shown';end if;
 begin perform confirm_my_booking(b);raise exception 'Last opening reused';
 exception when sqlstate 'PBS01' then null;end;
 perform set_config('request.jwt.claim.sub',office::text,true);
 if booking_calendar()#>>'{windows,0,taken}' is distinct from '1' or booking_calendar()#>>'{visits,0,id}' is distinct from receipt->>'jobId' then raise exception 'Missing office receipt';end if;
end $$;
reset role;
do $$ begin
 if exists(select from recurring_plans where customer_id='c9200000-0000-0000-0000-000000000002') then raise exception 'Failed reservation left plan'; end if;
end $$;
rollback;
