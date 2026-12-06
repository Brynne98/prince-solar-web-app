-- SOLAR-790 step 4 part 2: the 14-day history check once minutes are kept 8 days. LOCAL database only,
-- at the newest migration; one transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/history-check-past-keep-tests.sql
-- One plant (2 inverters): every minute of its last 7 days in agg_minute, the days before only as
-- 5-minute rows (as agg_minute_rollup(8) leaves them), one slot missing 10 days back. Another plant
-- has only 5-minute rows. Raises (psql exits 3) when a check fails.
begin;
set client_min_messages = warning;

create temp table tz as select 'Africa/Johannesburg'::text as z,
  public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg') as d0;

-- an owner on a paid Home plan with one plant chosen and read (as history-check-timing.sql)
create function pg_temp.plant(p_vendor text) returns bigint language plpgsql as $$
declare u uuid := gen_random_uuid(); at timestamptz := now() - interval '1 day'; a uuid; l uuid := gen_random_uuid();
        p bigint := plants.plant_for('sunsynk', p_vendor); pr billing.prices;
begin
  insert into auth.users (id, email) values (u, 'timing' || p_vendor || '@state.test');
  insert into public.plant_config (plant_id) values (p) on conflict (plant_id) do nothing;
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', at) returning id into a;
  perform plants.link_login(a, 'sunsynk', 'timing' || p_vendor,
    jsonb_build_array(jsonb_build_object('id', p_vendor, 'name', 'Timing')), at, 'owner', l);
  update plants.logins set last_try = 'ok', last_try_at = now(), last_ok_at = now() where id = l;
  perform billing.set_chosen_plants(a, array[p], at);
  select * into pr from billing.prices where plan = 'home' and market = 'ZA' and interval = 'month' and offer is null and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor,
                                     status, started_at, billing_day, period_start, period_end)
  values (a, pr.id, 'home', 'ZAR', 'month', pr.amount_minor, pr.extra_place_minor, 'active', at,
          extract(day from at at time zone 'Africa/Johannesburg'), at, at + interval '1 month');
  update billing.accounts set trial_ends_at = least(trial_ends_at, at) where id = a and trial_started_at is not null;
  return p;
end $$;

create temp table pl as select pg_temp.plant('990790401') as p1, pg_temp.plant('990790402') as p2;
update history.days d set status = 'done', closed_at = now() from pl where d.plant in (pl.p1, pl.p2) and d.status = 'queued';
-- the other plant's import stopped: its first minute and "read before" come from its rows only
update history.imports i set status = 'stopped' from pl where i.plant = pl.p2;
set local session_replication_role = replica;
insert into private.inverters (sn, plant_id) select pl.p1 || x.s, pl.p1 from pl cross join (values ('a'), ('b')) x(s);
insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s, pv_wh, load_wh)
select pl.p1, t, pl.p1 || x.s, 300, 300, 0, 0, 10, 10
  from pl cross join (values ('a'), ('b')) x(s)
  cross join generate_series((select d0 from tz) - 14 * 86400, extract(epoch from now())::bigint - 300, 300) t;
insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts)
select pl.p1, pl.p1 || x.s, (select d0 from tz) - 14 * 86400, (extract(epoch from now())::bigint / 300) * 300
  from pl cross join (values ('a'), ('b')) x(s);
-- the last 7 days as minutes, the 7 days before as 5-minute rows, one slot 10 days back missing
insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
select pl.p1, t, 1000, 500, 0, 0, 50, 'poller'
  from pl cross join generate_series((select d0 from tz) - 7 * 86400, extract(epoch from now())::bigint - 60, 60) t;
insert into public.agg_5m (plant_id, ts, n, n_poller)
select pl.p1, t, 5, 5 from pl cross join generate_series((select d0 from tz) - 14 * 86400, (select d0 from tz) - 7 * 86400 - 300, 300) t
 where t <> (select d0 from tz) - 10 * 86400 + 43200;
-- the other plant: 5-minute rows only, 20 days back
insert into public.agg_5m (plant_id, ts, n, n_poller)
select pl.p2, t, 5, 5 from pl cross join generate_series((select d0 from tz) - 20 * 86400, (select d0 from tz) - 19 * 86400 - 300, 300) t;
set local session_replication_role = origin;

create function pg_temp.ok(what text, yes boolean, got text default null) returns void language plpgsql as $$
begin
  if yes then raise warning 'ok    %', what; else raise exception 'FAIL  %  (%)', what, got; end if;
end $$;

select pg_temp.ok('floor_ts: the first 5-minute row once the minutes are gone',
  history.floor_ts(p2) = (select d0 from tz) - 20 * 86400, history.floor_ts(p2)::text) from pl;
select pg_temp.ok('ready: a plant with only 5-minute rows was read before', history.ready(p2)) from pl;

select history.check_queue(now(), interval '30 s');

select pg_temp.ok('check: the day with a lost slot is queued',
  exists (select 1 from history.days d where d.plant = p1 and d.day = (select public.today_tz(z) from tz) - 10 and d.status = 'queued' and d.why = 'check')) from pl;
select pg_temp.ok('check: no other day 8-13 days back is queued',
  not exists (select 1 from history.days d where d.plant = p1 and d.status = 'queued'
                 and d.day between (select public.today_tz(z) from tz) - 13 and (select public.today_tz(z) from tz) - 8
                 and d.day <> (select public.today_tz(z) from tz) - 10),
  (select string_agg(d.day::text, ',') from history.days d where d.plant = p1 and d.status = 'queued')) from pl;
select pg_temp.ok('check: whole days past the minutes held by 5-minute rows are remembered',
  (select count(*) from history.minute_days m where m.plant_id = p1 and m.day_end <= (select d0 from tz) - 7 * 86400) = 5,
  (select count(*) from history.minute_days m where m.plant_id = p1)::text) from pl;
-- the day step brings the lost slot's minutes back: they count where no 5-minute row holds them
delete from history.days d using pl where d.plant = pl.p1 and d.status = 'queued';
insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
select pl.p1, (select d0 from tz) - 10 * 86400 + 43200 + k * 60, 1000, 500, 0, 0, 50, 'invhistory' from pl, generate_series(0, 4) k;
select history.check_queue(now(), interval '30 s');
select pg_temp.ok('check: minutes brought back fill the lost slot, the day is remembered',
  exists (select 1 from history.minute_days m where m.plant_id = p1 and m.day_start = public.day_start_epoch_tz((select public.today_tz(z) from tz) - 10, (select z from tz)))
  and not exists (select 1 from history.days d where d.plant = p1 and d.day = (select public.today_tz(z) from tz) - 10 and d.status = 'queued')) from pl;
rollback;
