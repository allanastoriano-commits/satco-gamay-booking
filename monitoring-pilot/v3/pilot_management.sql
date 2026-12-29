-- Additive PILOT ONLY. No public production tables or functions altered.
begin;
create table satco_monitoring_pilot.driver_profiles(
 user_id uuid primary key references satco_monitoring_pilot.members(user_id),
 display_name text not null check(length(display_name) between 1 and 120),
 contact text not null default '' check(length(contact)<=40),
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now()
);
insert into satco_monitoring_pilot.driver_profiles(user_id,display_name)
 select m.user_id,'Pilot driver' from satco_monitoring_pilot.members m join auth.users a on a.id=m.user_id
 where m.role='driver' and m.active and a.email='satco-pilot-driver@example.com';
create table satco_monitoring_pilot.trip_reports(
 trip_id uuid primary key references satco_monitoring_pilot.trips(id),
 driver_id uuid not null references satco_monitoring_pilot.members(user_id),
 submitted_by uuid not null references satco_monitoring_pilot.members(user_id),
 cash numeric(14,2) not null check(cash>=0),
 gcash numeric(14,2) not null check(gcash>=0),
 remitted numeric(14,2) not null check(remitted>=0),
 fuel jsonb not null default '[]',
 expenses jsonb not null default '[]',
 fuel_liters numeric(12,3) not null check(fuel_liters>=0),
 fuel_total numeric(14,2) not null check(fuel_total>=0),
 other_total numeric(14,2) not null check(other_total>=0),
 cash_expenses numeric(14,2) not null check(cash_expenses>=0),
 expected_cash numeric(14,2) not null,
 variance numeric(14,2) not null,
 total_boarded int not null check(total_boarded>=0),
 proof_path text,
 remarks text not null default '',
 status text not null default 'submitted' check(status in ('submitted','returned','approved')),
 review_note text not null default '',
 reviewed_by uuid references satco_monitoring_pilot.members(user_id),
 reviewed_at timestamptz,
 updated_at timestamptz not null default now()
);
create table satco_monitoring_pilot.proof_reviews(
 event_id uuid primary key references satco_monitoring_pilot.events(id),
 photo_paths text[] not null default '{}',
 manual_count integer check(manual_count between 0 and 30),
 review_note text not null default '',
 reviewed_by uuid references satco_monitoring_pilot.members(user_id),
 reviewed_at timestamptz,
 ai_count integer check(ai_count between 0 and 30),
 ai_status text not null default 'disabled' check(ai_status in ('disabled','pending','estimated','failed'))
);
create table satco_monitoring_pilot.management_audit(
 id uuid primary key default gen_random_uuid(),
 action text not null, actor uuid not null references satco_monitoring_pilot.members(user_id),
 trip_id uuid references satco_monitoring_pilot.trips(id),
 target uuid references satco_monitoring_pilot.members(user_id),
 details jsonb not null default '{}', created_at timestamptz not null default now()
);
alter table satco_monitoring_pilot.driver_profiles enable row level security;
alter table satco_monitoring_pilot.trip_reports enable row level security;
alter table satco_monitoring_pilot.proof_reviews enable row level security;
alter table satco_monitoring_pilot.management_audit enable row level security;
revoke all on satco_monitoring_pilot.driver_profiles,satco_monitoring_pilot.trip_reports,satco_monitoring_pilot.proof_reviews,satco_monitoring_pilot.management_audit from public,anon,authenticated;
-- Existing photos remain reviewable; AI metadata is never attached to driver-visible activity rows.
insert into satco_monitoring_pilot.proof_reviews(event_id,photo_paths)
 select id,array[photo_path] from satco_monitoring_pilot.events where event_type='checkpoint' and photo_path is not null;

