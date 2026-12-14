-- Each seat represents staffing reserved by the office for a first visit.
-- Never silently re-sell a cancellation or a rescheduled visit.
create table spotless_private.booking_windows (
 zip text not null check(zip ~ '^[0-9]{5}$'),
 starts timestamptz not null,
 minutes integer not null check(minutes between 30 and 720),
 capacity integer not null check(capacity between 0 and 50),
 taken integer not null default 0 check(taken between 0 and capacity),
 updated_by uuid not null,
 primary key(zip,starts)
);
alter table spotless_private.booking_windows enable row level security;
alter table spotless_private.client_booking_reviews add column reserved_window boolean not null default false;
revoke all on spotless_private.booking_windows from public,anon,authenticated,service_role;

create function public.publish_booking_window(p_zip text,p_start timestamptz,p_minutes integer,p_open integer)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if auth.uid() is null or current_role_of() is distinct from 'admin' then raise insufficient_privilege; end if;
 if p_start<=clock_timestamp() or p_start>clock_timestamp()+interval '365 days'
 or date_trunc('minute',p_start)<>p_start or p_open not between 0 and 50 then
   raise exception 'Invalid window' using errcode='22023';
 end if;
 perform pg_advisory_xact_lock(hashtextextended(p_zip,814));
 insert into spotless_private.booking_windows as w(zip,starts,minutes,capacity,updated_by)
 values(p_zip,p_start,p_minutes,p_open,auth.uid())
 on conflict(zip,starts) do update set capacity=greatest(w.taken,p_open),minutes=excluded.minutes,updated_by=auth.uid()
 where w.taken=0 or w.minutes=excluded.minutes;
 if not found then raise exception 'Booked duration cannot change' using errcode='PT409';end if;
end $$;

create function public.booking_calendar() returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$
declare office boolean:=current_role_of()='admin';
begin
 if auth.uid() is null or coalesce(current_role_of()::text,'') not in ('customer','admin') then raise insufficient_privilege; end if;
 return jsonb_build_object(
 'zones',coalesce((select jsonb_agg(distinct zip) from spotless_private.booking_windows),'[]'),
 'windows',coalesce((select jsonb_agg(jsonb_build_object('zip',zip,'start',starts,'minutes',minutes) ||
 case when office then jsonb_build_object('open',capacity-taken,'taken',taken) else '{}'::jsonb end order by starts,zip)
 from spotless_private.booking_windows where starts>now() and (office or taken<capacity)),'[]'),
 'visits',case when office then coalesce((select jsonb_agg(v order by v.created desc) from
 (select r.confirmed_at created,r.reserved_window reserved,j.id,j.status,j.scheduled_start as start,j.price_cents as cents,
 c.first_name||' '||c.last_name as client,p.zip,j.service,j.freq
 from spotless_private.client_booking_reviews r join jobs j on j.id=r.job_id
 join customers c on c.id=j.customer_id join properties p on p.id=j.property_id
 where r.confirmed_at is not null and (j.scheduled_start>=now() or r.confirmed_at>now()-interval '30 days')
 ) v),'[]') else '[]'::jsonb end);
end $$;

create function spotless_private.reserve_booking_window() returns trigger
language plpgsql security definer set search_path=public,pg_temp as $$
declare z text;
begin
 select left(zip,5) into strict z from properties where id=new.property_id;
 perform pg_advisory_xact_lock(hashtextextended(z,814));
 -- Unpublished ZIPs retain the existing manual request workflow.
 if exists(select from spotless_private.booking_windows where zip=z) then
   new.reserved_window:=true;
   update spotless_private.booking_windows set taken=taken+1
   where zip=z and starts=new.requested_start and starts>clock_timestamp()
   and minutes>=new.estimated_minutes and taken<capacity;
   if not found then raise exception 'Choose another appointment' using errcode='PBS01';end if;
 end if;
 return new;
end $$;
create trigger claim_first_visit before update of confirmed_at on spotless_private.client_booking_reviews
for each row when (old.confirmed_at is null and new.confirmed_at is not null)
execute function spotless_private.reserve_booking_window();
revoke all on function spotless_private.reserve_booking_window(),public.booking_calendar(),public.publish_booking_window(text,timestamptz,integer,integer) from public,anon,authenticated,service_role;
grant execute on function public.booking_calendar(),public.publish_booking_window(text,timestamptz,integer,integer) to authenticated;

-- Keep the original reservation distinct from current matching status.
create or replace function spotless_private.client_booking_view(p_id uuid) returns jsonb
language sql volatile set search_path=public,pg_temp as $$
 select jsonb_build_object('id',r.id,'reservedWindow',r.reserved_window,'propertyId',r.property_id,'home',r.home_snapshot,
 'service',r.service,'frequency',r.freq,'requestedStart',r.requested_start,'repeats',r.repeats,
 'lines',r.lines,'totalCents',r.total_cents,'estimatedMinutes',r.estimated_minutes,
 'note',r.note,'expiresAt',r.expires_at,'jobId',case when j.id is not null then r.job_id end,
 'planId',case when j.id is not null then r.plan_id end,
 'state',case when r.confirmed_at is not null then
   case when j.id is null then 'unavailable' when j.status='canceled' then 'canceled' else 'requested' end
  when r.home_snapshot is distinct from spotless_private.quote_home(r.property_id) then 'stale'
  when r.expires_at<=clock_timestamp() or r.requested_start<=clock_timestamp() then 'expired' else 'review' end)
 from spotless_private.client_booking_reviews r left join public.jobs j on j.id=r.job_id
 and j.customer_id=r.customer_id and j.property_id=r.property_id where r.id=p_id
$$;
