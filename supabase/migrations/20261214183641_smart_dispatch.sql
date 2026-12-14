-- Smart zones use declared employee shifts instead of published inventory.
create table spotless_private.smart_zones(zip text primary key check(zip ~ '^[0-9]{5}$'));
create table spotless_private.smart_moves(
 job_id uuid not null, actor uuid not null, previous uuid, employee uuid not null,
 changed_at timestamptz not null default clock_timestamp());
alter table spotless_private.smart_zones enable row level security;
alter table spotless_private.smart_moves enable row level security;
revoke all on spotless_private.smart_zones,spotless_private.smart_moves from public,anon,authenticated,service_role;

create function public.set_smart_zone(p_zip text,p_enabled boolean) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if is_admin() is not true or auth.uid() is null or p_enabled is null then raise insufficient_privilege;end if;
 perform pg_advisory_xact_lock(hashtextextended(p_zip,814));
 if p_enabled then
  insert into spotless_private.smart_zones values(p_zip) on conflict do nothing;
 else
  delete from spotless_private.smart_zones where zip=p_zip;
 end if;
end $$;

-- Conservative turnover estimates in minutes. The same allowance applies on both sides.
create function spotless_private.turnaround(a text,b text) returns integer
language sql immutable set search_path=pg_catalog as $$
 select case when a=b then 15 else coalesce((
 select greatest(30,ceil(10+3959*acos(least(1,greatest(-1,
 sin(radians(x.lat))*sin(radians(y.lat))+cos(radians(x.lat))*cos(radians(y.lat))*cos(radians(x.lon-y.lon))
 )))*1.25*60/28)::int)
 from (values ('75024',33.0751,-96.8236),('75034',33.1507,-96.8236),('75002',33.1032,-96.6706),('75080',32.9754,-96.7297),('75069',33.1976,-96.6153),('75201',32.7876,-96.7994),('76102',32.7555,-97.3308)) x(zip,lat,lon) join (values ('75024',33.0751,-96.8236),('75034',33.1507,-96.8236),('75002',33.1032,-96.6706),('75080',32.9754,-96.7297),('75069',33.1976,-96.6153),('75201',32.7876,-96.7994),('76102',32.7555,-97.3308)) y(zip,lat,lon) on y.zip=b where x.zip=a
 ),45) end
$$;

create function spotless_private.smart_fit(p_home uuid,p_at timestamptz,p_skip uuid,p_zone text default null)
returns table(employee uuid,available integer,travel integer,weekly int,guarantee int,rate int)
language sql stable set search_path=public,pg_temp as $$
 with local as (select p_at at time zone 'America/Chicago' t),
 shifts as (
 select c.id,c.hourly_rate_cents,c.guaranteed_hours_per_week,p.zip,t,
 max((t::date+a.ends_at) at time zone 'America/Chicago') finish
 from local,(select zip from properties where id=p_home union all select p_zone where p_home is null) p,cleaners c join cleaner_availability a on a.cleaner_id=c.id
 where c.type='w2_core' and c.status='active' and c.background_check_cleared
 and c.rating>=3.9 and c.hourly_rate_cents>0
 and (c.insurance_expires_on is null or c.insurance_expires_on>t::date)
 and (cardinality(c.service_zips)=0 or p.zip=any(c.service_zips))
 and a.day_of_week=extract(dow from t) and t::time>=a.starts_at and t::time<a.ends_at
 and not exists(select from property_cleaner_blocks b where b.property_id=p_home and b.cleaner_id=c.id and lifted_at is null)
 and not exists(select from visit_cleaner_exclusions e where e.job_id=p_skip and e.cleaner_id=c.id)
 group by c.id,p.zip,t)
 select s.id, floor(extract(epoch from (least(s.finish,b.next_stop)-p_at))/60)::int,
 coalesce(b.drive,0),coalesce(b.work,0)::int,coalesce(s.guaranteed_hours_per_week*60,0)::int,s.hourly_rate_cents
 from shifts s cross join lateral (
 select bool_or(j.status<>'complete' and (j.scheduled_start is null or
  (j.scheduled_start<=p_at and (j.status='in_progress' or
   upper(spotless_private.visit_capacity_window(j.scheduled_start,j.scheduled_end,j.estimated_clean_minutes))+gap>p_at)))) busy,
 min(j.scheduled_start-gap) filter(where j.scheduled_start>p_at and j.status<>'complete') next_stop,
 (array_agg(extract(epoch from gap)::int/60 order by j.scheduled_start desc) filter(where j.scheduled_start<=p_at and (j.scheduled_start at time zone 'America/Chicago')::date=s.t::date))[1] drive,
 sum(j.estimated_clean_minutes) filter(where date_trunc('week',j.scheduled_start at time zone 'America/Chicago')=date_trunc('week',s.t)) work
 from job_assignments a join jobs j on j.id=a.job_id join properties h on h.id=j.property_id
 cross join lateral (select make_interval(mins=>spotless_private.turnaround(h.zip,s.zip)) gap) g
 where a.cleaner_id=s.id and j.id is distinct from p_skip and j.status<>'canceled'
 ) b where not coalesce(b.busy,false)
