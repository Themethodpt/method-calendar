-- Let sessions start every 15 minutes (7:15 is stored as 7.25, 7:30 as 7.5, 7:45 as 7.75).
alter table sessions alter column hour type numeric(4,2) using hour::numeric;
alter table sessions drop constraint if exists sessions_hour_quarter;
alter table sessions add constraint sessions_hour_quarter check (hour*4 = trunc(hour*4));
