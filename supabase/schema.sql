-- The Method Calendar: database setup.
-- Paste this whole file into Supabase > SQL Editor > New query, then click Run.
-- Safe to run more than once.

create extension if not exists pgcrypto;

-- ---------- Tables ----------
create table if not exists trainers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  full_name text,
  color text not null default '#b5583a',
  hours jsonb not null default '{"0":null,"1":[5,21],"2":[5,21],"3":[5,21],"4":[5,21],"5":[5,21],"6":[7,12]}',
  active boolean not null default true,
  created_at timestamptz default now()
);

-- One row per login. role: 'pending' until an admin approves it.
create table if not exists profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text,
  display_name text,
  role text not null default 'pending' check (role in ('pending','trainer','admin')),
  trainer_id uuid references trainers(id) on delete set null,
  created_at timestamptz default now()
);

create table if not exists clients (
  id uuid primary key default gen_random_uuid(),
  first_name text not null,
  last_name text not null default '',
  trainer_id uuid references trainers(id) on delete set null,
  active boolean not null default true,
  prior_sessions int not null default 0,   -- sessions before this app started
  member_since date,
  birthday text,                            -- 'MM-DD'
  sessions_left text,
  session_type text not null default 'Single session',
  created_at timestamptz default now()
);

create table if not exists sessions (
  id uuid primary key default gen_random_uuid(),
  date date not null,
  hour numeric(4,2) not null check (hour between 0 and 23.75 and hour*4 = trunc(hour*4)),  -- 7.25 = 7:15
  client_id uuid not null references clients(id) on delete cascade,
  trainer_id uuid not null references trainers(id) on delete cascade,
  type text not null default 'Single session',
  created_by uuid references auth.users(id) default auth.uid(),
  created_at timestamptz default now()
);
create index if not exists sessions_date on sessions(date);
create index if not exists sessions_client on sessions(client_id);

create table if not exists checkins (
  week_start date not null,
  client_id uuid not null references clients(id) on delete cascade,
  status text not null check (status in ('away','inactive')),
  set_by uuid references auth.users(id) default auth.uid(),
  primary key (week_start, client_id)
);

create table if not exists settings (
  key text primary key,
  value jsonb
);
insert into settings(key,value) values ('tv_names','"first"') on conflict do nothing;

-- ---------- Helpers ----------
create or replace function is_admin() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id=auth.uid() and role='admin') $$;

create or replace function my_trainer() returns uuid language sql stable security definer set search_path=public as
$$ select trainer_id from profiles where id=auth.uid() and role in ('trainer','admin') $$;

-- New sign-ups get a 'pending' profile. The very first account becomes admin.
create or replace function handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin
  insert into profiles(id,email,display_name,role)
  values (new.id,new.email,coalesce(new.raw_user_meta_data->>'display_name',split_part(new.email,'@',1)),
          case when not exists(select 1 from profiles where role='admin') then 'admin' else 'pending' end);
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();

-- ---------- Row level security ----------
alter table trainers enable row level security;
alter table profiles enable row level security;
alter table clients enable row level security;
alter table sessions enable row level security;
alter table checkins enable row level security;
alter table settings enable row level security;

drop policy if exists tr_read on trainers;   create policy tr_read on trainers for select to authenticated using (true);
drop policy if exists tr_admin on trainers;  create policy tr_admin on trainers for all to authenticated using (is_admin()) with check (is_admin());
drop policy if exists tr_own_hours on trainers; create policy tr_own_hours on trainers for update to authenticated using (id=my_trainer()) with check (id=my_trainer());

drop policy if exists pr_self on profiles;   create policy pr_self on profiles for select to authenticated using (id=auth.uid() or is_admin());
drop policy if exists pr_admin on profiles;  create policy pr_admin on profiles for update to authenticated using (is_admin()) with check (is_admin());

-- Trainers see only their own clients. Admins see everyone.
drop policy if exists cl_read on clients;    create policy cl_read on clients for select to authenticated using (is_admin() or trainer_id=my_trainer());
drop policy if exists cl_admin on clients;   create policy cl_admin on clients for all to authenticated using (is_admin()) with check (is_admin());

