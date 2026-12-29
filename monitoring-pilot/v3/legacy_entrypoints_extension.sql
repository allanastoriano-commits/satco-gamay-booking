-- Rollback-only extension, insert before final ROLLBACK in shared_inventory_rollback_test.sql.
-- All objects refer to the cloned schema; this is NOT a live migration.
-- Exact legacy RPC names/arguments, bridged to the same checked reserve_core.
create function satco_integration_check_1229.book_satco_seat(p_trip_id uuid,p_seat_number integer,p_passenger_name text,p_pickup_point text,p_dropoff_point text,p_contact_no text,p_payment_method text,p_gcash_reference text default null)
returns json language plpgsql security definer set search_path='' as $$
declare x jsonb; b satco_integration_check_1229.satco_bookings%rowtype; t satco_integration_check_1229.satco_trips%rowtype;
begin
 x:=satco_integration_check_1229.reserve_core(p_trip_id,array[p_seat_number],array[p_passenger_name],p_pickup_point,p_dropoff_point,p_contact_no,p_payment_method,p_gcash_reference,'passenger');
 select * into strict b from satco_integration_check_1229.satco_bookings where booking_code=x->'passengers'->0->>'booking_code';
 select * into strict t from satco_integration_check_1229.satco_trips where id=p_trip_id;
 return json_build_object('success',true,'booking_reference',b.booking_code,'booking_code',b.booking_code,'seat_number',b.seat_number,'passenger_name',b.passenger_name,'payment_method',b.payment_method,'payment_status',b.payment_status,'trip_number',t.trip_number,'trip_date',t.trip_date,'departure_time',t.departure_time,'route',t.route,'van_no',t.van_no,'driver_name',t.driver_name,'driver_contact',t.driver_contact,'status',b.status);
end $$;
create function satco_integration_check_1229.create_satco_booking(p_trip_id uuid,p_seat_number integer,p_passenger_name text,p_pickup_point text,p_dropoff_point text,p_contact_no text,p_payment_method text,p_payment_reference text default null)
returns table(booking_id uuid,booking_code text,seat_number integer,status text) language plpgsql security definer set search_path='' as $$
declare x jsonb;
begin
 x:=satco_integration_check_1229.reserve_core(p_trip_id,array[p_seat_number],array[p_passenger_name],p_pickup_point,p_dropoff_point,p_contact_no,p_payment_method,p_payment_reference,'passenger');
 return query select b.id,b.booking_code,b.seat_number,b.status from satco_integration_check_1229.satco_bookings b where b.booking_code=x->'passengers'->0->>'booking_code';
end $$;
create function satco_integration_check_1229.cancel_satco_booking_items(p_booking_code text,p_seat_numbers integer[])
returns json language plpgsql security definer set search_path='' as $$
declare t uuid; n int; normalized text:=upper(btrim(coalesce(p_booking_code,'')));
begin
 if normalized='' or coalesce(cardinality(p_seat_numbers),0)<1 or cardinality(p_seat_numbers)>14 or (select count(distinct s) from unnest(p_seat_numbers) s)<>cardinality(p_seat_numbers) then raise exception 'Valid booking number and seats required';end if;
 select count(distinct trip_id) into n from satco_integration_check_1229.satco_bookings where (booking_code=normalized or group_booking_code=normalized) and seat_number=any(p_seat_numbers) and status='Booked' and boarded_at is null;
 if n<>1 then raise exception 'No unboarded reservation for that code';end if;
 select trip_id into t from satco_integration_check_1229.satco_bookings where (booking_code=normalized or group_booking_code=normalized) and seat_number=any(p_seat_numbers) and status='Booked' and boarded_at is null limit 1;
 n:=satco_integration_check_1229.cancel_by_code(t,normalized,p_seat_numbers);
 return json_build_object('success',true,'cancelled_count',n);
end $$;
create function satco_integration_check_1229.cancel_satco_booking(p_booking_code text,p_contact_no text)
returns json language plpgsql security definer set search_path='' as $$
declare b satco_integration_check_1229.satco_bookings%rowtype; t satco_integration_check_1229.satco_trips%rowtype;
begin
 select * into b from satco_integration_check_1229.satco_bookings where booking_code=upper(btrim(p_booking_code)) and status='Booked' and boarded_at is null;
 if not found then raise exception 'No unboarded reservation for that code';end if;
 -- Legacy contact argument retained for cached client compatibility; booking number is sufficient.
 perform satco_integration_check_1229.cancel_by_code(b.trip_id,b.booking_code,array[b.seat_number]);
 select * into strict t from satco_integration_check_1229.satco_trips where id=b.trip_id;
 return json_build_object('success',true,'booking_code',b.booking_code,'passenger_name',b.passenger_name,'seat_number',b.seat_number,'trip_number',t.trip_number,'trip_date',t.trip_date,'departure_time',t.departure_time,'route',t.route,'status','Cancelled');
