-- ISOLATED PRODUCTION-CONTRACT TEST, NOT A DEPLOYMENT MIGRATION.
-- Clones schema only; inserts synthetic data into a private scratch schema; always roll back.
-- The existing public tables, functions, special requests, inquiries and real queue are not changed.
begin;
create schema satco_integration_check_1229;
revoke all on schema satco_integration_check_1229 from public,anon,authenticated;
grant usage on schema satco_integration_check_1229 to anon,authenticated;
create table satco_integration_check_1229.satco_trips (like public.satco_trips including all);
create table satco_integration_check_1229.satco_bookings (like public.satco_bookings including all);
create table satco_integration_check_1229.satco_trip_seats (like public.satco_trip_seats including all);
alter table satco_integration_check_1229.satco_trips add column monitoring_started_at timestamptz, add column monitoring_completed_at timestamptz;
alter table satco_integration_check_1229.satco_bookings drop constraint satco_bookings_status_check;
alter table satco_integration_check_1229.satco_bookings add constraint candidate_status_check check(status in ('Booked','Cancelled','Alighted','No Show')),
  add column monitor_source text not null default 'legacy' check(monitor_source in ('legacy','passenger','driver','administrator','walk_in')),
  add column boarded_at timestamptz, add column alighted_at timestamptz,
  add constraint candidate_boarding_check check(alighted_at is null or (boarded_at is not null and status='Alighted' and alighted_at>=boarded_at)),
  add foreign key (trip_id) references satco_integration_check_1229.satco_trips(id);
alter table satco_integration_check_1229.satco_trip_seats add foreign key(trip_id) references satco_integration_check_1229.satco_trips(id);
create table satco_integration_check_1229.settings(singleton boolean primary key check(singleton), public_booking_open boolean not null);
insert into satco_integration_check_1229.settings values(true,true);
create table satco_integration_check_1229.members(user_id uuid primary key, role text not null check(role in ('administrator','driver')), active boolean not null default true);
create table satco_integration_check_1229.assignment(trip_id uuid primary key references satco_integration_check_1229.satco_trips(id),driver uuid not null references satco_integration_check_1229.members(user_id));
create table satco_integration_check_1229.queue(event_key text primary key, kind text not null, seat_count int not null);
-- The same lifecycle occupancy mechanism as production: Booked rows alone hold active seats.
create function satco_integration_check_1229.sync_seat() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' and old.status='Booked' and (new.status is distinct from old.status or new.seat_number is distinct from old.seat_number or new.trip_id is distinct from old.trip_id) then
   update satco_integration_check_1229.satco_trip_seats set status='Available' where trip_id=old.trip_id and seat_number=old.seat_number;
 end if;
 if new.status='Booked' then
   update satco_integration_check_1229.satco_trip_seats set status='Booked' where trip_id=new.trip_id and seat_number=new.seat_number;
 end if;
 return new;
end $$;
create trigger candidate_seat_sync after insert or update of status on satco_integration_check_1229.satco_bookings for each row execute function satco_integration_check_1229.sync_seat();
-- Test outbox only. Preserves production grouping by transaction and group, without sending real notices.
create function satco_integration_check_1229.booking_event() returns trigger
language plpgsql security definer set search_path='' as $$
declare k text; g text;
begin
 if tg_op='INSERT' then
   if new.status<>'Booked' or new.monitor_source='walk_in' or new.boarded_at is not null then return new; end if;
   k:='booking';
 elsif tg_op='UPDATE' then
   if new.status<>'Cancelled' or old.status='Cancelled' then return new; end if;
   k:='cancellation';
 end if;
 g:=coalesce(nullif(new.group_booking_code,''),new.id::text);
 insert into satco_integration_check_1229.queue(event_key,kind,seat_count)
 values(k||':'||pg_current_xact_id()::text||':'||md5(g),k,1)
 on conflict(event_key) do update set seat_count=satco_integration_check_1229.queue.seat_count+1;
 return new;
