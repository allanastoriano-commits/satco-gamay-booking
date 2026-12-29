alter table public.satco_notify_pilot_devices add column live_enabled boolean not null default false;
create or replace function public.satco_notify_live_claim(p_limit integer default 10)
returns table(delivery_id uuid,event_id uuid,kind text,seat_count integer,test boolean,endpoint text,user_id uuid,subscription jsonb,attempts integer,claim_token uuid)
language plpgsql security invoker set search_path='' as $$
begin
  with candidates as (
    select e.id from public.satco_notify_live_events e
    where e.expanded_at is null and (e.test or (select enabled from public.satco_notify_live_config where id=1))
    order by e.created_at limit 40 for update skip locked
  ), expanded as (
    update public.satco_notify_live_events e set expanded_at=now() from candidates c where e.id=c.id returning e.id,e.test
  )
  insert into public.satco_notify_live_deliveries(event_id,endpoint,user_id)
  select e.id,d.endpoint,d.user_id from expanded e cross join public.satco_notify_pilot_devices d
  join public.satco_admins a on a.user_id=d.user_id
  where e.test or d.live_enabled
  on conflict on constraint satco_notify_live_deliveries_event_id_endpoint_key do nothing;

  update public.satco_notify_live_deliveries d set state='failed',finished_at=now(),claim_token=null,lease_until=null
    where d.state='sending' and d.lease_until<=now() and d.attempts>=4;
  update public.satco_notify_live_deliveries d set state='skipped',finished_at=now(),claim_token=null,lease_until=null
    where (d.state='pending' or (d.state='sending' and d.lease_until<=now())) and not exists
    (select 1 from public.satco_notify_pilot_devices s join public.satco_admins a on a.user_id=s.user_id where s.endpoint=d.endpoint and s.user_id=d.user_id and (s.live_enabled or (select e.test from public.satco_notify_live_events e where e.id=d.event_id)));
  return query
  with candidates as (
    select d.id from public.satco_notify_live_deliveries d
    join public.satco_notify_live_events e on e.id=d.event_id
    where d.attempts<4 and (e.test or (select enabled from public.satco_notify_live_config where id=1))
      and ((d.state='pending' and d.available_at<=now()) or (d.state='sending' and d.lease_until<=now()))
    order by e.created_at,d.id limit least(20,greatest(1,p_limit)) for update of d skip locked
  ), claimed as (
    update public.satco_notify_live_deliveries d set state='sending',attempts=d.attempts+1,lease_until=now()+interval '2 minutes',claim_token=gen_random_uuid()
    from candidates c where d.id=c.id returning d.*
  )
  select c.id,c.event_id,e.kind,e.seat_count,e.test,c.endpoint,c.user_id,s.subscription,c.attempts,c.claim_token
  from claimed c join public.satco_notify_live_events e on e.id=c.event_id
  left join public.satco_notify_pilot_devices s on s.endpoint=c.endpoint and s.user_id=c.user_id;
end $$;
revoke all on function public.satco_notify_live_claim(integer) from public,anon,authenticated;
grant execute on function public.satco_notify_live_claim(integer) to service_role;