-- Trainers see and change only sessions they run.
drop policy if exists se_read on sessions;   create policy se_read on sessions for select to authenticated using (is_admin() or trainer_id=my_trainer());
drop policy if exists se_ins on sessions;    create policy se_ins on sessions for insert to authenticated with check (is_admin() or trainer_id=my_trainer());
drop policy if exists se_upd on sessions;    create policy se_upd on sessions for update to authenticated using (is_admin() or trainer_id=my_trainer()) with check (is_admin() or trainer_id=my_trainer());
drop policy if exists se_del on sessions;    create policy se_del on sessions for delete to authenticated using (is_admin() or trainer_id=my_trainer());

drop policy if exists ck_rw on checkins;     create policy ck_rw on checkins for all to authenticated
  using (is_admin() or client_id in (select id from clients where trainer_id=my_trainer()))
  with check (is_admin() or client_id in (select id from clients where trainer_id=my_trainer()));

drop policy if exists st_read on settings;   create policy st_read on settings for select to authenticated using (true);
drop policy if exists st_admin on settings;  create policy st_admin on settings for all to authenticated using (is_admin()) with check (is_admin());

-- A trainer marking a client inactive in the weekly check-in.
create or replace function checkin_inactive(cid uuid) returns void language plpgsql security definer set search_path=public as $$
begin
  if not (is_admin() or exists(select 1 from clients where id=cid and trainer_id=my_trainer())) then raise exception 'not allowed'; end if;
  update clients set active=false where id=cid;
end $$;

-- Covering for another trainer: search active clients by name (name only, nothing else).
create or replace function search_cover_clients(q text) returns table(id uuid, name text, trainer text)
language sql stable security definer set search_path=public as $$
  select c.id, c.first_name||' '||c.last_name, t.name from clients c left join trainers t on t.id=c.trainer_id
  where auth.uid() is not null and c.active and length(trim(q))>=2
    and (c.first_name||' '||c.last_name) ilike '%'||trim(q)||'%'
  order by 2 limit 15 $$;

-- Name of a client on a session this trainer runs (covering), so their calendar can show it.
create or replace function session_client_names(ids uuid[]) returns table(id uuid, name text, trainer_id uuid)
language sql stable security definer set search_path=public as $$
  select c.id, c.first_name||' '||c.last_name, c.trainer_id from clients c
  where c.id = any(ids) and exists(select 1 from sessions s where s.client_id=c.id and (is_admin() or s.trainer_id=my_trainer())) $$;

-- Gym TV: public, no login. Returns FIRST NAMES ONLY plus what the badges need.
create or replace function tv_board(day date) returns jsonb language sql stable security definer set search_path=public as $$
  with s as (
    select se.date, se.hour, se.trainer_id, se.client_id from sessions se where se.date between day and day+1
  ), lifetime as (
    select c.id, c.prior_sessions + (select count(*) from sessions x where x.client_id=c.id and x.date<=day+1) as total from clients c
    where c.id in (select client_id from s)
  )
  select jsonb_build_object(
    'tv_names',(select value from settings where key='tv_names'),
    'trainers',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'color',color)),'[]') from trainers),
    'sessions',(select coalesce(jsonb_agg(jsonb_build_object(
        'date',s.date,'hour',s.hour,'trainer',s.trainer_id,
        'name',case (select value#>>'{}' from settings where key='tv_names') when 'none' then '' when 'full' then c.first_name||' '||c.last_name else c.first_name end,
        'n',c.prior_sessions+(select count(*) from sessions x where x.client_id=c.id and (x.date<s.date or (x.date=s.date and x.hour<=s.hour))),
        'bday',c.birthday,'since',c.member_since,
        'weeks',(select array_agg(distinct (x.date - ((extract(dow from x.date)::int+1)%7))) from sessions x where x.client_id=c.id and x.date>day-120 and x.date<=s.date)
      ) order by s.date,s.hour),'[]') from s join clients c on c.id=s.client_id),
    'month_total',(select count(*) from sessions where date_trunc('month',date)=date_trunc('month',day) and date<=day)
  ) $$;
grant execute on function tv_board(date) to anon, authenticated;

-- Method Mascots: each client can have a pet (name, kind, small face photo) for the TV.
alter table clients add column if not exists pet_name text;
alter table clients add column if not exists pet_type text;
alter table clients add column if not exists pet_photo text check (pet_photo is null or (pet_photo like 'data:image/%' and length(pet_photo) < 400000));

