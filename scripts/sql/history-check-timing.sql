-- SOLAR-813: history.check_queue timed with 500 inverters (250 plants x 2, all read). LOCAL database
-- only, at the newest migration; one transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/history-check-timing.sql
-- Each plant: 30 days of history stored summed (sn = '') before its 14 days of inverter blocks (the
-- rows block_gap's first-block search walked), every minute of the 14 days in agg_minute, its spans.
-- Limit: each run stops at its 4 s budget (production cancels at 8 s; it took 7.5 s on 9 plants before
-- SOLAR-813; this fixture took 10.8 s on the old check). Days not reached go to the next run.
-- SOLAR-813 (2): runs cut by their budget keep their progress: scripts/sql/history-check-prodlike.sql.
-- Exit 0 when under the limit; raises (psql exits 3) when over.
begin;
set client_min_messages = warning;

create temp table tz as select 'Africa/Johannesburg'::text as z,
  public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg') as d0;

-- an owner on a paid Home plan with one plant chosen and read (as plant-state-journey-tests)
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

create temp table pl as select pg_temp.plant('9908130' || lpad(g::text, 3, '0')) as p from generate_series(1, 250) g;
-- their imports finished: no day left queued by them (a queued day is not checked again)
update history.days d set status = 'done', closed_at = now() from pl where d.plant = pl.p and d.status = 'queued';
set local session_replication_role = replica;
insert into private.inverters (sn, plant_id) select pl.p || x.s, pl.p from pl cross join (values ('a'), ('b')) x(s);
-- 30 days stored summed before the 14 days of inverter blocks
insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s, pv_wh, load_wh)
select pl.p, t, '', 300, 0, 0, 0, 10, 10
  from pl cross join generate_series((select d0 from tz) - 44 * 86400, (select d0 from tz) - 14 * 86400 - 300, 300) t;
insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s, pv_wh, load_wh)
select pl.p, t, pl.p || x.s, 300, 300, 0, 0, 10, 10
  from pl cross join (values ('a'), ('b')) x(s)
  cross join generate_series((select d0 from tz) - 14 * 86400, extract(epoch from now())::bigint - 300, 300) t;
insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
select pl.p, t, 1000, 500, 0, 0, 50, 'poller'
  from pl cross join generate_series((select d0 from tz) - 44 * 86400, extract(epoch from now())::bigint - 60, 60) t
 where t >= (select d0 from tz) - 14 * 86400 or t % 3600 = 0;
insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts)
select pl.p, pl.p || x.s, (select d0 from tz) - 14 * 86400, (extract(epoch from now())::bigint / 300) * 300
  from pl cross join (values ('a'), ('b')) x(s);
set local session_replication_role = origin;
analyze plants.inverter_5m; analyze public.agg_minute; analyze plants.inverter_spans;

do $$
declare t0 timestamptz; ms numeric; r jsonb; done_ms numeric;
begin
  -- the first checks after the release: each stops at its budget (4 s), well inside production's
  -- 8 s limit, whatever is left
  for n in 1..3 loop
    t0 := clock_timestamp();
    r := history.check_queue(now() + make_interval(mins => n));
    ms := round(extract(epoch from clock_timestamp() - t0)::numeric * 1000);
    raise warning 'history.check_queue, 500 inverters, run %: % ms: %', n, ms, r;
    if ms > 5000 then raise exception 'FAIL: run % took % ms, over 5000 ms', n, ms; end if;
  end loop;
  -- given the time, one run reaches every day (how long depends on the machine: ~2-3 s here unloaded)
  t0 := clock_timestamp();
  r := history.check_queue(now() + interval '5 minutes', interval '10 minutes');
  done_ms := round(extract(epoch from clock_timestamp() - t0)::numeric * 1000);
  raise warning 'history.check_queue, 500 inverters, every day: % ms: %', done_ms, r;
  if (r->>'left')::int > 0 then raise exception 'FAIL: % days left after an unbudgeted run', r->>'left'; end if;
end $$;

rollback;
