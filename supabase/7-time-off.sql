-- Out of town: trainers enter the days they'll be away so admins can plan coverage.
-- Safe to run more than once.
create table if not exists time_off (
  id uuid primary key default gen_random_uuid(),
  trainer_id uuid not null references trainers(id) on delete cascade,
  start_date date not null,
  end_date date not null,
  note text,
  created_by uuid references auth.users(id) default auth.uid(),
  created_at timestamptz default now(),
  constraint time_off_order check (end_date >= start_date)
);
create index if not exists time_off_dates on time_off(end_date);
alter table time_off enable row level security;
-- Everyone signed in can see who is out (for the Everyone calendar); trainers add and remove only their own.
drop policy if exists to_read on time_off; create policy to_read on time_off for select to authenticated using (my_trainer() is not null or is_admin());
drop policy if exists to_ins on time_off;  create policy to_ins on time_off for insert to authenticated with check (is_admin() or trainer_id=my_trainer());
drop policy if exists to_upd on time_off;  create policy to_upd on time_off for update to authenticated using (is_admin() or trainer_id=my_trainer()) with check (is_admin() or trainer_id=my_trainer());
drop policy if exists to_del on time_off;  create policy to_del on time_off for delete to authenticated using (is_admin() or trainer_id=my_trainer());
