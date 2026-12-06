-- Quiet rule tests (SOLAR-806, 0404): from 15 min with no new reading Delayed with the newest
-- reading's time, from 60 min Offline; some inverters quiet keeps Delayed with the count; the live
-- watts fade once every reading is quiet. Quiet at 14, 16, 59 and 61 min, one inverter and two.
-- The poller keeps carrying the last upload each minute (same device time), as it does live.
-- Needs the local database at the latest migration. One transaction, rolled back.
--   psql "$DB_URL" -v ON_ERROR_STOP=1 -f scripts/sql/quiet-rule-tests.sql
-- Exit code decides: any wrong case raises.
\set QUIET on
begin;
select count(private.ensure_day_partition(t, d::date)) from unnest(array['readings', 'strings']) t,
       generate_series(current_date - 2, current_date, interval '1 day') d \g /dev/null
create temp table fails (n serial, what text);
create temp table checks (n serial);
create function pg_temp.eq(label text, got anyelement, want anyelement) returns void language plpgsql as $$
begin
  insert into pg_temp.checks default values;
  if got is distinct from want then insert into pg_temp.fails (what) values (format('%s: got %s, want %s', label, got, want)); end if;
end $$;

-- the rule itself
do $$ begin
  perform pg_temp.eq('rule: 14 min', plants.quiet(0, 840), null::text);
  perform pg_temp.eq('rule: exactly 15 min is Delayed', plants.quiet(0, 900), 'delayed');
  perform pg_temp.eq('rule: 16 min', plants.quiet(0, 960), 'delayed');
  perform pg_temp.eq('rule: 59 min', plants.quiet(0, 3540), 'delayed');
  perform pg_temp.eq('rule: 60 min', plants.quiet(0, 3600), 'offline');
  perform pg_temp.eq('rule: no time at all is not judged (the caller says)', plants.quiet(null, 3600), null::text);
  perform pg_temp.eq('rule: a 15-min logger is not Delayed at 16 min', plants.quiet(0, 960, 960), null::text);
  perform pg_temp.eq('rule: a 15-min logger is Delayed from its pace plus 3 min', plants.quiet(0, 1140, 960), 'delayed');
end $$;

-- An owner on a paid Home plan with the plant chosen, from a day back (0252)
create function pg_temp.owner(u uuid, p bigint, name text, at timestamptz default now() - interval '1 day') returns void language plpgsql as $$
declare a uuid; l uuid := gen_random_uuid(); pr billing.prices;
begin
  insert into auth.users (id, email) values (u, name || '@t.test');
  insert into public.plant_config (plant_id) values (p);
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', at) returning id into a;
  perform plants.link_login(a, 'sunsynk', name,
    jsonb_build_array(jsonb_build_object('id', (select vendor_id from plants.plants where id = p), 'name', name)), at, 'owner', l);
  update plants.logins set last_try = 'ok', last_try_at = now() where id = l;
  perform billing.set_chosen_plants(a, array[p], at);
  select * into pr from billing.prices where plan = 'home' and market = 'ZA' and interval = 'month' and offer is null and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor,
                                     status, started_at, billing_day, period_start, period_end)
  values (a, pr.id, 'home', 'ZAR', 'month', pr.amount_minor, pr.extra_place_minor, 'active', at,
          extract(day from at at time zone 'Africa/Johannesburg'), at, at + interval '1 month');
  update billing.accounts set trial_ends_at = least(trial_ends_at, at) where id = a and trial_started_at is not null;
end $$;

