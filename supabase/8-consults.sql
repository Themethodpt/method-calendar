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