end $$;
create trigger candidate_notification after insert or update of status on satco_integration_check_1229.satco_bookings for each row execute function satco_integration_check_1229.booking_event();
-- All mutation paths use one authoritative booking table and the same locks.
create function satco_integration_check_1229.reserve_core(p_trip_id uuid,p_seat_numbers integer[],p_passenger_names text[],p_pickup_point text,p_dropoff_point text,p_contact_no text,p_payment_method text,p_gcash_reference text,p_source text)
returns jsonb language plpgsql set search_path='' as $$
declare t satco_integration_check_1229.satco_trips%rowtype; g text; n int; i int; allowed boolean; method text; pay_status text;
begin
 n:=coalesce(cardinality(p_seat_numbers),0);
 if n<1 or n>5 or array_ndims(p_seat_numbers) is distinct from 1 or (select count(distinct x) from unnest(p_seat_numbers) x)<>n or exists(select 1 from unnest(p_seat_numbers) x where x is null or x<2 or x>15) then raise exception 'Invalid seat selection'; end if;
 if p_source not in ('passenger','driver','administrator') then raise exception 'Invalid reservation source'; end if;
 if p_source='passenger' and (cardinality(coalesce(p_passenger_names,array[]::text[]))<>n or exists(select 1 from unnest(p_passenger_names) x where nullif(btrim(x),'') is null)) then raise exception 'Passenger name required'; end if;
 if p_passenger_names is not null and exists(select 1 from unnest(p_passenger_names) x where length(x)>120) then raise exception 'Passenger name too long'; end if;
 if length(coalesce(p_contact_no,''))>40 or length(coalesce(p_pickup_point,''))>160 or length(coalesce(p_dropoff_point,''))>160 then raise exception 'Details too long'; end if;
 if lower(btrim(coalesce(p_payment_method,'Pay Upon Boarding'))) in ('pay on board','pay upon boarding','payment upon boarding','') then method:='Pay Upon Boarding';pay_status:='Pending';
 elsif lower(btrim(p_payment_method))='gcash' then method:='GCash';pay_status:='For Verification';else raise exception 'Invalid payment method';end if;
 -- Settings lock precedes trip lock; trip lock precedes sorted seat locks. Staff mode change locks only settings.
 select public_booking_open into allowed from satco_integration_check_1229.settings where singleton is true for share;
 select * into t from satco_integration_check_1229.satco_trips where id=p_trip_id for update;
 if not found or t.status<>'scheduled' or t.monitoring_started_at is not null then raise exception 'Trip unavailable for reservations';end if;
 if p_source='passenger' and (not coalesce(allowed,false) or not t.booking_open) then raise exception 'Public booking paused';end if;
 perform 1 from satco_integration_check_1229.satco_trip_seats where trip_id=p_trip_id and seat_number=any(p_seat_numbers) order by seat_number for update;
 if (select count(*) from satco_integration_check_1229.satco_trip_seats where trip_id=p_trip_id and seat_number=any(p_seat_numbers) and status='Available')<>n then raise exception 'Seat already occupied';end if;
 g:='SATCO-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,20));
 for i in 1..n loop
   insert into satco_integration_check_1229.satco_bookings(booking_code,group_booking_code,trip_id,seat_number,passenger_name,pickup_point,dropoff_point,contact_no,payment_method,payment_reference,payment_status,status,monitor_source)
   values(g||'-'||i,g,p_trip_id,p_seat_numbers[i],btrim(coalesce(p_passenger_names[i],'')),btrim(coalesce(p_pickup_point,'')),btrim(coalesce(p_dropoff_point,'')),nullif(btrim(coalesce(p_contact_no,'')),''),method,case when method='GCash' then nullif(btrim(p_gcash_reference),'') else null end,pay_status,'Booked',p_source);
 end loop;
 return jsonb_build_object('success',true,'group_booking_code',g,'passengers',(select jsonb_agg(jsonb_build_object('booking_code',booking_code,'passenger_name',passenger_name,'seat_number',seat_number) order by seat_number) from satco_integration_check_1229.satco_bookings where group_booking_code=g),'trip_date',t.trip_date,'departure_time',t.departure_time,'route',t.route,'van_no',t.van_no);
