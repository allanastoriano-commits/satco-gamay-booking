create table public.satco_special_requests (
  request_code text primary key check (request_code ~ '^ST-[0-9A-F]{24}$'),
  customer_name text not null check (char_length(btrim(customer_name)) between 1 and 120),
  contact_no text not null check (char_length(contact_no) between 7 and 24 and contact_no ~ '^\+?[0-9][0-9 ()-]+$' and char_length(regexp_replace(contact_no,'[^0-9]','','g')) >= 7),
  trip_date date not null,
  departure_time time not null,
  pickup_point text not null check (char_length(btrim(pickup_point)) between 1 and 200),
  destination text not null check (char_length(btrim(destination)) between 1 and 200),
  passenger_count smallint not null check (passenger_count between 1 and 14),
  van_no text not null check (van_no = 'LAU 5140'),
  return_date date,
  return_time time,
  payment_preference text not null default '' check (payment_preference in ('','Payment Upon Boarding','GCASH')),
  notes text not null default '' check (char_length(notes) <= 1000),
  status text not null default 'Pending' check (status in ('Pending','Confirmed','Declined','Completed','Cancelled')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((return_date is null and return_time is null) or
         (return_date is not null and return_time is not null and return_date + return_time > trip_date + departure_time))
);
alter table public.satco_special_requests enable row level security;
revoke all on public.satco_special_requests from public, anon, authenticated;
grant insert (request_code,customer_name,contact_no,trip_date,departure_time,pickup_point,destination,passenger_count,van_no,return_date,return_time,payment_preference,notes)
  on public.satco_special_requests to anon, authenticated;
grant select, update (status) on public.satco_special_requests to authenticated;
create policy "Public can submit pending special trip requests" on public.satco_special_requests
  for insert to anon, authenticated
  with check (status='Pending' and trip_date + departure_time >= timezone('Asia/Manila',now()) - interval '5 minutes');
create policy "SATCO admins can read special trip requests" on public.satco_special_requests
  for select to authenticated
  using ((select public.is_satco_admin()));
create policy "SATCO admins can update special trip requests" on public.satco_special_requests
  for update to authenticated
  using ((select public.is_satco_admin()))
  with check ((select public.is_satco_admin()));
create index satco_special_requests_status_created_idx on public.satco_special_requests(status,created_at desc);
create function public.satco_special_request_update_status() returns trigger
language plpgsql set search_path='' as $$
begin
  if new.status is distinct from old.status then
    if not ((old.status='Pending' and new.status in ('Confirmed','Declined','Cancelled')) or
            (old.status='Confirmed' and new.status in ('Completed','Cancelled'))) then
      raise exception 'Invalid special trip status transition';
    end if;
    new.updated_at := now();
  end if;
  return new;
end;
$$;
revoke all on function public.satco_special_request_update_status() from public, anon, authenticated;
create trigger satco_special_request_status_change before update of status on public.satco_special_requests
  for each row execute function public.satco_special_request_update_status();
