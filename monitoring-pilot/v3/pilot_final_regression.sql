-- Test existing PILOT data only. No persistent modifications. Never use on production.
begin;
-- Capture private identifiers in transaction-local settings, not in output.
select set_config('satco.audit_admin',(select user_id::text from satco_monitoring_pilot.members where role='administrator' and active limit 1),true),
set_config('satco.audit_old',(select t.assigned_driver::text from satco_monitoring_pilot.trips t where t.state='completed' limit 1),true),
set_config('satco.audit_new',(select t.assigned_driver::text from satco_monitoring_pilot.trips t where t.state='scheduled' limit 1),true),
set_config('satco.audit_done',(select id::text from satco_monitoring_pilot.trips where state='completed' limit 1),true),
set_config('satco.audit_next',(select id::text from satco_monitoring_pilot.trips where state='scheduled' limit 1),true),
set_config('satco.audit_event',(select id::text from satco_monitoring_pilot.events where event_type='checkpoint' and trip_id=(select id from satco_monitoring_pilot.trips where state='completed' limit 1) limit 1),true);
do $test$
begin
 if has_function_privilege('anon','public.satco_monitoring_pilot_action(text,uuid,jsonb)','EXECUTE') or has_function_privilege('anon','public.satco_monitoring_pilot_management(text,uuid,jsonb)','EXECUTE') then raise exception 'Anonymous staff RPC exposed'; end if;
 if exists(select 1 from pg_tables where schemaname='satco_monitoring_pilot' and not rowsecurity) then raise exception 'Pilot table missing RLS'; end if;
 if exists(select 1 from pg_tables where schemaname='satco_monitoring_pilot' and (has_table_privilege('anon',format('%I.%I',schemaname,tablename),'SELECT,INSERT,UPDATE,DELETE') or has_table_privilege('authenticated',format('%I.%I',schemaname,tablename),'SELECT,INSERT,UPDATE,DELETE'))) then raise exception 'Pilot table direct grants';end if;
 if exists(select 1 from storage.buckets where id='satco-monitoring-pilot-proof' and public) then raise exception 'Proof bucket public';end if;
end $test$;
set local role authenticated;
do $test$
declare done uuid:=current_setting('satco.audit_done')::uuid; nxt uuid:=current_setting('satco.audit_next')::uuid; e uuid:=current_setting('satco.audit_event')::uuid; x jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('satco.audit_old'),true);
 begin perform public.satco_monitoring_pilot_action('session'); raise exception 'Inactive driver admitted'; exception when insufficient_privilege then null;end;
 begin perform public.satco_monitoring_pilot_management('report_get',done); raise exception 'Inactive driver read report'; exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('satco.audit_new'),true);
 x:=public.satco_monitoring_pilot_action('trips');
 if jsonb_array_length(x->'trips')<>1 or x->'trips'->0->>'id'<>nxt::text then raise exception 'New driver assignment not scoped';end if;
 begin perform public.satco_monitoring_pilot_action('snapshot',done); raise exception 'Unassigned trip read';exception when insufficient_privilege then null;end;
 begin perform public.satco_monitoring_pilot_management('verification_list',nxt);raise exception 'Driver read confidential verification';exception when insufficient_privilege then null;end;
 begin perform public.satco_monitoring_pilot_management('verify_count',done,jsonb_build_object('eventId',e,'count',2));raise exception 'Driver wrote confidential verification';exception when insufficient_privilege then null;end;
 begin perform public.satco_monitoring_pilot_management('financial_dashboard');raise exception 'Driver read consolidated finances';exception when insufficient_privilege then null;end;
 begin perform public.satco_monitoring_pilot_management('drivers');raise exception 'Driver managed accounts';exception when insufficient_privilege then null;end;
 begin perform public.satco_monitoring_pilot_management('report_review',nxt,jsonb_build_object('decision','approved'));raise exception 'Driver approved report';exception when insufficient_privilege then null;end;
 perform set_config('request.jwt.claim.sub',current_setting('satco.audit_admin'),true);
 x:=public.satco_monitoring_pilot_management('report_get',done)->'report';
 if x->>'status'<>'approved' or (x->>'remitted')::numeric<>3630 or (x->>'variance')::numeric<>0 or x->>'driver_id'<>current_setting('satco.audit_old') then raise exception 'Old driver approved history not retained';end if;
 begin perform public.satco_monitoring_pilot_management('verify_count',done,jsonb_build_object('eventId',e,'count',0,'note',''));raise exception 'Missing mismatch note accepted';exception when raise_exception then if sqlerrm<>'Enter a review note when counts differ' then raise;end if;end;
 perform public.satco_monitoring_pilot_management('verify_count',done,jsonb_build_object('eventId',e,'count',0,'note','ROLLBACK TEST, sample image only'));
 x:=public.satco_monitoring_pilot_management('verification_list',done)->'verifications'->0;
 if (x->>'manualCount')::int<>0 or (x->>'reportedCount')::int<>2 or x->>'aiStatus'<>'disabled' or x->>'reviewedAt' is null then raise exception 'Manual verification persistence failed';end if;
