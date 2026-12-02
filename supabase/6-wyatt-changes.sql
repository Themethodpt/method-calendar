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