end $$;
revoke all on function satco_integration_check_1229.book_satco_seat(uuid,int,text,text,text,text,text,text),satco_integration_check_1229.create_satco_booking(uuid,int,text,text,text,text,text,text),satco_integration_check_1229.cancel_satco_booking_items(text,int[]),satco_integration_check_1229.cancel_satco_booking(text,text) from public,anon,authenticated;
grant execute on function satco_integration_check_1229.book_satco_seat(uuid,int,text,text,text,text,text,text),satco_integration_check_1229.create_satco_booking(uuid,int,text,text,text,text,text,text),satco_integration_check_1229.cancel_satco_booking_items(text,int[]),satco_integration_check_1229.cancel_satco_booking(text,text) to anon,authenticated;
set local role anon;
do $test$
declare t uuid:='10000000-0000-0000-0000-000000000002';
begin
 begin perform satco_integration_check_1229.book_satco_seat(t,6,'TEST',null,null,null,null,null);raise exception 'Legacy single bypass';exception when raise_exception then if sqlerrm<>'Public booking paused' then raise;end if;end;
 begin perform satco_integration_check_1229.create_satco_booking(t,6,'TEST',null,null,null,null,null);raise exception 'Legacy create bypass';exception when raise_exception then if sqlerrm<>'Public booking paused' then raise;end if;end;
 begin insert into satco_integration_check_1229.satco_bookings(trip_id,seat_number,passenger_name,pickup_point,dropoff_point,payment_method,status) values(t,6,'TEST','','','Pay Upon Boarding','Booked');raise exception 'Direct insert bypass';exception when insufficient_privilege then null;end;
end $test$;
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','20000000-0000-0000-0000-000000000001',true);
select satco_integration_check_1229.staff_action('mode',null,null,true);
reset role;
set local role anon;
do $test$
declare t uuid:='10000000-0000-0000-0000-000000000002'; a json; k text;
begin
 a:=satco_integration_check_1229.book_satco_seat(t,6,'TEST',null,null,null,null,null);
 if a->>'booking_code' is null or a->>'status'<>'Booked' or a->>'payment_method'<>'Pay Upon Boarding' then raise exception 'Legacy response mismatch';end if;
 select b.booking_code into k from satco_integration_check_1229.create_satco_booking(t,7,'TEST',null,null,null,null,null) b;
 if k is null then raise exception 'Legacy create omitted booking code';end if;
 if satco_integration_check_1229.public_seats(t)<>'[6,7]'::jsonb then raise exception 'Legacy booking inventory mismatch';end if;
 perform satco_integration_check_1229.cancel_satco_booking_items(a->>'booking_code',array[6]);
 if satco_integration_check_1229.public_seats(t)<>'[7]'::jsonb then raise exception 'Legacy cancel inventory mismatch';end if;
 perform set_config('satco.legacy_booking_code',k,true);
end $test$;
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','20000000-0000-0000-0000-000000000001',true);
select satco_integration_check_1229.staff_action('start','10000000-0000-0000-0000-000000000002'::uuid);
select satco_integration_check_1229.staff_action('board','10000000-0000-0000-0000-000000000002'::uuid,array[7]);
reset role;
set local role anon;
do $test$
declare t uuid:='10000000-0000-0000-0000-000000000002'; k text:=current_setting('satco.legacy_booking_code');
begin
 begin perform satco_integration_check_1229.book_satco_seat(t,8,'TEST',null,null,null,null,null);raise exception 'Old single booking bypass after start';exception when raise_exception then if sqlerrm<>'Trip unavailable for reservations' then raise;end if;end;
 begin perform satco_integration_check_1229.create_satco_booking(t,8,'TEST',null,null,null,null,null);raise exception 'Old create bypass after start';exception when raise_exception then if sqlerrm<>'Trip unavailable for reservations' then raise;end if;end;
 begin perform satco_integration_check_1229.cancel_satco_booking(k,null);raise exception 'Onboard cancelled via legacy RPC';exception when raise_exception then if sqlerrm<>'No unboarded reservation for that code' then raise;end if;end;
 begin perform satco_integration_check_1229.cancel_satco_booking_items(k,array[7]);raise exception 'Onboard cancelled via legacy group';exception when raise_exception then if sqlerrm<>'No unboarded reservation for that code' then raise;end if;end;
end $test$;
reset role;
select 'PASS: older booking names share mode/status/seat controls; direct inserts denied; legacy response fields preserved; cancellation frees reserved seat only and cannot cancel an on-board passenger' as result;