create function satco_monitoring_pilot.management(p_action text,p_trip uuid,p_payload jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
 u uuid:=auth.uid(); r text; t satco_monitoring_pilot.trips%rowtype;
 target_id uuid; target_email text; nm text; tel text; report satco_monitoring_pilot.trip_reports%rowtype;
 ev satco_monitoring_pilot.events%rowtype; v_event_id uuid; p text; paths text[]; res jsonb;
 line jsonb; fuel_lines jsonb:='[]'; expense_lines jsonb:='[]'; liters numeric; unit_cost numeric; amount numeric;
 sum_liters numeric:=0; sum_fuel numeric:=0; sum_other numeric:=0; sum_cash_expense numeric:=0;
 cash_value numeric; gcash_value numeric; remit_value numeric; expected_value numeric; boarded int; description text; note text;
 count_value int; date_from date; date_to date; pay_from_cash boolean;
begin
 if u is null then raise exception 'Sign in required' using errcode='42501'; end if;
 -- All operations check membership against the database, including existing access tokens.
 select role into r from satco_monitoring_pilot.members where user_id=u and active;
 if r is null or r not in ('administrator','driver') then raise exception 'Staff access denied' using errcode='42501'; end if;
 if p_payload is null or jsonb_typeof(p_payload)<>'object' or octet_length(p_payload::text)>24000 then raise exception 'Invalid request'; end if;
 if p_action in ('drivers','create_driver','edit_driver','set_driver_active','assign_driver','financial_dashboard','verification_list','verify_count','report_review') and r<>'administrator' then raise exception 'Administrator only' using errcode='42501';end if;
 if p_action='drivers' then
   return jsonb_build_object('drivers',coalesce((select jsonb_agg(jsonb_build_object('id',d.user_id,'name',d.display_name,'contact',d.contact,'email',a.email,'active',m.active) order by m.active desc,d.display_name)
    from satco_monitoring_pilot.driver_profiles d join satco_monitoring_pilot.members m on m.user_id=d.user_id join auth.users a on a.id=d.user_id where m.role='driver'),'[]'),
    'trips',coalesce((select jsonb_agg(jsonb_build_object('id',x.id,'label',x.label,'state',x.state,'departureAt',x.departure_at,'driverId',x.assigned_driver) order by x.departure_at) from satco_monitoring_pilot.trips x),'[]'));
 elsif p_action in ('create_driver','edit_driver','set_driver_active','assign_driver') then
   target_id:=(p_payload->>'driverId')::uuid;
   nm:=btrim(coalesce(p_payload->>'name',''));tel:=btrim(coalesce(p_payload->>'contact',''));
   if p_action='create_driver' then
     -- Only a newly provisioned, specifically marked pilot identity may be enrolled by this path.
     select email into target_email from auth.users where id=target_id and email ~ '^satco-pilot-[a-z0-9-]+@example[.]com$' and raw_app_meta_data->>'satco_pilot_driver'='true';
     if target_email is null or exists(select 1 from satco_monitoring_pilot.members where user_id=target_id) or exists(select 1 from public.satco_admins where user_id=target_id) then raise exception 'Not a new pilot driver identity';end if;
     if nm='' or length(nm)>120 or length(tel)>40 then raise exception 'Enter a valid driver name and optional contact';end if;
     if (select count(*) from satco_monitoring_pilot.driver_profiles)>=12 then raise exception 'Pilot driver limit reached';end if;
     insert into satco_monitoring_pilot.members(user_id,role) values(target_id,'driver');
     insert into satco_monitoring_pilot.driver_profiles(user_id,display_name,contact) values(target_id,nm,tel);
   else
     if not exists(select 1 from satco_monitoring_pilot.driver_profiles d join satco_monitoring_pilot.members m on m.user_id=d.user_id where d.user_id=target_id and m.role='driver') then raise exception 'Unknown pilot driver';end if;
     if p_action='edit_driver' then
       if nm='' or length(nm)>120 or length(tel)>40 then raise exception 'Enter a valid driver name and optional contact';end if;
       update satco_monitoring_pilot.driver_profiles set display_name=nm,contact=tel,updated_at=now() where user_id=target_id;
     elsif p_action='set_driver_active' then
       if jsonb_typeof(p_payload->'active') is distinct from 'boolean' then raise exception 'Choose active or inactive';end if;
       update satco_monitoring_pilot.members set active=(p_payload->>'active')::boolean where user_id=target_id and role='driver';
     else
       select * into t from satco_monitoring_pilot.trips where id=p_trip for update;
       if not found or t.state='completed' then raise exception 'Completed trips retain original driver assignment';end if;
       if not exists(select 1 from satco_monitoring_pilot.members where user_id=target_id and role='driver' and active) then raise exception 'Choose an active driver';end if;
       if t.state='in_progress' and btrim(coalesce(p_payload->>'reason',''))='' then raise exception 'Enter a reason for in-progress reassignment';end if;
       insert into satco_monitoring_pilot.management_audit(action,actor,trip_id,target,details) values('assignment_previous',u,p_trip,t.assigned_driver,jsonb_build_object('reason',left(coalesce(p_payload->>'reason',''),500)));
       update satco_monitoring_pilot.trips set assigned_driver=target_id where id=p_trip;
     end if;
   end if;
   insert into satco_monitoring_pilot.management_audit(action,actor,trip_id,target,details) values(p_action,u,case when p_action='assign_driver' then p_trip end,target_id,jsonb_build_object('active',p_payload->'active','reason',left(coalesce(p_payload->>'reason',''),500)));
   return jsonb_build_object('ok',true);
 elsif p_action='financial_dashboard' then
   date_from:=coalesce((nullif(p_payload->>'from',''))::date,'2000-01-01');
   date_to:=coalesce((nullif(p_payload->>'to',''))::date,'2100-01-01');
   if date_to<date_from then raise exception 'Invalid date range';end if;
   return jsonb_build_object('reports',coalesce((select jsonb_agg(to_jsonb(q) order by q.departure_at desc) from (
       select f.*,x.label,x.departure_at,d.display_name as driver_name from satco_monitoring_pilot.trip_reports f join satco_monitoring_pilot.trips x on x.id=f.trip_id left join satco_monitoring_pilot.driver_profiles d on d.user_id=f.driver_id
       where (x.departure_at at time zone 'Asia/Manila')::date between date_from and date_to) q),'[]'),
     'tripCount',(select count(*) from satco_monitoring_pilot.trips x where (x.departure_at at time zone 'Asia/Manila')::date between date_from and date_to),
     'passengerCount',(select count(*) from satco_monitoring_pilot.seat_records s join satco_monitoring_pilot.trips x on x.id=s.trip_id where s.boarded_at is not null and (x.departure_at at time zone 'Asia/Manila')::date between date_from and date_to));
 end if;
 -- Trip-level gate for every trip operation.
 select * into t from satco_monitoring_pilot.trips where id=p_trip for update;
 if not found or (r='driver' and t.assigned_driver is distinct from u) then raise exception 'Trip unavailable or unassigned' using errcode='42501';end if;
 if p_action='report_get' then
   select * into report from satco_monitoring_pilot.trip_reports f where f.trip_id=p_trip;
   return jsonb_build_object('report',case when found then to_jsonb(report) else null end,'tripState',t.state,
     'totalBoarded',(select count(*) from satco_monitoring_pilot.seat_records where trip_id=p_trip and boarded_at is not null));
 elsif p_action='checkpoint' then
   if t.state<>'in_progress' then raise exception 'Start trip first';end if;
   if jsonb_typeof(p_payload->'photos') is distinct from 'array' then raise exception 'At least one photo required';end if;
   select array_agg(x order by ord) into paths from jsonb_array_elements_text(p_payload->'photos') with ordinality a(x,ord);
   if cardinality(paths) is null or cardinality(paths)<1 or cardinality(paths)>4 or cardinality(paths)<>(select count(distinct x) from unnest(paths) x) then raise exception 'Provide one to four distinct photos';end if;
   foreach p in array paths loop
     if p is null or split_part(p,'/',1)<>p_trip::text or split_part(p,'/',2)<>u::text
     or not exists(select 1 from storage.objects o where o.bucket_id='satco-monitoring-pilot-proof' and o.name=p)
     or exists(select 1 from satco_monitoring_pilot.proof_reviews v where p=any(v.photo_paths))
     or exists(select 1 from satco_monitoring_pilot.events e where e.photo_path=p)
     then raise exception 'Upload unique authorized sample photos first';end if;
   end loop;
   res:=satco_monitoring_pilot.action('checkpoint',p_trip,jsonb_build_object('photo',paths[1],'location',p_payload->>'location','remarks',p_payload->>'remarks'));
   select id into v_event_id from satco_monitoring_pilot.events where photo_path=paths[1] and trip_id=p_trip and event_type='checkpoint';
   insert into satco_monitoring_pilot.proof_reviews(event_id,photo_paths) values(v_event_id,paths);
   return jsonb_build_object('ok',true,'photoCount',cardinality(paths)); -- Never return verification data to driver.
 elsif p_action='verification_list' then
   return jsonb_build_object('verifications',coalesce((select jsonb_agg(jsonb_build_object('eventId',e.id,'location',e.details->>'location','createdAt',e.created_at,'reportedCount',(e.details->>'onBoard')::int,'photos',coalesce(v.photo_paths,array[e.photo_path]),'manualCount',v.manual_count,'note',v.review_note,'reviewedAt',v.reviewed_at,'aiCount',v.ai_count,'aiStatus',coalesce(v.ai_status,'disabled')) order by e.created_at desc) from satco_monitoring_pilot.events e left join satco_monitoring_pilot.proof_reviews v on v.event_id=e.id where e.trip_id=p_trip and e.event_type='checkpoint'),'[]'));
 elsif p_action='verify_count' then
   select * into ev from satco_monitoring_pilot.events where id=(p_payload->>'eventId')::uuid and trip_id=p_trip and event_type='checkpoint';
   if not found then raise exception 'Unknown checkpoint';end if;
   count_value:=(p_payload->>'count')::int;note:=btrim(coalesce(p_payload->>'note',''));
   if count_value is null or count_value<0 or count_value>30 or length(note)>500 then raise exception 'Enter a verified count between 0 and 30';end if;
   if count_value is distinct from (ev.details->>'onBoard')::int and note='' then raise exception 'Enter a review note when counts differ';end if;
   insert into satco_monitoring_pilot.proof_reviews(event_id,photo_paths,manual_count,review_note,reviewed_by,reviewed_at) values(ev.id,array[ev.photo_path],count_value,note,u,now())
   on conflict(event_id) do update set manual_count=excluded.manual_count,review_note=excluded.review_note,reviewed_by=excluded.reviewed_by,reviewed_at=excluded.reviewed_at;
   insert into satco_monitoring_pilot.management_audit(action,actor,trip_id,details) values('verify_count',u,p_trip,jsonb_build_object('eventId',ev.id,'count',count_value,'note',note));
   return jsonb_build_object('ok',true);
 elsif p_action='report_submit' then
   if t.state<>'completed' then raise exception 'Complete the trip before submitting remittance';end if;
   if t.assigned_driver is null then raise exception 'No assigned driver';end if;
   select * into report from satco_monitoring_pilot.trip_reports where trip_id=p_trip for update;
   if found and report.status in ('approved','submitted') then raise exception 'Report locked; administrator must return it for correction';end if;
   cash_value:=round((p_payload->>'cash')::numeric,2);gcash_value:=round((p_payload->>'gcash')::numeric,2);remit_value:=round((p_payload->>'remitted')::numeric,2);
   if cash_value is null or gcash_value is null or remit_value is null or cash_value<0 or gcash_value<0 or remit_value<0 or greatest(cash_value,gcash_value,remit_value)>1000000 then raise exception 'Enter valid cash, GCash and remittance amounts';end if;
   if jsonb_typeof(p_payload->'fuel') is distinct from 'array' or jsonb_typeof(p_payload->'expenses') is distinct from 'array' or jsonb_array_length(p_payload->'fuel')>12 or jsonb_array_length(p_payload->'expenses')>12 then raise exception 'Invalid expense lines';end if;
   for line in select value from jsonb_array_elements(p_payload->'fuel') loop
     liters:=round((line->>'liters')::numeric,3);unit_cost:=round((line->>'unitCost')::numeric,2);description:=btrim(coalesce(line->>'supplier',''));
     if liters is null or unit_cost is null or liters<=0 or unit_cost<=0 or liters>500 or unit_cost>500 or length(description)>120 or jsonb_typeof(line->'fromCash') is distinct from 'boolean' then raise exception 'Each fuel line requires valid liters and unit cost';end if;
     amount:=round(liters*unit_cost,2);pay_from_cash:=(line->>'fromCash')::boolean;
     sum_liters:=sum_liters+liters;sum_fuel:=sum_fuel+amount;
     if pay_from_cash then sum_cash_expense:=sum_cash_expense+amount;end if;
     fuel_lines:=fuel_lines||jsonb_build_array(jsonb_build_object('liters',liters,'unitCost',unit_cost,'amount',amount,'supplier',description,'fromCash',pay_from_cash));
   end loop;
   for line in select value from jsonb_array_elements(p_payload->'expenses') loop
     amount:=round((line->>'amount')::numeric,2);description:=btrim(coalesce(line->>'description',''));
     if amount is null or amount<=0 or amount>100000 or description='' or length(description)>120 or jsonb_typeof(line->'fromCash') is distinct from 'boolean' then raise exception 'Each expense line requires description and amount';end if;
     pay_from_cash:=(line->>'fromCash')::boolean;sum_other:=sum_other+amount;
     if pay_from_cash then sum_cash_expense:=sum_cash_expense+amount;end if;
     expense_lines:=expense_lines||jsonb_build_array(jsonb_build_object('description',description,'amount',amount,'fromCash',pay_from_cash));
   end loop;
   expected_value:=cash_value-sum_cash_expense;
   if expected_value<0 then raise exception 'Cash-paid expenses exceed cash collections; record separate management funding instead';end if;
   note:=btrim(coalesce(p_payload->>'remarks',''));if length(note)>1000 then raise exception 'Remarks too long';end if;
   p:=nullif(p_payload->>'proof','');
   if p is not null and (split_part(p,'/',1)<>p_trip::text or split_part(p,'/',2)<>u::text or not exists(select 1 from storage.objects o where o.bucket_id='satco-monitoring-pilot-proof' and o.name=p)) then raise exception 'Upload authorized remittance proof';end if;
   select count(*) into boarded from satco_monitoring_pilot.seat_records where trip_id=p_trip and boarded_at is not null;
   insert into satco_monitoring_pilot.trip_reports(trip_id,driver_id,submitted_by,cash,gcash,remitted,fuel,expenses,fuel_liters,fuel_total,other_total,cash_expenses,expected_cash,variance,total_boarded,proof_path,remarks)
   values(p_trip,t.assigned_driver,u,cash_value,gcash_value,remit_value,fuel_lines,expense_lines,sum_liters,sum_fuel,sum_other,sum_cash_expense,expected_value,remit_value-expected_value,boarded,p,note)
   on conflict(trip_id) do update set submitted_by=u,cash=excluded.cash,gcash=excluded.gcash,remitted=excluded.remitted,fuel=excluded.fuel,expenses=excluded.expenses,fuel_liters=excluded.fuel_liters,fuel_total=excluded.fuel_total,other_total=excluded.other_total,cash_expenses=excluded.cash_expenses,expected_cash=excluded.expected_cash,variance=excluded.variance,total_boarded=excluded.total_boarded,proof_path=coalesce(excluded.proof_path,satco_monitoring_pilot.trip_reports.proof_path),remarks=excluded.remarks,status='submitted',review_note='',reviewed_by=null,reviewed_at=null,updated_at=now();
   insert into satco_monitoring_pilot.management_audit(action,actor,trip_id,details) values('report_submit',u,p_trip,jsonb_build_object('cash',cash_value,'gcash',gcash_value,'remitted',remit_value,'expectedCash',expected_value,'fuel',fuel_lines,'expenses',expense_lines,'remarks',note,'proof',p));
   return jsonb_build_object('ok',true,'expectedCash',expected_value,'variance',remit_value-expected_value);
 elsif p_action='report_review' then
   select * into report from satco_monitoring_pilot.trip_reports where trip_id=p_trip for update;
   if not found then raise exception 'No submitted report';end if;
   description:=p_payload->>'decision';note:=btrim(coalesce(p_payload->>'note',''));
   if description not in ('approved','returned') or length(note)>1000 or (description='returned' and note='') or (description='approved' and report.variance<>0 and note='') then raise exception 'Enter a valid decision and justification for corrections or variances';end if;
   if report.status<>'submitted' and not(report.status='approved' and description='returned') then raise exception 'No submitted report to review';end if;
   update satco_monitoring_pilot.trip_reports set status=description,review_note=note,reviewed_by=u,reviewed_at=now(),updated_at=now() where trip_id=p_trip;
   insert into satco_monitoring_pilot.management_audit(action,actor,trip_id,details) values('report_review',u,p_trip,jsonb_build_object('decision',description,'note',note));
   return jsonb_build_object('ok',true);
 end if;
 raise exception 'Unknown management action';
end $$;
revoke all on function satco_monitoring_pilot.management(text,uuid,jsonb) from public,anon,authenticated;
grant execute on function satco_monitoring_pilot.management(text,uuid,jsonb) to authenticated;
create function public.satco_monitoring_pilot_management(p_action text,p_trip uuid default null,p_payload jsonb default '{}'::jsonb)
returns jsonb language sql security invoker set search_path='' as $$select satco_monitoring_pilot.management(p_action,p_trip,p_payload)$$;
revoke all on function public.satco_monitoring_pilot_management(text,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.satco_monitoring_pilot_management(text,uuid,jsonb) to authenticated;
commit;
