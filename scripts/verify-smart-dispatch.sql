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
insert into cleaners(id,full_name,type,status,rating,background_check_cleared,service_zips,hourly_rate_cents,guaranteed_hours_per_week)
select ('c9500000-0000-0000-0000-00000000000'||n)::uuid,'Employee '||n,'w2_core','active',4.8,true,array['75201'],2000,case when n=1 then 20 else 0 end from generate_series(1,2)n;
insert into cleaner_availability(cleaner_id,day_of_week,starts_at,ends_at)
select id,n,'08:00','17:00' from cleaners cross join generate_series(0,6)n where id::text like 'c9500000%';
set local role authenticated;
do $$
declare t timestamptz:=(((now() at time zone 'America/Chicago')::date+5)+time '09:00') at time zone 'America/Chicago';
 office uuid:='c9100000-0000-0000-0000-000000000004';
 client uuid:='c9100000-0000-0000-0000-000000000001';
 a uuid:=gen_random_uuid(); j uuid; r jsonb; first_id uuid:='c9500000-0000-0000-0000-000000000001'; second_id uuid:='c9500000-0000-0000-0000-000000000002';
begin
 perform set_config('request.jwt.claim.sub',office::text,true);
 perform set_smart_zone('75201',true);
 if jsonb_array_length(office_openings((t at time zone 'America/Chicago')::date)#>'{0,starts}')=0 then raise exception 'Missing office slots';end if;
 perform set_config('request.jwt.claim.sub',client::text,true);
 begin perform office_plan(t,t+interval '1 day');raise exception 'Office data leaked';exception when insufficient_privilege then null;end;
 if not exists(select from jsonb_array_elements(smart_calendar()->'windows') x where (x->>'start')::timestamptz=t and x->>'home'='c9300000-0000-0000-0000-000000000001') then raise exception 'No availability';end if;
 perform review_my_booking(a,'c9300000-0000-0000-0000-000000000001','standard','one_time',t,false,'[]','');
 r:=confirm_my_booking(a);j:=(r->>'jobId')::uuid;
 if r is distinct from confirm_my_booking(a) then raise exception 'Replay mismatch';end if;
 perform set_config('request.jwt.claim.sub',office::text,true);
 r:=office_plan(t,t+interval '1 day')->(j::text);
 if (r#>>'{crew,0,id}')::uuid is distinct from first_id or (r#>>'{choices,0,id}')::uuid is distinct from second_id then raise exception 'Wrong assignment %',r;end if;
 perform office_dispatch(j,second_id,first_id,(r->>'revision')::bigint);
 begin perform office_dispatch(j,second_id,first_id,(r->>'revision')::bigint);raise exception 'Stale move';exception when sqlstate 'PBS01' then null;end;
end $$;
reset role;
do $$
declare j jobs%rowtype; finish timestamptz; other uuid:='c9300000-0000-0000-0000-000000000002'; worker uuid:='c9500000-0000-0000-0000-000000000002';
begin
 select * into strict j from jobs where property_id='c9300000-0000-0000-0000-000000000001';
 finish:=upper(spotless_private.visit_capacity_window(j.scheduled_start,j.scheduled_end,j.estimated_clean_minutes));
 if exists(select from spotless_private.smart_fit(other,finish,null) where employee=worker) then raise exception 'Turnaround ignored';end if;
 if not exists(select from spotless_private.smart_fit(other,finish+interval '15 minutes',null) where employee=worker and travel=15) then raise exception 'Missing valid gap';end if;
 if exists(select from spotless_private.smart_fit(other,j.scheduled_start-interval '30 minutes',null) where employee=worker and available>15) then raise exception 'Next visit ignored';end if;
 if exists(select from spotless_private.smart_fit(other,j.scheduled_start+interval '9 hours',null) where employee=worker) then raise exception 'Shift end ignored';end if;
 if has_function_privilege('authenticated','spotless_private.smart_assign(uuid,uuid,uuid,bigint)','execute') then raise exception 'Exposed private assignment';end if;
end $$;
rollback;