end $test$;
reset role;
-- Create synthetic *metadata* for two photos in the transaction. No real image or file is uploaded.
select set_config('satco.audit_photo1',current_setting('satco.audit_next')||'/'||current_setting('satco.audit_new')||'/'||gen_random_uuid()||'.jpg',true),
set_config('satco.audit_photo2',current_setting('satco.audit_next')||'/'||current_setting('satco.audit_new')||'/'||gen_random_uuid()||'.jpg',true);
insert into storage.objects(bucket_id,name) values('satco-monitoring-pilot-proof',current_setting('satco.audit_photo1')),('satco-monitoring-pilot-proof',current_setting('satco.audit_photo2'));
set local role authenticated;
do $test$
declare nxt uuid:=current_setting('satco.audit_next')::uuid; p1 text:=current_setting('satco.audit_photo1'); p2 text:=current_setting('satco.audit_photo2'); x jsonb; e uuid;
begin
 perform set_config('request.jwt.claim.sub',current_setting('satco.audit_new'),true);
 perform public.satco_monitoring_pilot_action('start',nxt);
 perform public.satco_monitoring_pilot_action('board',nxt,'{"seats":[2,3]}');
 begin perform public.satco_monitoring_pilot_management('checkpoint',nxt,jsonb_build_object('location','TEST','photos',jsonb_build_array(p1,p1)));raise exception 'Duplicate photo accepted';exception when raise_exception then if sqlerrm<>'Provide one to four distinct photos' then raise;end if;end;
 x:=public.satco_monitoring_pilot_management('checkpoint',nxt,jsonb_build_object('location','TEST','photos',jsonb_build_array(p1,p2)));
 if (x->>'photoCount')::int<>2 then raise exception 'Two photos not recorded';end if;
 perform set_config('request.jwt.claim.sub',current_setting('satco.audit_admin'),true);
 x:=public.satco_monitoring_pilot_management('verification_list',nxt)->'verifications'->0;
 if jsonb_array_length(x->'photos')<>2 or (x->>'reportedCount')::int<>2 then raise exception 'Two-photo verification wrong';end if;
 e:=(x->>'eventId')::uuid;
 perform public.satco_monitoring_pilot_management('verify_count',nxt,jsonb_build_object('eventId',e,'count',2,'note',''));
 perform set_config('request.jwt.claim.sub',current_setting('satco.audit_new'),true);
 x:=public.satco_monitoring_pilot_action('snapshot',nxt);
 if x::text like '%manual_count%' or x::text like '%manualCount%' or x::text like '%review_note%' then raise exception 'Confidential data leaked to driver';end if;
 perform public.satco_monitoring_pilot_action('alight',nxt,'{"seats":[2,3]}');
 perform public.satco_monitoring_pilot_action('finish',nxt);
 x:=public.satco_monitoring_pilot_management('report_submit',nxt,'{"cash":1000,"gcash":200,"remitted":900,"fuel":[{"liters":10,"unitCost":60,"fromCash":false,"supplier":"TEST MANAGEMENT PAID"}],"expenses":[{"amount":100,"fromCash":true,"description":"TEST PARKING"}]}');
 if (x->>'expectedCash')::numeric<>900 or (x->>'variance')::numeric<>0 then raise exception 'Incorrect cash deductions';end if;
 x:=public.satco_monitoring_pilot_management('report_get',nxt)->'report';
 if (x->>'fuel_total')::numeric<>600 or (x->>'other_total')::numeric<>100 or (x->>'cash_expenses')::numeric<>100 then raise exception 'Expense calculation error';end if;
 begin perform public.satco_monitoring_pilot_management('report_submit',nxt,'{}');raise exception 'Submitted report not locked';exception when raise_exception then if sqlerrm<>'Report locked; administrator must return it for correction' then raise;end if;end;
end $test$;
reset role;
select 'PASS: anonymous denial, RLS/private storage, inactive and unassigned driver denial, administrator-only review and finance, old-driver approved records preserved, verified-count persistence and mismatch note, two-photo metadata, no review data in driver response, cash vs management-paid expense, submitted report lock' as result;
rollback;