-- An inverter uploading each minute for 90 min up to `quiet` minutes before t, then carried
-- with_state: the alert step has seen it too (inverter_alert_state), as for every polled inverter;
-- without: one just linked, by the readings alone
create function pg_temp.uploads(p bigint, sn text, t bigint, quiet int, with_state boolean default false) returns void language sql as $$
  insert into private.inverters (sn, plant_id) values (sn, p) on conflict do nothing;
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts) select p, sn, t - quiet * 60, t - quiet * 60 where with_state;
  insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc)
  select p, sn, t - m * 60, m < quiet,
         to_char(to_timestamp(t - greatest(m, quiet) * 60) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
         '1', 1000, 500, 0, 0, 80
    from generate_series(0, 90) m;
$$;

create temp table fx as select (extract(epoch from now())::bigint / 60) * 60 as t;

do $$
declare
  t bigint := (select t from fx); p bigint; a jsonb; k int; o int := 0;
  -- quiet minutes: [the one inverter, or the first of two], the second (null: one inverter),
  -- then status, detail, faded
  c record; w boolean;
begin
  foreach w in array array[false, true] loop
  for c in select * from (values
      (14, null::int, 'live', null::jsonb, false),
      (16, null, 'delayed', '{"lastAt": 960}'::jsonb, true),
      (59, null, 'delayed', '{"lastAt": 3540}', true),
      (61, null, 'offline', '{"lastAt": 3660}', true),
      (14, 0, 'live', null, false),
      (16, 0, 'delayed', '{"notReporting": 1, "total": 2}', false),
      (59, 0, 'delayed', '{"notReporting": 1, "total": 2}', false),
      (61, 0, 'delayed', '{"notReporting": 1, "total": 2}', false),
      (61, 16, 'delayed', '{"lastAt": 960}', true),
      (61, 61, 'offline', '{"lastAt": 3660}', true)) v(q1, q2, st, det, fad)
  loop
    o := o + 1;
    p := plants.plant_for('sunsynk', '98060' || lpad(o::text, 2, '0'));
    perform pg_temp.owner(('00000000-0000-0000-0806-0000000000' || lpad(o::text, 2, '0'))::uuid, p, 'Quiet ' || o);
    perform pg_temp.uploads(p, 'A' || o, t, c.q1, w);
    if c.q2 is not null then perform pg_temp.uploads(p, 'B' || o, t, c.q2, w); end if;
    perform plants.now_save(p, to_timestamp(t));
    a := (select n.answer from plants.now n where n.plant = p);
    -- lastAt is the newest reading's own time: here as minutes before t
    if a->'detail' ? 'lastAt' then a := jsonb_set(a, '{detail,lastAt}', to_jsonb(t - (a->'detail'->>'lastAt')::bigint)); end if;
    perform pg_temp.eq(format('%s / %s min, alert state %s: status', c.q1, coalesce(c.q2::text, '-'), w), a->>'status', c.st);
    perform pg_temp.eq(format('%s / %s min, alert state %s: detail', c.q1, coalesce(c.q2::text, '-'), w), nullif(a->'detail', 'null'), c.det);
    perform pg_temp.eq(format('%s / %s min, alert state %s: faded', c.q1, coalesce(c.q2::text, '-'), w), (a->>'faded')::boolean, c.fad);
  end loop;
  end loop;
  -- the plant menu carries the same detail and fade
  perform set_config('request.jwt.claims', json_build_object('sub', '00000000-0000-0000-0806-000000000004', 'role', 'authenticated')::text, true);
  a := (select e->'state' from jsonb_array_elements(public.api_plant_states()) e limit 1);
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.eq('plant menu: offline, detail and fade', a->>'status' || ' ' || (a->'detail' ? 'lastAt') || ' ' || (a->>'faded'), 'offline true true');
end $$;

-- One clock with the "No readings" alert (inverter_alert_state, the minute the newest upload reached
-- us): an old upload read again after a poll outage is not new; an upload newer than the alert step
-- has seen is; an older one (a clock set back) is new for neither
do $$
declare
  t bigint := (select t from fx); p bigint; a jsonb; o int := 40; c record;
begin
  for c in select * from (values
      ('outage', 'offline', 7200), ('newer', 'live', null), ('set back', 'offline', 4000),
      -- a new upload, then a stale sample polled before the alert step has the new one
      ('stale after new', 'live', null),
      -- an upload newer than the alert step's, first polled 29 min ago, the step stalled 90 min
      ('step stalled', 'delayed', 1740),
      -- the same, first polled 70 min ago, then a poll gap: only the last 28 min hold its repeats
      ('stalled, gap', 'offline', 4200),
      -- only a stale sample since the alert step's upload: the step's time, not the sample's
      ('stale only', 'delayed', 1800),
      -- an inverter whose clock runs 20 min slow, each upload new, not yet seen by the alert step
      ('slow clock', 'live', null)) v(k, st, last_min)
  loop
    o := o + 1;
    p := plants.plant_for('sunsynk', '98060' || o);
    perform pg_temp.owner(('00000000-0000-0000-0806-0000000000' || o)::uuid, p, 'Quiet ' || o);
    if c.k = 'outage' then
      -- the poller back for 5 min, reading the same 2-hour-old upload each minute
      insert into private.inverters (sn, plant_id) values ('A' || o, p);
      insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc)
      select p, 'A' || o, t - m * 60, m < 5, to_char(to_timestamp(t - 7200) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
             '1', 1000, 500, 0, 0, 80 from generate_series(0, 5) m;
      insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts) values (p, 'A' || o, t - 7200, t - 7200);
    elsif c.k = 'stale after new' then
      insert into private.inverters (sn, plant_id) values ('A' || o, p);
      insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc)
      select p, 'A' || o, t - m * 60, false, to_char(to_timestamp(case when m = 2 then t - 120 else t - 3000 end) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
             '1', 1000, 500, 0, 0, 80 from generate_series(0, 2) m;
      insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts) values (p, 'A' || o, t - 1800, t - 1800);
    elsif c.k = 'step stalled' then
      insert into private.inverters (sn, plant_id) values ('A' || o, p);
      insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc)
      select p, 'A' || o, t - m * 60, m < 29, to_char(to_timestamp(t - 1740) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
             '1', 1000, 500, 0, 0, 80 from generate_series(0, 29) m;
      insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts) values (p, 'A' || o, t - 5400, t - 5400);
    elsif c.k = 'stalled, gap' then
      insert into private.inverters (sn, plant_id) values ('A' || o, p);
      insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc)
      select p, 'A' || o, t - m * 60, m < 70, to_char(to_timestamp(t - 4200) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
             '1', 1000, 500, 0, 0, 80 from generate_series(0, 70) m where m <= 28 or m = 70;
      insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts) values (p, 'A' || o, t - 5400, t - 5400);
    elsif c.k = 'stale only' then
      insert into private.inverters (sn, plant_id) values ('A' || o, p);
      insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc)
      select p, 'A' || o, t - m * 60, m < 5, to_char(to_timestamp(t - 3000) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
             '1', 1000, 500, 0, 0, 80 from generate_series(0, 5) m;
      insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts) values (p, 'A' || o, t - 1800, t - 1800);
    elsif c.k = 'slow clock' then
      insert into private.inverters (sn, plant_id) values ('A' || o, p);
      insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc)
      select p, 'A' || o, t - m * 60, false, to_char(to_timestamp(t - m * 60 - 1200) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
             '1', 1000, 500, 0, 0, 80 from generate_series(0, 30) m;
    else
      perform pg_temp.uploads(p, 'A' || o, t, 1);
      insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts)
      values (p, 'A' || o, case c.k when 'newer' then t - 7200 else t + 3600 end, t - 4000);
    end if;
    perform plants.now_save(p, to_timestamp(t));
    a := (select n.answer from plants.now n where n.plant = p);
    perform pg_temp.eq('one clock, ' || c.k || ': status', a->>'status', c.st);
    perform pg_temp.eq('one clock, ' || c.k || ': updated time (min before)', (t - (a->'detail'->>'lastAt')::bigint) / 60, c.last_min::bigint / 60);
    -- the inverter's own times: the upload's device time and the minute it first reached us
    if c.k in ('stale after new', 'stale only', 'step stalled', 'stalled, gap') then
      perform pg_temp.eq('one clock, ' || c.k || ': readAt, seenAt (s before)',
        (t - (a->'inverters'->('A' || o)->>'readAt')::bigint) || ',' || (t - (a->'inverters'->('A' || o)->>'seenAt')::bigint),
        case c.k when 'stale after new' then '120,120' when 'stale only' then '1800,1800' when 'stalled, gap' then '4200,4200' else '1740,1740' end);
    end if;
  end loop;