end $$;
-- Public wrapper uses the original group-booking signature with no caller-controllable staff role.
create function satco_integration_check_1229.book_satco_group(p_trip_id uuid,p_seat_numbers integer[],p_passenger_names text[],p_pickup_point text,p_dropoff_point text,p_contact_no text,p_payment_method text,p_gcash_reference text default null)
returns jsonb language sql security definer set search_path='' as $$
 select satco_integration_check_1229.reserve_core(p_trip_id,p_seat_numbers,p_passenger_names,p_pickup_point,p_dropoff_point,p_contact_no,p_payment_method,p_gcash_reference,'passenger');
$$;
create function satco_integration_check_1229.cancel_by_code(p_trip_id uuid,p_code text,p_seats int[]) returns int
language plpgsql security definer set search_path='' as $$
declare changed int;
begin
 if nullif(btrim(p_code),'') is null then raise exception 'Booking number required';end if;
 perform 1 from satco_integration_check_1229.satco_trips where id=p_trip_id and status='scheduled' for update;
 if not found then raise exception 'Trip unavailable';end if;
 update satco_integration_check_1229.satco_bookings set status='Cancelled',updated_at=now() where trip_id=p_trip_id and (booking_code=upper(btrim(p_code)) or group_booking_code=upper(btrim(p_code))) and seat_number=any(p_seats) and status='Booked' and boarded_at is null;
 get diagnostics changed=row_count;
 if changed=0 then raise exception 'No reserved seats for that code';end if;
 return changed;