$$;

create function public.smart_calendar() returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$
declare base jsonb:=booking_calendar(); zones jsonb; slots jsonb;
begin
 select coalesce(jsonb_agg(zip),'[]') into zones from spotless_private.smart_zones;
 if is_admin() then return base||jsonb_build_object('smart',zones);end if;
 if current_role_of() is distinct from 'customer' then raise insufficient_privilege;end if;
 select coalesce(jsonb_agg(jsonb_build_object('home',id,'zip',zip,'start',at_time,'minutes',duration) order by at_time),'[]')
 into slots from (
 select p.id,z.zip,d.at_time,f.duration
 from properties p join spotless_private.smart_zones z on z.zip=left(p.zip,5)
 cross join generate_series(date_trunc('hour',now())+interval '2 hours',now()+interval '21 days',interval '30 minutes') d(at_time)
 cross join lateral (select least(max(available),(select floor(extract(epoch from min(h.scheduled_start)-d.at_time)/60)::int
 from jobs h where h.property_id=p.id and h.scheduled_start>d.at_time and h.status not in ('complete','canceled'))) duration from spotless_private.smart_fit(p.id,d.at_time,null)) f
 where p.customer_id=current_customer_id() and f.duration>=30 and (d.at_time at time zone 'America/Chicago') at time zone 'America/Chicago'=d.at_time
 and not exists(select from jobs j where j.property_id=p.id and j.status not in ('complete','canceled')
 and spotless_private.visit_capacity_window(j.scheduled_start,j.scheduled_end,j.estimated_clean_minutes) @> d.at_time)
 ) openings;
 return base||jsonb_build_object('zones',(base->'zones')||zones,'smart',zones,'windows',
 coalesce((select jsonb_agg(w) from jsonb_array_elements(base->'windows') w where not (zones ? (w->>'zip'))),'[]')||slots);
end $$;

create function spotless_private.smart_assign(p_job uuid,p_employee uuid,p_old uuid,p_revision bigint)
returns void language plpgsql set search_path=public,pg_temp as $$
declare j jobs%rowtype; a job_assignments%rowtype; mins integer;
begin
 select * into strict j from jobs where id=p_job for update;
 if j.schedule_revision is distinct from p_revision or j.scheduled_start is null or j.scheduled_start<=clock_timestamp()
 or j.started_at is not null or j.preferred_cleaner_id is not null or j.status not in ('scheduled','assigned')
 or exists(select from offers where job_id=j.id and status='sent')
 then raise exception 'Review required' using errcode='PBS01';end if;
 perform spotless_private.lock_cleaner_capacity(array[p_employee,p_old]);
 perform pg_advisory_xact_lock(hashtextextended('availability:'||p_employee::text,0));
 perform 1 from cleaners where id=p_employee for share;
 mins:=ceil(extract(epoch from (upper(spotless_private.visit_capacity_window(j.scheduled_start,j.scheduled_end,j.estimated_clean_minutes))-j.scheduled_start))/60)::int;
 if not cleaner_is_eligible(p_employee,j.id) or not exists(select from spotless_private.smart_fit(j.property_id,j.scheduled_start,j.id)
 where employee=p_employee and available>=mins) then raise exception 'Capacity changed' using errcode='PBS01';end if;
 if p_old is null then
  if j.status<>'scheduled' or not assign_job_for_schedule(j.id,p_employee,round(j.price_cents*0.33)::int,p_revision) then raise exception 'Already assigned' using errcode='PBS01';end if;
 else
  select * into strict a from job_assignments where job_id=j.id for update;
  if j.status<>'assigned' or a.cleaner_id<>p_old or a.offer_id is not null or not a.is_lead or p_old=p_employee
   or not exists(select from cleaners where id=p_old and type='w2_core')
   or exists(select from time_entries where job_id=j.id) then raise exception 'Use visit review' using errcode='PBS01';end if;
  update job_assignments set cleaner_id=p_employee,assigned_at=clock_timestamp() where id=a.id;
 end if;
 insert into spotless_private.smart_moves(job_id,actor,previous,employee) values(j.id,auth.uid(),p_old,p_employee);
end $$;

create function public.office_dispatch(p_job uuid,p_employee uuid,p_old uuid,p_revision bigint)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if is_admin() is not true or auth.uid() is null then raise insufficient_privilege;end if;
 perform spotless_private.smart_assign(p_job,p_employee,p_old,p_revision);
