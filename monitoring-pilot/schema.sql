-- SATCO isolated monitoring PILOT. Review before applying.
-- No existing SATCO or other business tables are read, altered or copied.
-- Dedicated fictitious data and explicitly enrolled test users only.
begin;
create schema satco_monitoring_pilot;
revoke all on schema satco_monitoring_pilot from public, anon, authenticated;
grant usage on schema satco_monitoring_pilot to authenticated;

create table satco_monitoring_pilot.members(
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check(role in ('administrator','driver','passenger')),
  active boolean not null default true
);
create table satco_monitoring_pilot.settings(
  singleton boolean primary key default true check(singleton),
  public_booking_open boolean not null default true
);
insert into satco_monitoring_pilot.settings values(true,true);
create table satco_monitoring_pilot.trips(
  id uuid primary key default gen_random_uuid(),
  label text not null,
  departure_at timestamptz not null,
  assigned_driver uuid references satco_monitoring_pilot.members(user_id),
  state text not null default 'scheduled' check(state in ('scheduled','in_progress','completed'))
);
create table satco_monitoring_pilot.seat_records(
  id uuid primary key default gen_random_uuid(),
  trip_id uuid not null references satco_monitoring_pilot.trips(id),
  seat_number smallint not null check(seat_number between 2 and 15),
  status text not null check(status in ('reserved','on_board','alighted','cancelled','no_show')),
  booking_code uuid,
  passenger_name text not null default '' check(length(passenger_name)<=120),
  contact_no text not null default '' check(length(contact_no)<=40),
  pickup text not null default '' check(length(pickup)<=160),
  destination text not null default '' check(length(destination)<=160),
  source text not null check(source in ('passenger','driver','administrator')),
  created_by uuid not null references satco_monitoring_pilot.members(user_id),
  created_at timestamptz not null default now(),
  boarded_at timestamptz,
  alighted_at timestamptz,
  check(status<>'reserved' or booking_code is not null)
);
create unique index pilot_one_active_seat on satco_monitoring_pilot.seat_records(trip_id,seat_number)
where status in ('reserved','on_board');
create index pilot_seat_trip on satco_monitoring_pilot.seat_records(trip_id);
create index pilot_booking_code on satco_monitoring_pilot.seat_records(booking_code);
create table satco_monitoring_pilot.events(
  id uuid primary key default gen_random_uuid(),
  trip_id uuid references satco_monitoring_pilot.trips(id),
  event_type text not null,
  actor uuid not null references satco_monitoring_pilot.members(user_id),
  actor_role text not null,
  details jsonb not null default '{}',
  photo_path text unique,
  created_at timestamptz not null default now()
);
create index pilot_events_trip on satco_monitoring_pilot.events(trip_id,created_at desc);
alter table satco_monitoring_pilot.members enable row level security;
alter table satco_monitoring_pilot.settings enable row level security;
alter table satco_monitoring_pilot.trips enable row level security;
alter table satco_monitoring_pilot.seat_records enable row level security;
alter table satco_monitoring_pilot.events enable row level security;
revoke all on all tables in schema satco_monitoring_pilot from public,anon,authenticated;