end $$;
-- Public seat snapshot contains only occupied seat numbers, never names or codes.
create function satco_integration_check_1229.public_seats(p_trip_id uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(seat_number order by seat_number),'[]'::jsonb) from satco_integration_check_1229.satco_bookings where trip_id=p_trip_id and status='Booked';
$$;
-- Staff mutation dispatcher, each action rechecks the authenticated principal AND assignment.
create function satco_integration_check_1229.staff_action(p_action text,p_trip_id uuid,p_seats int[] default null,p_open boolean default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); r text; t satco_integration_check_1229.satco_trips%rowtype; changed int; n int; seat int;
begin
 select role into r from satco_integration_check_1229.members where user_id=u and active;
 if r is null then raise exception 'Staff access denied' using errcode='42501';end if;
 if p_action='mode' then
   if r<>'administrator' then raise exception 'Administrator only' using errcode='42501';end if;
   if p_open is null then raise exception 'Mode required';end if;
   update satco_integration_check_1229.settings set public_booking_open=p_open where singleton is true;
   get diagnostics changed=row_count;if changed<>1 then raise exception 'Missing booking mode';end if;
   return jsonb_build_object('ok',true,'open',p_open);
 end if;
 if r='driver' and not exists(select 1 from satco_integration_check_1229.assignment where trip_id=p_trip_id and driver=u) then raise exception 'Unassigned trip' using errcode='42501';end if;
 if p_action='book' then
   return satco_integration_check_1229.reserve_core(p_trip_id,p_seats,null,null,null,null,'Pay Upon Boarding',null,r);
 end if;
 select * into t from satco_integration_check_1229.satco_trips where id=p_trip_id for update;
 if not found then raise exception 'Trip unavailable';end if;
 if p_action='snapshot' then
   return jsonb_build_object('reserved',(select count(*) from satco_integration_check_1229.satco_bookings where trip_id=p_trip_id and status='Booked' and boarded_at is null),'onBoard',(select count(*) from satco_integration_check_1229.satco_bookings where trip_id=p_trip_id and status='Booked' and boarded_at is not null),'boarded',(select count(*) from satco_integration_check_1229.satco_bookings where trip_id=p_trip_id and boarded_at is not null),'alighted',(select count(*) from satco_integration_check_1229.satco_bookings where trip_id=p_trip_id and alighted_at is not null),'state',t.status);
 end if;
 if t.status<>'scheduled' then raise exception 'Trip closed';end if;
 if p_action in ('board','alight','cancel_seat') then
   n:=coalesce(cardinality(p_seats),0);
   if n<1 or n>14 or (select count(distinct x) from unnest(p_seats) x)<>n or exists(select 1 from unnest(p_seats) x where x is null or x<2 or x>15) then raise exception 'Invalid seats';end if;
   perform 1 from satco_integration_check_1229.satco_trip_seats where trip_id=p_trip_id and seat_number=any(p_seats) order by seat_number for update;
 end if;
 if p_action='start' then
   if t.monitoring_started_at is not null then raise exception 'Trip already started';end if;
   update satco_integration_check_1229.satco_trips set monitoring_started_at=clock_timestamp(),booking_open=false where id=p_trip_id;
 elsif p_action='board' then
   if t.monitoring_started_at is null then raise exception 'Start trip first';end if;
   foreach seat in array p_seats loop
     update satco_integration_check_1229.satco_bookings set boarded_at=clock_timestamp(),updated_at=now() where trip_id=p_trip_id and seat_number=seat and status='Booked' and boarded_at is null;
     get diagnostics changed=row_count;
     if changed=0 then
       if exists(select 1 from satco_integration_check_1229.satco_bookings where trip_id=p_trip_id and seat_number=seat and status='Booked') then raise exception 'Seat already on board';end if;
       insert into satco_integration_check_1229.satco_bookings(trip_id,seat_number,passenger_name,pickup_point,dropoff_point,payment_method,status,monitor_source,boarded_at)
       values(p_trip_id,seat,'','','','Pay Upon Boarding','Booked','walk_in',clock_timestamp());
     end if;
   end loop;
 elsif p_action='alight' then
   update satco_integration_check_1229.satco_bookings set status='Alighted',alighted_at=clock_timestamp(),updated_at=now() where trip_id=p_trip_id and seat_number=any(p_seats) and status='Booked' and boarded_at is not null;
   get diagnostics changed=row_count;if changed<>n then raise exception 'Select on-board seats';end if;
 elsif p_action='cancel_seat' then
   if r<>'administrator' then raise exception 'Administrator only' using errcode='42501';end if;
   update satco_integration_check_1229.satco_bookings set status='Cancelled',updated_at=now() where trip_id=p_trip_id and seat_number=any(p_seats) and status='Booked' and boarded_at is null;
   get diagnostics changed=row_count;if changed<>n then raise exception 'Select reserved seats';end if;
 elsif p_action='finish' then
   if t.monitoring_started_at is null or exists(select 1 from satco_integration_check_1229.satco_bookings where trip_id=p_trip_id and status='Booked' and boarded_at is not null) then raise exception 'Passengers still on board or trip not started';end if;
   update satco_integration_check_1229.satco_bookings set status='No Show',updated_at=now() where trip_id=p_trip_id and status='Booked' and boarded_at is null;
   update satco_integration_check_1229.satco_trips set status='completed',booking_open=false,monitoring_completed_at=clock_timestamp() where id=p_trip_id;
 else raise exception 'Unknown action';end if;
 return jsonb_build_object('ok',true);
end $$;
-- RLS deny-by-default plus revoked direct privileges; grant only role-checked wrappers.
do $policies$ declare tab text;begin
 foreach tab in array array['satco_trips','satco_bookings','satco_trip_seats','settings','members','assignment','queue'] loop
   execute format('alter table satco_integration_check_1229.%I enable row level security',tab);
 end loop;
