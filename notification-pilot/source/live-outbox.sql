-- SATCO notifications: private event outbox, per-device delivery, and disabled live capture until verified.
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;
create schema satco_notify_private;
revoke all on schema satco_notify_private from public,anon,authenticated;
revoke all on table net.http_request_queue from public,anon,authenticated;
create table public.satco_notify_live_config (
 id integer primary key check(id=1), enabled boolean not null default false, token_hash text not null check(length(token_hash)=64)
);
create table public.satco_notify_live_events (
 id uuid primary key default gen_random_uuid(),
 event_key text not null unique,
 kind text not null check(kind in ('booking','inquiry','cancellation')),
 seat_count integer not null default 0 check(seat_count>=0),
 test boolean not null default false,
 created_at timestamptz not null default now(),
 expanded_at timestamptz
);
create index satco_notify_live_events_pending_idx on public.satco_notify_live_events(created_at) where expanded_at is null;
create table public.satco_notify_live_deliveries (
 id uuid primary key default gen_random_uuid(),
 event_id uuid not null references public.satco_notify_live_events(id) on delete cascade,
 endpoint text not null,
 user_id uuid not null,
 state text not null default 'pending' check(state in ('pending','sending','accepted','failed','skipped')),
 attempts integer not null default 0 check(attempts between 0 and 4),
 available_at timestamptz not null default now(),
 claim_token uuid,
 lease_until timestamptz,
 finished_at timestamptz,
 unique(event_id,endpoint)
);
create index satco_notify_live_deliveries_pending_idx on public.satco_notify_live_deliveries(available_at) where state in ('pending','sending');
alter table public.satco_notify_live_config enable row level security;
alter table public.satco_notify_live_events enable row level security;
alter table public.satco_notify_live_deliveries enable row level security;
revoke all on public.satco_notify_live_config,public.satco_notify_live_events,public.satco_notify_live_deliveries from public,anon,authenticated;
grant select on public.satco_notify_live_config to service_role;
grant select,insert,update,delete on public.satco_notify_live_events,public.satco_notify_live_deliveries to service_role;
do $$
declare t text:=encode(extensions.gen_random_bytes(32),'hex');
begin
 perform vault.create_secret(t,'satco-notify-dispatch-token','SATCO notification worker only');
 insert into public.satco_notify_live_config(id,enabled,token_hash) values(1,false,encode(extensions.digest(t,'sha256'),'hex'));
end $$;
-- The trigger functions are non-exposed and non-callable by frontend roles. 
-- An anonymous passenger can legitimately book through the existing RPCs, so no admin UID is required to queue an event.
create function satco_notify_private.booking_event() returns trigger
language plpgsql security definer set search_path='' as $$
declare k text; g text;
begin
 if TG_TABLE_SCHEMA<>'public' or TG_TABLE_NAME<>'satco_bookings' then return new; end if;
 if not coalesce((select enabled from public.satco_notify_live_config where id=1),false) then return new; end if;
 if TG_OP='INSERT' then
   if new.status<>'Booked' then return new; end if;
   k:='booking';
 elsif TG_OP='UPDATE' then
   if new.status<>'Cancelled' or old.status='Cancelled' then return new; end if;
   k:='cancellation';
 else return new;
 end if;
 g:=coalesce(nullif(new.group_booking_code,''),new.id::text);
 insert into public.satco_notify_live_events(event_key,kind,seat_count)
 values(k||':'||pg_current_xact_id()::text||':'||md5(g),k,1)
 on conflict(event_key) do update set seat_count=public.satco_notify_live_events.seat_count+1;
 return new;
exception when others then
 raise warning 'SATCO notification queue insert failed (%); booking transaction is preserved',sqlstate;
 return new;
end $$;
create function satco_notify_private.inquiry_event() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if TG_TABLE_SCHEMA='public' and TG_TABLE_NAME='satco_chat_messages' and TG_OP='INSERT'
 and new.sender='PASSENGER' and coalesce((select enabled from public.satco_notify_live_config where id=1),false) then
  insert into public.satco_notify_live_events(event_key,kind) values('inquiry:'||new.id::text,'inquiry') on conflict(event_key) do nothing;
 end if;
 return new;
exception when others then
 raise warning 'SATCO notification queue insert failed (%); inquiry transaction is preserved',sqlstate;
 return new;
end $$;
revoke all on function satco_notify_private.booking_event(),satco_notify_private.inquiry_event() from public,anon,authenticated;
create trigger satco_notify_live_booking_event after insert or update of status on public.satco_bookings for each row execute function satco_notify_private.booking_event();
create trigger satco_notify_live_inquiry_event after insert on public.satco_chat_messages for each row execute function satco_notify_private.inquiry_event();

-- Atomic service-role-only claim with bounded retries; never expose subscription data to public clients.
create function public.satco_notify_live_claim(p_limit integer default 10)
returns table(delivery_id uuid,event_id uuid,kind text,seat_count integer,test boolean,endpoint text,user_id uuid,subscription jsonb,attempts integer,claim_token uuid)
language plpgsql security invoker set search_path='' as $$
begin
  with candidates as (
    select e.id from public.satco_notify_live_events e
    where e.expanded_at is null and (e.test or (select enabled from public.satco_notify_live_config where id=1))
    order by e.created_at limit 40 for update skip locked
  ), expanded as (
    update public.satco_notify_live_events e set expanded_at=now() from candidates c where e.id=c.id returning e.id
  )
  insert into public.satco_notify_live_deliveries(event_id,endpoint,user_id)
  select e.id,d.endpoint,d.user_id from expanded e cross join public.satco_notify_pilot_devices d
  join public.satco_admins a on a.user_id=d.user_id
  on conflict on constraint satco_notify_live_deliveries_event_id_endpoint_key do nothing;

  update public.satco_notify_live_deliveries d set state='failed',finished_at=now(),claim_token=null,lease_until=null
    where d.state='sending' and d.lease_until<=now() and d.attempts>=4;
  update public.satco_notify_live_deliveries d set state='skipped',finished_at=now(),claim_token=null,lease_until=null
    where (d.state='pending' or (d.state='sending' and d.lease_until<=now())) and not exists
    (select 1 from public.satco_notify_pilot_devices s join public.satco_admins a on a.user_id=s.user_id where s.endpoint=d.endpoint and s.user_id=d.user_id);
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

-- Calls are only sent when work exists, with a dedicated worker token (not a project service key).
create function satco_notify_private.dispatch() returns void
language plpgsql security invoker set search_path='' as $$
declare token text;
begin
 if not exists(
   select 1 from public.satco_notify_live_events e where e.expanded_at is null and (e.test or (select enabled from public.satco_notify_live_config where id=1))
   union all
   select 1 from public.satco_notify_live_deliveries d join public.satco_notify_live_events e on e.id=d.event_id
     where (e.test or (select enabled from public.satco_notify_live_config where id=1))
       and ((d.state='pending' and d.available_at<=now()) or (d.state='sending' and d.lease_until<=now()))
 ) then return; end if;
 select decrypted_secret into token from vault.decrypted_secrets where name='satco-notify-dispatch-token';
 if token is null then raise exception 'SATCO dispatch token missing'; end if;
 perform net.http_post(url:='https://jzujywhmvwknzzjpcofo.supabase.co/functions/v1/satco-notification-worker',
 headers:=jsonb_build_object('Content-Type','application/json','x-satco-notify-token',token),body:='{}'::jsonb,timeout_milliseconds:=30000);
end $$;
revoke all on function satco_notify_private.dispatch() from public,anon,authenticated;