-- Definer is confined to non-exposed schema. Public wrapper is invoker.
-- Membership and driver assignment are checked against server-owned rows, not user metadata.
create function satco_monitoring_pilot.can_photo(p_name text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select auth.uid() is not null and exists (
    select 1 from satco_monitoring_pilot.members m
    join satco_monitoring_pilot.trips t on t.id::text = split_part(p_name,'/',1)
    where m.user_id=auth.uid() and m.active and
      (m.role='administrator' or (m.role='driver' and t.assigned_driver=m.user_id))
  );
$$;
revoke all on function satco_monitoring_pilot.can_photo(text) from public,anon,authenticated;
grant execute on function satco_monitoring_pilot.can_photo(text) to authenticated;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('satco-monitoring-pilot-proof','satco-monitoring-pilot-proof',false,10485760,array['image/jpeg','image/png','image/webp']);
create policy satco_pilot_photo_select on storage.objects for select to authenticated
using(bucket_id='satco-monitoring-pilot-proof' and satco_monitoring_pilot.can_photo(name));
create policy satco_pilot_photo_insert on storage.objects for insert to authenticated
with check(bucket_id='satco-monitoring-pilot-proof'
and satco_monitoring_pilot.can_photo(name)
and split_part(name,'/',2)=auth.uid()::text
and name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}/[0-9a-f-]{36}[.](jpg|png|webp)$');
-- Restrictive guards ensure even another permissive storage policy cannot expose the bucket.
-- Unrelated buckets retain their original access.
create policy satco_pilot_photo_read_guard on storage.objects as restrictive for select to authenticated
using(bucket_id<>'satco-monitoring-pilot-proof' or satco_monitoring_pilot.can_photo(name));
create policy satco_pilot_photo_insert_guard on storage.objects as restrictive for insert to authenticated
with check(bucket_id<>'satco-monitoring-pilot-proof' or
(satco_monitoring_pilot.can_photo(name) and split_part(name,'/',2)=auth.uid()::text
and name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}/[0-9a-f-]{36}[.](jpg|png|webp)$'));
create policy satco_pilot_photo_anon_guard on storage.objects as restrictive for all to anon
using(bucket_id<>'satco-monitoring-pilot-proof') with check(bucket_id<>'satco-monitoring-pilot-proof');
create policy satco_pilot_photo_update_guard on storage.objects as restrictive for update to authenticated
using(bucket_id<>'satco-monitoring-pilot-proof') with check(bucket_id<>'satco-monitoring-pilot-proof');
create policy satco_pilot_photo_delete_guard on storage.objects as restrictive for delete to authenticated
using(bucket_id<>'satco-monitoring-pilot-proof');

create function satco_monitoring_pilot.action(p_action text,p_trip uuid,p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
 u uuid:=auth.uid(); r text; t satco_monitoring_pilot.trips%rowtype;
 open_booking boolean; requested smallint[]; n smallint; affected int;
 code uuid; names jsonb; name_value text; i int:=0; photo text; location text;
 onboard int; boarded int; alighted int; no_shows int;
begin
 if u is null then raise exception 'Sign-in required' using errcode='42501'; end if;
 select role into r from satco_monitoring_pilot.members where user_id=u and active;
 if r is null then raise exception 'Pilot access denied' using errcode='42501'; end if;
 if p_payload is null or jsonb_typeof(p_payload)<>'object' or octet_length(p_payload::text)>16000 then
 raise exception 'Invalid request'; end if;
 if p_action='session' then return jsonb_build_object('role',r,'userId',u); end if;
 if p_action='trips' then
   select public_booking_open into open_booking from satco_monitoring_pilot.settings;
   return jsonb_build_object('role',r,'publicBookingOpen',open_booking,'trips',
   coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'label',a.label,'departureAt',a.departure_at,'state',a.state) ||
     case when r<>'passenger' then jsonb_build_object(
       'onBoard',(select count(*) from satco_monitoring_pilot.seat_records sr where sr.trip_id=a.id and sr.status='on_board'),
       'boarded',(select count(*) from satco_monitoring_pilot.seat_records sr where sr.trip_id=a.id and sr.boarded_at is not null),
       'photos',(select count(*) from satco_monitoring_pilot.events e where e.trip_id=a.id and e.event_type='checkpoint'))
     else '{}'::jsonb end order by a.departure_at)
   from satco_monitoring_pilot.trips a where r in ('administrator','passenger') or a.assigned_driver=u),'[]'::jsonb));
 end if;
 if p_action='mode' then
   if r<>'administrator' then raise exception 'Administrator only' using errcode='42501'; end if;
   if jsonb_typeof(p_payload->'open') is distinct from 'boolean' then raise exception 'Invalid mode'; end if;
   update satco_monitoring_pilot.settings set public_booking_open=(p_payload->>'open')::boolean where singleton is true;
   get diagnostics affected=row_count;
   if affected<>1 then raise exception 'Pilot booking setting is missing'; end if;
   insert into satco_monitoring_pilot.events(event_type,actor,actor_role,details) values('mode',u,r,p_payload);
   return jsonb_build_object('ok',true);
 end if;
 -- All trip mutations serialize on the same trip lock; competing bookings cannot occupy one seat.
 select * into t from satco_monitoring_pilot.trips where id=p_trip for update;
 if not found or (r='driver' and t.assigned_driver is distinct from u) then raise exception 'Trip unavailable' using errcode='42501'; end if;
 select count(*) filter(where boarded_at is not null),count(*) filter(where status='on_board'),count(*) filter(where alighted_at is not null)
 into boarded,onboard,alighted from satco_monitoring_pilot.seat_records where trip_id=p_trip;
 if p_action='snapshot' then
   return jsonb_build_object('tripState',t.state,'publicBookingOpen',(select public_booking_open from satco_monitoring_pilot.settings),
   'seats',coalesce((select jsonb_agg(case when r='passenger' then jsonb_build_object('seat',s.seat_number,'status',s.status)
     else jsonb_build_object('seat',s.seat_number,'status',s.status,'source',s.source,'name',s.passenger_name,'code',s.booking_code) end)
   from satco_monitoring_pilot.seat_records s where s.trip_id=p_trip and status in ('reserved','on_board')),'[]'::jsonb))
   || case when r<>'passenger' then jsonb_build_object('boarded',boarded,'onBoard',onboard,'alighted',alighted,
   'events',coalesce((select jsonb_agg(to_jsonb(e) order by e.created_at desc) from satco_monitoring_pilot.events e where e.trip_id=p_trip),'[]'::jsonb))
   else '{}'::jsonb end;
 end if;
 if t.state='completed' then raise exception 'Trip already completed'; end if;
 if p_action in ('book','board','alight','cancel_seat') then
   if jsonb_typeof(p_payload->'seats') is distinct from 'array' then raise exception 'Choose seat numbers'; end if;
   select array_agg(v::smallint) into requested from jsonb_array_elements_text(p_payload->'seats') v;
   if requested is null or cardinality(requested)>14 or exists(select 1 from unnest(requested) x where x is null or x not between 2 and 15)
   or cardinality(requested)<>(select count(distinct x) from unnest(requested) x) then raise exception 'Invalid seats'; end if;
 end if;
 if p_action='book' then
   if t.state<>'scheduled' or cardinality(requested)>5 then raise exception 'Booking unavailable or more than five seats'; end if;
   select public_booking_open into open_booking from satco_monitoring_pilot.settings for share;
   if r='passenger' and not open_booking then raise exception 'Public booking paused'; end if;
   names:=coalesce(p_payload->'names','[]'::jsonb);
   if jsonb_typeof(names)<>'array' then raise exception 'Invalid names'; end if;
   if r='passenger' and jsonb_array_length(names)<>cardinality(requested) then raise exception 'Name required for each seat'; end if;
   code:=gen_random_uuid();
   foreach n in array requested loop
     name_value:=btrim(coalesce(names->>i,'')); i:=i+1;
     if r='passenger' and name_value='' then raise exception 'Passenger name is required'; end if;
     insert into satco_monitoring_pilot.seat_records(trip_id,seat_number,status,booking_code,passenger_name,contact_no,pickup,destination,source,created_by)
     values(p_trip,n,'reserved',code,name_value,coalesce(p_payload->>'contact',''),coalesce(p_payload->>'pickup',''),coalesce(p_payload->>'destination',''),r,u);
   end loop;
 elsif p_action='cancel_code' then
   if p_payload->>'code' is null then raise exception 'Booking number required'; end if;
   code:=(p_payload->>'code')::uuid;
   update satco_monitoring_pilot.seat_records set status='cancelled' where trip_id=p_trip and booking_code=code and status='reserved';
   get diagnostics affected=row_count;
   if affected=0 then raise exception 'No cancellable reservation'; end if;
 elsif p_action='cancel_seat' then
   if r<>'administrator' then raise exception 'Administrator only' using errcode='42501'; end if;
   if cardinality(requested)<>1 then raise exception 'Select one seat'; end if;
   update satco_monitoring_pilot.seat_records set status='cancelled' where trip_id=p_trip and seat_number=requested[1] and status='reserved';
   get diagnostics affected=row_count;
   if affected<>1 then raise exception 'No cancellable reservation'; end if;
 else
   if r not in ('driver','administrator') then raise exception 'Staff only' using errcode='42501'; end if;
   if p_action='start' then
     if t.state<>'scheduled' then raise exception 'Trip cannot start'; end if;
     update satco_monitoring_pilot.trips set state='in_progress' where id=p_trip;
   else
     if t.state<>'in_progress' then raise exception 'Start trip first'; end if;
     if p_action='board' then
       foreach n in array requested loop
         update satco_monitoring_pilot.seat_records set status='on_board',boarded_at=now()
          where trip_id=p_trip and seat_number=n and status='reserved';
         get diagnostics affected=row_count;
         if affected=0 then
           insert into satco_monitoring_pilot.seat_records(trip_id,seat_number,status,passenger_name,contact_no,pickup,destination,source,created_by,boarded_at)
           values(p_trip,n,'on_board',coalesce(p_payload->>'name',''),coalesce(p_payload->>'contact',''),coalesce(p_payload->>'pickup',''),coalesce(p_payload->>'destination',''),r,u,now());
         end if;
       end loop;
     elsif p_action='alight' then
       update satco_monitoring_pilot.seat_records set status='alighted',alighted_at=now()
       where trip_id=p_trip and seat_number=any(requested) and status='on_board';
       get diagnostics affected=row_count;
       if affected<>cardinality(requested) then raise exception 'All selected seats must be occupied'; end if;
     elsif p_action='checkpoint' then
       location:=btrim(coalesce(p_payload->>'location',''));photo:=p_payload->>'photo';
       if location='' or length(location)>160 or length(coalesce(p_payload->>'remarks',''))>500 then raise exception 'Location required or remarks too long'; end if;
       if photo is null or split_part(photo,'/',1)<>p_trip::text or split_part(photo,'/',2)<>u::text
       or not exists(select 1 from storage.objects o where o.bucket_id='satco-monitoring-pilot-proof' and o.name=photo)
       then raise exception 'Upload an authorized sample photo first'; end if;
     elsif p_action='finish' then
       if onboard<>0 or not exists(select 1 from satco_monitoring_pilot.events where trip_id=p_trip and event_type='checkpoint') then
       raise exception 'All passengers must alight and a checkpoint is required'; end if;
       update satco_monitoring_pilot.seat_records set status='no_show' where trip_id=p_trip and status='reserved';
       get diagnostics no_shows=row_count;
       update satco_monitoring_pilot.trips set state='completed' where id=p_trip;
     else raise exception 'Unknown action';
     end if;
   end if;
 end if;
 select count(*) filter(where boarded_at is not null),count(*) filter(where status='on_board'),count(*) filter(where alighted_at is not null)
 into boarded,onboard,alighted from satco_monitoring_pilot.seat_records where trip_id=p_trip;
 insert into satco_monitoring_pilot.events(trip_id,event_type,actor,actor_role,details,photo_path)
 values(p_trip,p_action,u,r,jsonb_build_object('seats',requested,'onBoard',onboard,'boarded',boarded,'alighted',alighted,
 'location',location,'remarks',case when p_action='checkpoint' then p_payload->>'remarks' end,'noShows',no_shows), photo);
 return jsonb_build_object('ok',true,'bookingCode',case when p_action='book' then code end,'onBoard',onboard,'boarded',boarded,'alighted',alighted);
end; $$;
revoke all on function satco_monitoring_pilot.action(text,uuid,jsonb) from public,anon,authenticated;
grant execute on function satco_monitoring_pilot.action(text,uuid,jsonb) to authenticated;

create function public.satco_monitoring_pilot_action(p_action text,p_trip uuid default null,p_payload jsonb default '{}'::jsonb)
returns jsonb language sql security invoker set search_path=''
as $$ select satco_monitoring_pilot.action(p_action,p_trip,p_payload); $$;
revoke all on function public.satco_monitoring_pilot_action(text,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.satco_monitoring_pilot_action(text,uuid,jsonb) to authenticated;
commit;