end $policies$;
revoke all on all tables in schema satco_integration_check_1229 from public,anon,authenticated;
revoke all on all functions in schema satco_integration_check_1229 from public,anon,authenticated;
grant execute on function satco_integration_check_1229.book_satco_group(uuid,int[],text[],text,text,text,text,text) to anon,authenticated;
grant execute on function satco_integration_check_1229.cancel_by_code(uuid,text,int[]) to anon,authenticated;
grant execute on function satco_integration_check_1229.public_seats(uuid) to anon,authenticated;
grant execute on function satco_integration_check_1229.staff_action(text,uuid,int[],boolean) to authenticated;
-- Synthetic fixtures: no live bookings or identities copied.
insert into satco_integration_check_1229.satco_trips(id,trip_date,departure_time,route,van_no,driver_name,driver_contact,operator_name,operator_contact,payment_gcash) values
 ('10000000-0000-0000-0000-000000000001','2099-01-01','04:00','TEST A','TEST VAN','TEST DRIVER','','TEST OPERATOR','',''),
 ('10000000-0000-0000-0000-000000000002','2099-01-01','14:00','TEST B','TEST VAN','TEST DRIVER','','TEST OPERATOR','','');
insert into satco_integration_check_1229.satco_trip_seats(trip_id,seat_number,status)
 select id,n,case when n=1 then 'Booked' else 'Available' end from satco_integration_check_1229.satco_trips cross join generate_series(1,15) n;
insert into satco_integration_check_1229.members(user_id,role) values('20000000-0000-0000-0000-000000000001','administrator'),('20000000-0000-0000-0000-000000000002','driver');
insert into satco_integration_check_1229.assignment values('10000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000002');
set local role anon;
do $anon$
declare t uuid:='10000000-0000-0000-0000-000000000001'; x jsonb; g text;
begin
 begin perform satco_integration_check_1229.staff_action('snapshot',t);raise exception 'Anonymous staff access';exception when insufficient_privilege then null;end;
 begin perform count(*) from satco_integration_check_1229.satco_bookings;raise exception 'Direct booking data exposed';exception when insufficient_privilege then null;end;
 begin perform satco_integration_check_1229.reserve_core(t,array[2],array['TEST'],null,null,null,null,null,'driver');raise exception 'Direct privileged booking';exception when insufficient_privilege then null;end;
 begin perform satco_integration_check_1229.book_satco_group(t,array[2],array[''],null,null,null,null);raise exception 'Blank name accepted';exception when raise_exception then if sqlerrm<>'Passenger name required' then raise;end if;end;
 x:=satco_integration_check_1229.book_satco_group(t,array[2,3],array['TEST ONE','TEST TWO'],null,null,null,null);
 g:=x->>'group_booking_code';if g is null or jsonb_array_length(x->'passengers')<>2 then raise exception 'Original booking response mismatch';end if;
 if satco_integration_check_1229.public_seats(t)<>'[2,3]'::jsonb then raise exception 'Public occupancy mismatch';end if;
 perform set_config('satco.candidate_group',g,true);