end $$;
create or replace function spotless_private.reserve_booking_window() returns trigger
language plpgsql security definer set search_path=public,pg_temp as $$
declare z text; candidate uuid; rev bigint;
begin
 select left(zip,5) into strict z from properties where id=new.property_id;
 perform pg_advisory_xact_lock(hashtextextended(z,814));
 if exists(select from spotless_private.smart_zones where zip=z) then
   if new.requested_start<date_trunc('hour',clock_timestamp())+interval '2 hours'
    or new.requested_start>clock_timestamp()+interval '21 days' or extract(minute from new.requested_start) not in(0,30)
    then raise exception 'Invalid start' using errcode='PBS01';end if;
   select schedule_revision into rev from jobs where id=new.job_id;
   for candidate in select employee from spotless_private.smart_fit(new.property_id,new.requested_start,new.job_id)
    where available>=new.estimated_minutes
    order by greatest(0,new.estimated_minutes+travel-greatest(0,guarantee-weekly))*rate,travel,weekly,employee loop
    begin
     perform spotless_private.smart_assign(new.job_id,candidate,null,rev);
     new.reserved_window:=true;
     return new;
    exception when sqlstate 'PBS01' or sqlstate 'PCP01' then null;end;
   end loop;
   raise exception 'No employee available' using errcode='PBS01';
 end if;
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
create function public.office_plan(p_from timestamptz,p_until timestamptz) returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if is_admin() is not true or auth.uid() is null then raise insufficient_privilege;end if;
 if p_until-p_from>interval '44 days' then raise exception 'Range too large';end if;
 return coalesce((select jsonb_object_agg(j.id,jsonb_build_object(
 'revision',j.schedule_revision,'crew',coalesce(crew.members,'[]'),
 'choices',case when j.scheduled_start>now() and j.started_at is null and j.preferred_cleaner_id is null and
 ((j.status='scheduled' and crew.n=0) or (j.status='assigned' and crew.n=1 and crew.direct and not exists(select from time_entries where job_id=j.id)))
 and not exists(select from offers where job_id=j.id and status='sent') then
 coalesce((select jsonb_agg(jsonb_build_object('id',employee,'name',c.full_name,'travel',travel,'weekly',weekly,'guarantee',guarantee,'rate',rate)
 order by greatest(0,j.estimated_clean_minutes+travel-greatest(0,guarantee-weekly))*rate,travel,weekly,employee)
 from spotless_private.smart_fit(j.property_id,j.scheduled_start,j.id) f join cleaners c on c.id=employee
 where available*interval '1 minute'>=upper(spotless_private.visit_capacity_window(j.scheduled_start,j.scheduled_end,j.estimated_clean_minutes))-j.scheduled_start
 and cleaner_is_eligible(employee,j.id) and not exists(select from job_assignments a where a.job_id=j.id and a.cleaner_id=employee)),'[]')
 else '[]'::jsonb end))
 from jobs j cross join lateral (
 select count(*) n,bool_and(a.offer_id is null and a.is_lead and c.type='w2_core') direct,
 jsonb_agg(jsonb_build_object('id',c.id,'name',c.full_name,'rate',case when c.type='w2_core' then c.hourly_rate_cents end,'payout',a.payout_cents,'employee',c.type='w2_core') order by a.is_lead desc,c.id) members
 from job_assignments a join cleaners c on c.id=a.cleaner_id where a.job_id=j.id) crew
 where j.scheduled_start>=p_from and j.scheduled_start<p_until),'{}');
end $$;
revoke all on function spotless_private.turnaround(text,text),spotless_private.smart_fit(uuid,timestamptz,uuid,text),spotless_private.smart_assign(uuid,uuid,uuid,bigint),
public.office_plan(timestamptz,timestamptz),public.office_dispatch(uuid,uuid,uuid,bigint),public.smart_calendar(),public.set_smart_zone(text,boolean)
from public,anon,authenticated,service_role;
grant execute on function public.office_plan(timestamptz,timestamptz),public.office_dispatch(uuid,uuid,uuid,bigint),public.smart_calendar(),public.set_smart_zone(text,boolean) to authenticated;

create function public.office_openings(p_day date) returns jsonb
language plpgsql stable security definer set search_path=public,pg_temp as $$
begin
 if is_admin() is not true or auth.uid() is null then raise insufficient_privilege;end if;
 return coalesce((select jsonb_agg(jsonb_build_object('zip',zip,'starts',starts) order by zip)
 from (
 select z.zip,coalesce((select jsonb_agg(jsonb_build_object('start',s.t,'minutes',s.m) order by s.t)
 from (select d.t,max(f.available) m
 from generate_series(p_day::timestamp at time zone 'America/Chicago',
 (p_day+1)::timestamp at time zone 'America/Chicago'-interval '1 minute',interval '30 minutes') d(t)
 cross join lateral spotless_private.smart_fit(null,d.t,null,z.zip) f
 where d.t>=date_trunc('hour',now())+interval '2 hours' and d.t<=now()+interval '21 days'
 and (d.t at time zone 'America/Chicago') at time zone 'America/Chicago'=d.t
 and f.available>=30 group by d.t) s),'[]') starts
 from spotless_private.smart_zones z) zones),'[]');
end $$;
revoke all on function public.office_openings(date) from public,anon,authenticated,service_role;
grant execute on function public.office_openings(date) to authenticated;
