begin;
update public.satco_notify_live_config set enabled=true where id=1;
do $$
declare tid uuid; booked json; cancelled json; code text; chatid uuid; 
begin
 insert into public.satco_trips(trip_date,departure_time,route,van_no,driver_name,driver_contact,operator_name,operator_contact,payment_gcash,status,trip_number,booking_open)
 values(date '2099-01-01',time '04:00','SATCO notification rollback QA','LAU 5140','QA','00000000000','QA','00000000000','00000000000','scheduled',1,true)
 returning id into tid;
 insert into public.satco_trip_seats(trip_id,seat_number,status) values(tid,2,'Available'),(tid,3,'Available') on conflict do nothing;
 booked:=public.book_satco_group(tid,array[2,3],array['QA Passenger One','QA Passenger Two'],'QA Pickup','QA Dropoff','00000000000','Pay Upon Boarding',null);
 if (booked->>'success')::boolean is not true then raise exception 'Booking QA failed'; end if;
 cancelled:=public.cancel_satco_booking_items(booked->>'group_booking_code',array[2,3]);
 if (cancelled->>'cancelled_count')::integer<>2 then raise exception 'Cancellation QA failed'; end if;
 update public.satco_bookings set status='Cancelled' where trip_id=tid;
 select inquiry_code into code from public.create_satco_chat('QA Passenger','00000000000',null,'Rollback-only inquiry');
 perform public.passenger_send_satco_chat(code,'00000000000','Rollback-only follow-up');
 select id into chatid from public.satco_chat_threads where inquiry_code=code;
 insert into public.satco_chat_messages(thread_id,sender,message) values(chatid,'ADMIN','Rollback-only admin reply');
 if (select count(*) from public.satco_notify_live_events where created_at>=transaction_timestamp() and not test and kind='booking' and seat_count=2)<>1 then raise exception 'Grouped booking event QA failed'; end if;
 if (select count(*) from public.satco_notify_live_events where created_at>=transaction_timestamp() and not test and kind='cancellation' and seat_count=2)<>1 then raise exception 'Grouped cancellation event QA failed'; end if;
 if (select count(*) from public.satco_notify_live_events where created_at>=transaction_timestamp() and not test and kind='inquiry')<>2 then raise exception 'Passenger-only inquiry QA failed'; end if;
 if (select count(*) from public.satco_notify_live_events where created_at>=transaction_timestamp() and not test)<>4 then raise exception 'Unexpected notification count'; end if;
end $$;
select kind,count(*) as events,sum(seat_count) as seats from public.satco_notify_live_events where created_at>=transaction_timestamp() and not test group by kind order by kind;
rollback;