-- Gym TV pets: public, no login. Only pets of clients booked today/tomorrow, with the owner's first name.
create or replace function tv_pets(day date) returns jsonb language sql stable security definer set search_path=public as $$
  select coalesce(jsonb_agg(jsonb_build_object('date',s.date,'hour',s.hour,'trainer',s.trainer_id,'pet',c.pet_name,'type',c.pet_type,
    'owner',case (select value#>>'{}' from settings where key='tv_names') when 'full' then c.first_name||' '||c.last_name else c.first_name end,
    'photo',c.pet_photo)),'[]')
  from sessions s join clients c on c.id=s.client_id
  where s.date between day and day+1 and c.pet_name is not null and c.pet_photo is not null
    and coalesce((select value#>>'{}' from settings where key='tv_names'),'first')<>'none' $$;
grant execute on function tv_pets(date) to anon, authenticated;
revoke execute on function checkin_inactive(uuid) from anon;
revoke execute on function search_cover_clients(text) from anon;
revoke execute on function session_client_names(uuid[]) from anon;

-- Lifetime session count per client the viewer can see (prior + sessions up to today).
create or replace function client_totals() returns table(id uuid, total int)
language sql stable security definer set search_path=public as $$
  select c.id, (c.prior_sessions + (select count(*) from sessions x where x.client_id=c.id and x.date<=current_date))::int
  from clients c where is_admin() or c.trainer_id=my_trainer() $$;
revoke execute on function client_totals() from anon;

-- Trainers can set the pet (name, kind, photo) on their own clients; admins on any client. Nothing else on the client changes.
create or replace function set_client_pet(cid uuid, pname text, ptype text, pphoto text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null or not exists (select 1 from clients where id=cid and (is_admin() or trainer_id=my_trainer())) then
    raise exception 'You can only change pets for your own clients';
  end if;
  pname:=nullif(trim(pname),'');
  if pname is not null and pphoto is null then raise exception 'Add both the pet''s name and a photo'; end if;
  update clients set pet_name=pname, pet_type=case when pname is null then null else nullif(trim(ptype),'') end,
    pet_photo=case when pname is null then null else pphoto end where id=cid;
end $$;
revoke execute on function set_client_pet(uuid,text,text,text) from public, anon;
grant execute on function set_client_pet(uuid,text,text,text) to authenticated;

-- Let sessions start every 15 minutes (7:15 is stored as 7.25, 7:30 as 7.5, 7:45 as 7.75).
alter table sessions alter column hour type numeric(4,2) using hour::numeric;
alter table sessions drop constraint if exists sessions_hour_quarter;
alter table sessions add constraint sessions_hour_quarter check (hour*4 = trunc(hour*4));
-- December changes from Wyatt: Trainer's Pet, the "Everyone" calendar for trainers,
-- and letting trainers move their own clients between Active and Inactive.
-- Safe to run more than once.

-- Trainer's Pet: each trainer can have one pet (name, kind, small face photo) for the gym TV.
alter table trainers add column if not exists pet_name text;
alter table trainers add column if not exists pet_type text;
alter table trainers add column if not exists pet_photo text;
alter table trainers drop constraint if exists trainers_pet_photo_check;
alter table trainers add constraint trainers_pet_photo_check check (pet_photo is null or (pet_photo like 'data:image/%' and length(pet_photo) < 400000));

-- A trainer sets their own pet; an admin can set any trainer's pet. Nothing else on the trainer changes.
create or replace function set_trainer_pet(tid uuid, pname text, ptype text, pphoto text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null or not (is_admin() or tid=my_trainer()) then
    raise exception 'You can only change your own Trainer''s Pet';
  end if;
  pname:=nullif(trim(pname),'');
  if pname is not null and pphoto is null then raise exception 'Add both the pet''s name and a photo'; end if;
  update trainers set pet_name=pname, pet_type=case when pname is null then null else nullif(trim(ptype),'') end,
    pet_photo=case when pname is null then null else pphoto end where id=tid;
end $$;
revoke execute on function set_trainer_pet(uuid,text,text,text) from public, anon;
grant execute on function set_trainer_pet(uuid,text,text,text) to authenticated;

-- Gym TV: public, no login. Pets of trainers who have sessions today or tomorrow.
create or replace function tv_trainer_pets(day date) returns jsonb language sql stable security definer set search_path=public as $$
  select coalesce(jsonb_agg(jsonb_build_object('trainer',t.id,'pet',t.pet_name,'type',t.pet_type,'photo',t.pet_photo)),'[]')
  from trainers t
  where t.pet_name is not null and t.pet_photo is not null
    and exists(select 1 from sessions s where s.trainer_id=t.id and s.date between day and day+1) $$;
grant execute on function tv_trainer_pets(date) to anon, authenticated;

-- "Everyone" calendar: any signed-in trainer can see every trainer's sessions (client name, time, type).
-- They still can only change their own sessions.
create or replace function all_sessions(dfrom date, dto date) returns table(id uuid, date date, hour numeric, trainer_id uuid, type text, client_id uuid, client_name text, client_trainer uuid)
language sql stable security definer set search_path=public as $$
  select s.id, s.date, s.hour, s.trainer_id, s.type, s.client_id, trim(c.first_name||' '||c.last_name), c.trainer_id
  from sessions s join clients c on c.id=s.client_id
  where (my_trainer() is not null or is_admin())
    and s.date between dfrom and dto
  order by s.date, s.hour $$;
revoke execute on function all_sessions(date,date) from public, anon;
grant execute on function all_sessions(date,date) to authenticated;

-- Trainers can move their own clients between Active and Inactive (admins: any client).
create or replace function set_client_active(cid uuid, on_roster boolean) returns void
language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null or not exists (select 1 from clients where id=cid and (is_admin() or trainer_id=my_trainer())) then
    raise exception 'You can only change your own clients';
  end if;
  update clients set active=on_roster where id=cid;
end $$;
revoke execute on function set_client_active(uuid,boolean) from public, anon;
grant execute on function set_client_active(uuid,boolean) to authenticated;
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

-- Consults: a trainer can book an hour as a "Consult" without picking a client.
-- Consults show on the calendar and the gym TV but never count as sessions
-- (not in client totals, clubs, badges, the TV leaderboard, or payroll session counts).
-- Safe to run more than once.

-- A session may now have no client, but only when it is a Consult.
alter table sessions alter column client_id drop not null;
alter table sessions drop constraint if exists sessions_client_or_consult;
alter table sessions add constraint sessions_client_or_consult check (client_id is not null or type = 'Consult');

-- Gym TV: consults come through with an empty name and consult=true. Month total skips them.
create or replace function tv_board(day date) returns jsonb language sql stable security definer set search_path=public as $$
  with s as (
    select se.date, se.hour, se.trainer_id, se.client_id, se.type from sessions se where se.date between day and day+1
  )
  select jsonb_build_object(
    'tv_names',(select value from settings where key='tv_names'),
    'trainers',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'color',color)),'[]') from trainers),
    'sessions',(select coalesce(jsonb_agg(case when s.client_id is null then jsonb_build_object(
        'date',s.date,'hour',s.hour,'trainer',s.trainer_id,'name','','consult',true)
      else jsonb_build_object(
        'date',s.date,'hour',s.hour,'trainer',s.trainer_id,
        'name',case (select value#>>'{}' from settings where key='tv_names') when 'none' then '' when 'full' then c.first_name||' '||c.last_name else c.first_name end,
        'n',c.prior_sessions+(select count(*) from sessions x where x.client_id=c.id and (x.date<s.date or (x.date=s.date and x.hour<=s.hour))),
        'bday',c.birthday,'since',c.member_since,
        'weeks',(select array_agg(distinct (x.date - ((extract(dow from x.date)::int+1)%7))) from sessions x where x.client_id=c.id and x.date>day-120 and x.date<=s.date)
      ) end order by s.date,s.hour),'[]') from s left join clients c on c.id=s.client_id),
    'month_total',(select count(*) from sessions where client_id is not null and date_trunc('month',date)=date_trunc('month',day) and date<=day)
  ) $$;
grant execute on function tv_board(date) to anon, authenticated;

-- "Everyone" calendar: include consults (no client name).
create or replace function all_sessions(dfrom date, dto date) returns table(id uuid, date date, hour numeric, trainer_id uuid, type text, client_id uuid, client_name text, client_trainer uuid)
language sql stable security definer set search_path=public as $$
  select s.id, s.date, s.hour, s.trainer_id, s.type, s.client_id, trim(c.first_name||' '||c.last_name), c.trainer_id
  from sessions s left join clients c on c.id=s.client_id
  where (my_trainer() is not null or is_admin())
    and s.date between dfrom and dto
  order by s.date, s.hour $$;
revoke execute on function all_sessions(date,date) from public, anon;
grant execute on function all_sessions(date,date) to authenticated;
