-- Standalone SATCO notification pilot. Does not modify live reservation or inquiry tables.
create table public.satco_notify_pilot_keys (
  id integer primary key check (id=1),
  public_key text not null,
  private_key text not null
);
create table public.satco_notify_pilot_devices (
  endpoint text primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  subscription jsonb not null,
  updated_at timestamptz not null default now()
);
create index satco_notify_pilot_devices_user_idx on public.satco_notify_pilot_devices(user_id);
create table public.satco_notify_pilot_events (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('booking','inquiry','cancellation')),
  created_at timestamptz not null default now(),
  push_accepted integer not null default 0 check (push_accepted>=0)
);
create index satco_notify_pilot_events_user_idx on public.satco_notify_pilot_events(user_id,created_at desc);
alter table public.satco_notify_pilot_keys enable row level security;
alter table public.satco_notify_pilot_devices enable row level security;
alter table public.satco_notify_pilot_events enable row level security;
revoke all on public.satco_notify_pilot_keys,public.satco_notify_pilot_devices,public.satco_notify_pilot_events from public,anon,authenticated;
grant select,insert,update,delete on public.satco_notify_pilot_keys,public.satco_notify_pilot_devices,public.satco_notify_pilot_events to service_role;