end $$;

-- Offline is due at exactly 60 min: built 1 s before, the next build is at the 60-min second
do $$
declare t bigint := (select t from fx); p bigint;
begin
  p := plants.plant_for('sunsynk', '9806090');
  perform pg_temp.owner('00000000-0000-0000-0806-000000000090'::uuid, p, 'Quiet 90');
  perform pg_temp.uploads(p, 'A90', t, 59, true);
  perform plants.now_save(p, to_timestamp(t + 59));
  perform pg_temp.eq('due at exactly 60 min: status', (select n.answer->>'status' from plants.now n where n.plant = p), 'delayed');
  perform pg_temp.eq('due at exactly 60 min: due (s after the upload was first seen)',
    (select extract(epoch from n.due_at)::bigint from plants.now n where n.plant = p) - (t - 3540), 3600::bigint);
end $$;

-- the new day's 0 at the plant's midnight (figures.turn) only while some upload is not yet quiet
-- then: first seen 23:44 and carried to 23:58 is quiet at midnight (16 min), 23:50 is not, 23:45
-- is (exactly 15 min); one quiet inverter beside a fresh one still turns
do $$
declare
  t bigint := public.day_start_epoch_tz((now() at time zone 'Africa/Johannesburg')::date, 'Africa/Johannesburg') - 120;
  p bigint; a jsonb; o int := 60; c record;
begin
  for c in select * from (values (14, null::int, false), (8, null, true), (13, null, false), (14, 1, true)) v(q, q2, turn) loop
    o := o + 1;
    p := plants.plant_for('sunsynk', '98060' || o);
    perform pg_temp.owner(('00000000-0000-0000-0806-0000000000' || o)::uuid, p, 'Quiet ' || o, to_timestamp(t) - interval '1 day');
    perform pg_temp.uploads(p, 'A' || o, t, c.q, true);
    if c.q2 is not null then perform pg_temp.uploads(p, 'B' || o, t, c.q2, true); end if;
    perform plants.now_save(p, to_timestamp(t));
    a := (select n.answer from plants.now n where n.plant = p);
    perform pg_temp.eq(format('midnight, first seen %s / %s min before 23:58: live', c.q, c.q2), a->>'status', 'live');
    perform pg_temp.eq(format('midnight, first seen %s / %s min before 23:58: turn sent', c.q, c.q2), a->'figures'->'turn' is not null and a->'figures'->'turn' <> 'null', c.turn);
  end loop;
end $$;

do $$
declare f text;
begin
  select string_agg(what, e'\n' order by n) into f from pg_temp.fails;
  if f is not null then raise exception E'quiet rule tests failed:\n%', f; end if;
  raise notice 'all % checks passed', (select count(*) from pg_temp.checks);
end $$;
rollback;