end $anon$;
reset role;
set local role authenticated;
do $staff$
declare t uuid:='10000000-0000-0000-0000-000000000001'; other uuid:='10000000-0000-0000-0000-000000000002'; g text:=current_setting('satco.candidate_group'); x jsonb;
begin
 perform set_config('request.jwt.claim.sub','20000000-0000-0000-0000-000000000003',true);
 begin perform satco_integration_check_1229.staff_action('snapshot',t);raise exception 'Unenrolled staff access';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub','20000000-0000-0000-0000-000000000002',true);
 begin perform satco_integration_check_1229.staff_action('snapshot',other);raise exception 'Unassigned driver access';exception when insufficient_privilege then null;end;
 begin perform satco_integration_check_1229.staff_action('book',t,array[2]);raise exception 'Duplicate seat accepted';exception when raise_exception then if sqlerrm<>'Seat already occupied' then raise;end if;end;
 begin perform satco_integration_check_1229.staff_action('mode',null,null,false);raise exception 'Driver mode override';exception when insufficient_privilege then null;end;
 begin perform satco_integration_check_1229.staff_action('cancel_seat',t,array[2]);raise exception 'Driver seat-only cancellation';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub','20000000-0000-0000-0000-000000000001',true);
 perform satco_integration_check_1229.staff_action('mode',null,null,false);
 begin perform satco_integration_check_1229.book_satco_group(t,array[4],array['TEST'],null,null,null,null);raise exception 'Public booking bypass';exception when raise_exception then if sqlerrm<>'Public booking paused' then raise;end if;end;
 perform satco_integration_check_1229.staff_action('cancel_seat',t,array[2]);
 perform set_config('request.jwt.claim.sub','20000000-0000-0000-0000-000000000002',true);
 perform satco_integration_check_1229.staff_action('book',t,array[2,4]);
 if satco_integration_check_1229.public_seats(t)<>'[2,3,4]'::jsonb then raise exception 'Driver/public inventory divergence';end if;
 if satco_integration_check_1229.cancel_by_code(t,g,array[3])<>1 then raise exception 'Partial cancellation failed';end if;
 perform satco_integration_check_1229.staff_action('start',t);
 begin perform satco_integration_check_1229.book_satco_group(t,array[7],array['TEST'],null,null,null,null);raise exception 'Started trip public booking accepted';exception when raise_exception then if sqlerrm<>'Trip unavailable for reservations' then raise;end if;end;
 perform satco_integration_check_1229.staff_action('board',t,array[2,4,5]);
 begin perform satco_integration_check_1229.staff_action('finish',t);raise exception 'Trip finished with passengers';exception when raise_exception then if sqlerrm<>'Passengers still on board or trip not started' then raise;end if;end;
 perform satco_integration_check_1229.staff_action('alight',t,array[2]);
 perform satco_integration_check_1229.staff_action('board',t,array[2]);
 x:=satco_integration_check_1229.staff_action('snapshot',t);
 if (x->>'boarded')::int<>4 or (x->>'onBoard')::int<>3 or (x->>'alighted')::int<>1 then raise exception 'Seat reuse tally mismatch: %',x;end if;
 perform satco_integration_check_1229.staff_action('alight',t,array[2,4,5]);
 perform satco_integration_check_1229.staff_action('finish',t);
 x:=satco_integration_check_1229.staff_action('snapshot',t);
 if x->>'state'<>'completed' or (x->>'boarded')::int<>4 or (x->>'onBoard')::int<>0 or (x->>'alighted')::int<>4 then raise exception 'Completion tally mismatch: %',x;end if;
 if satco_integration_check_1229.public_seats(t)<>'[]'::jsonb then raise exception 'Finished seats not free';end if;
end $staff$;
reset role;
do $outbox$
declare n int; b int; c int;
begin
 select count(*),coalesce(sum(seat_count) filter(where kind='booking'),0),coalesce(sum(seat_count) filter(where kind='cancellation'),0) into n,b,c from satco_integration_check_1229.queue;
 if n<>3 or b<>4 or c<>2 then raise exception 'False or missing notification group: rows %, booked %, cancelled %',n,b,c;end if;
 if exists(select 1 from satco_integration_check_1229.satco_bookings where passenger_name in ('TEST ONE','TEST TWO') and (contact_no is not null or pickup_point<>'' or dropoff_point<>'' or payment_method<>'Pay Upon Boarding')) then raise exception 'Optional field defaults wrong';end if;
end $outbox$;
select 'PASS: cloned production booking/seat schema, required names, optional details, shared occupancy, duplicate rejection, public pause, staff reservation, partial cancellation, board/alight seat reuse, completion, staff authorization, grouped test outbox with no false boarding/alighting notices' as result;
rollback;
