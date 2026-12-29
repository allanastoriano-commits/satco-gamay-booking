-- One-time, short-lived dispatch capabilities. No long-lived credential is sent through pg_net.
create table public.satco_notify_live_tokens(
 token_hash text primary key check(length(token_hash)=64),
 expires_at timestamptz not null
);
alter table public.satco_notify_live_tokens enable row level security;
revoke all on public.satco_notify_live_tokens from public,anon,authenticated;
grant select,delete on public.satco_notify_live_tokens to service_role;
-- Invalidate the original worker token. The original encrypted value is no longer used.
update public.satco_notify_live_config set token_hash=encode(extensions.digest(extensions.gen_random_bytes(32),'sha256'),'hex') where id=1;
create or replace function satco_notify_private.dispatch() returns void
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
 delete from public.satco_notify_live_tokens where expires_at<=now();
 token:=encode(extensions.gen_random_bytes(32),'hex');
 insert into public.satco_notify_live_tokens(token_hash,expires_at) values(encode(extensions.digest(token,'sha256'),'hex'),now()+interval '2 minutes');
 perform net.http_post(url:='https://jzujywhmvwknzzjpcofo.supabase.co/functions/v1/satco-notification-worker',
 headers:=jsonb_build_object('Content-Type','application/json','x-satco-notify-token',token),body:='{}'::jsonb,timeout_milliseconds:=30000);
end $$;
revoke all on function satco_notify_private.dispatch() from public,anon,authenticated;
