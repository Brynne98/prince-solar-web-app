-- Warning email tests (SOLAR-231): does each email fire on a real problem and stay quiet
-- on real normal data? Feeds minutes shaped like recorded production rows to
-- email_poll_step and email_sweep, inside one transaction that is rolled back.
--   psql "$DB_URL" -f scripts/sql/warning-tests.sql      (local database only)
-- Exit code decides: any wrong case raises. A known wrong answer, kept so its fix can be
-- proven, prints GAP and does not fail; when it starts passing it prints FIXED.
\set QUIET on
\set ON_ERROR_STOP on
begin;
-- the day partitions of the last week (a fresh database has them only from today: the rows
-- here reach back past midnight UTC); rolled back with the rest
select count(private.ensure_day_partition(t, d::date)) from unnest(array['readings', 'strings']) t,
       generate_series(current_date - 7, current_date, interval '1 day') d \g /dev/null

-- Never on a live database: email_sweep locks and steps every plant. A login that polled
-- in the last hour means a poller is running here. A local poller only reads the mock
-- (name@mock) and our share login, so those don't count.
do $$ begin
  if exists (select 1 from plants.logins where last_ok_at > now() - interval '1 hour'
               and username not like '%@mock' and username not like '%@princesolarhub.co.za')
     or exists (select 1 from public.plant_config where plant_id between 9001 and 9007) then
    raise exception 'refused: this looks like a live database';
  end if;
end $$;

-- our id for a brand's plant number (SOLAR-681): plants.plant_for makes the plant the first time.
-- The numbers 9001-9007 below are the brand's; readers, helpers and tables take our id.
create function pg_temp.pid(v bigint) returns bigint language sql as $$ select plants.plant_for('sunsynk', v::text) $$;

-- passed checks, counted for the closing "all N checks passed" (GAP lines are not checks)
create temp table t_passed (n serial);
create function pg_temp.eq(label text, got anyelement, want anyelement) returns void language plpgsql as $$
begin
  if got is distinct from want then raise exception 'FAIL %: got %, want %', label, got, want; end if;
  insert into pg_temp.t_passed default values;
  raise notice 'ok    %', label;
end $$;
create function pg_temp.gap(label text, ok boolean, why text) returns void language plpgsql as $$
begin
  if ok then raise notice 'FIXED %: passes now, make it a plain case', label;
  else raise notice 'GAP   %: %', label, why; end if;
end $$;

-- Times: minutes counted back from now, so they land in a live partition and email_sweep's
-- clock agrees. T(k) is k minutes after the start, two hours ago.
create function pg_temp.t(k int) returns bigint language sql as
  $$ select (extract(epoch from now())::bigint / 60) * 60 - 7200 + k * 60 $$;
create function pg_temp.dt(ts bigint) returns text language sql as
  $$ select to_char(to_timestamp(ts) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS') $$;
-- One inverter's row for one minute. dev_lag: how many seconds old its device_time is.
-- Serials are unique across plants (the key is ts, sn), so each takes its plant's number.
create function pg_temp.r(p bigint, k int, sn text, volt numeric, temp numeric default 25, soc numeric default 80, dev_lag int default 30)
returns void language sql as $$
  insert into public.readings (ts, sn, plant_id, carried, device_time, grid_volt_v, batt_temp_c, batt_soc)
  values (pg_temp.t(k), p || sn, pg_temp.pid(p), false, case when dev_lag is not null then pg_temp.dt(pg_temp.t(k) - dev_lag) end, volt, temp, soc)
$$;
-- One poll minute for every test plant; a rule that throws is a failure, not a quiet minute.
create function pg_temp.step_at(ts bigint) returns void language plpgsql as $$
declare res jsonb := public.email_poll_step(ts, '[]', array[pg_temp.pid(9001), pg_temp.pid(9002), pg_temp.pid(9003), pg_temp.pid(9004), pg_temp.pid(9005), pg_temp.pid(9006), pg_temp.pid(9007)]);
begin
  if jsonb_array_length(res->'failed') > 0 then raise exception 'FAIL email_poll_step: %', res->'failed'; end if;
end $$;
create function pg_temp.step(k int) returns void language sql as $$ select pg_temp.step_at(pg_temp.t(k)) $$;
create function pg_temp.sent(p bigint, k text) returns int language sql as
  $$ select count(*)::int from public.email_queue where plant_id = pg_temp.pid(p) and kind = k $$;
-- Test logins only: the local database may hold others.
create function pg_temp.logins(outcome text, at timestamptz, ok_at timestamptz default null, who text default 'w900%')
returns void language sql as $$
  update plants.logins set last_try = outcome, last_try_at = at, last_ok_at = ok_at where username like who
$$;

-- One owner and login per plant: a plant not chosen or not paid for gets no email (0252).
-- Users first: plant_row_guard drops rows of an ownerless plant.
insert into auth.users (id, email)
  select ('00000000-0000-0000-0000-00000000' || p)::uuid, p || '@t.test' from unnest(array[9001, 9002, 9003, 9004, 9005, 9006, 9007]) p;
insert into public.plant_config (plant_id, has_battery, battery_banks)
  select pg_temp.pid(p), true, 'shared' from unnest(array[9001, 9002, 9003, 9004, 9005, 9006, 9007]) p;
-- The billing account: login linked, plant chosen and a Home plan paid, all a day back, so
-- the "No readings" wait after reading starts (0256) is long over.
create function pg_temp.owner(p bigint) returns uuid language plpgsql as $$
declare
  u uuid := ('00000000-0000-0000-0000-00000000' || p)::uuid; l uuid := ('00000000-0000-0000-0000-0000000a' || p)::uuid;
  at timestamptz := now() - interval '1 day'; a uuid; pr billing.prices;
begin
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', at) returning id into a;
  perform plants.link_login(a, 'sunsynk', 'w' || p, jsonb_build_array(jsonb_build_object('id', p, 'name', 'Plant ' || p)), at, 'owner', l);
  update plants.logins set last_try = 'ok', last_try_at = now() where id = l;
  perform billing.set_chosen_plants(a, array[pg_temp.pid(p)], at);
  select * into pr from billing.prices where plan = 'home' and market = 'ZA' and interval = 'month' and offer is null and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor,
                                     status, started_at, billing_day, period_start, period_end)
  values (a, pr.id, 'home', 'ZAR', 'month', pr.amount_minor, pr.extra_place_minor, 'active', at,
          extract(day from at at time zone 'Africa/Johannesburg'), at, at + interval '1 month');
  update billing.accounts set trial_ends_at = least(trial_ends_at, at) where id = a and trial_started_at is not null;
  return a;
end $$;
select pg_temp.owner(p) from unnest(array[9001, 9002, 9003, 9004, 9005, 9006, 9007]) p \g /dev/null

-- ---- Grid (plant 9001: master M, slave S, both sense mains) ----------------------------
-- SOLAR-727: one notice when it goes, one when it is back, each on the first minute that
-- says so. Minutes 0-4 grid on (the first state is taken silently), 5-6 off (a 2-minute
-- dip, as 495944 recorded), 7-9 on, 10-14 off with no voltage from either inverter at 11
-- (half-failed answers, as on 538820 on 29 Oct), 15-19 on. The unknown minute neither
-- counts as on nor ends the outage.
do $$ begin
  for k in 0..19 loop
    perform pg_temp.r(9001, k, 'M', case when k = 11 then null when k in (5, 6) or k between 10 and 14 then 0.0 else 239.3 end);
    perform pg_temp.r(9001, k, 'S', case when k = 11 then null when k in (5, 6) or k between 10 and 14 then 0.0 else 238.7 end, -100, 80, 200);
    perform pg_temp.step(k);
    if k = 4 then perform pg_temp.eq('grid: the first state seen sends nothing', pg_temp.sent(9001, 'grid_down') + pg_temp.sent(9001, 'grid_back'), 0); end if;
    if k = 5 then perform pg_temp.eq('grid: the first off minute sends Grid off', pg_temp.sent(9001, 'grid_down'), 1); end if;
    if k = 6 then perform pg_temp.eq('grid: a second off minute sends no second Grid off', pg_temp.sent(9001, 'grid_down'), 1); end if;
    if k = 7 then perform pg_temp.eq('grid: the first on minute sends Grid back', pg_temp.sent(9001, 'grid_back'), 1); end if;
    if k = 14 then perform pg_temp.eq('grid: off minutes round an unknown one send one Grid off', pg_temp.sent(9001, 'grid_down'), 2); end if;
    -- SOLAR-835: during the second outage, Off readings land late for minutes 8-9: it went at 8
    if k = 12 then update public.readings set grid_volt_v = 0.0 where plant_id = pg_temp.pid(9001) and ts in (pg_temp.t(8), pg_temp.t(9)); end if;
  end loop;
end $$;
select pg_temp.eq('grid: two outages send two Grid off', pg_temp.sent(9001, 'grid_down'), 2);
select pg_temp.eq('grid: two outages send two Grid back', pg_temp.sent(9001, 'grid_back'), 2);
select pg_temp.eq('grid: each Grid back is paired to its Grid off',
  (select count(*)::int from public.email_queue b join public.email_queue d on d.key = b.pair_key and d.kind = 'grid_down'
    where b.plant_id = pg_temp.pid(9001) and b.kind = 'grid_back'), 2);
select pg_temp.eq('grid: the second Grid back says when it went (8, Off minutes landed late) and came back (15)',
  (select (data->>'since')::bigint = pg_temp.t(8) and (data->>'at')::bigint = pg_temp.t(15) from public.email_queue
    where plant_id = pg_temp.pid(9001) and kind = 'grid_back' order by id desc limit 1), true);
-- SOLAR-835: each Grid back saves its outage's since and from; the bell (api_alerts) shows a Grid back
-- as saved and its Grid off with the Grid back's since and from; the Grid off row is never written again
select pg_temp.eq('grid: the second Grid off row keeps what it was sent with (10)',
  (select (data->>'since')::bigint from public.email_queue where plant_id = pg_temp.pid(9001) and kind = 'grid_down' order by id desc limit 1), pg_temp.t(10));
select set_config('request.jwt.claims', jsonb_build_object('sub', '00000000-0000-0000-0000-000000009001', 'role', 'authenticated')::text, true);
create temp table bell835 on commit drop as
select i.value item, q.* from jsonb_array_elements(public.api_alerts()->'items') i
  join public.email_queue q on q.id = (i.value->>'id')::bigint
 where i.value->>'kind' in ('grid_down', 'grid_back');
select set_config('request.jwt.claims', '', true);
select pg_temp.eq('grid: the bell shows each Grid back as saved',
  (select count(*)::int from bell835 where kind = 'grid_back' and (item->'data') - 'brandName' = data), 2);
select pg_temp.eq('grid: the bell shows each Grid off with its Grid back''s since and from, the rest as saved',
  (select count(*)::int from bell835 d join public.email_queue b on b.pair_key = d.key and b.kind = 'grid_back' and b.user_id = d.user_id
    where d.kind = 'grid_down' and d.item->'data'->'since' = b.data->'since'
      and d.item->'data'->'from' is not distinct from b.data->'from'
      and ((d.item->'data') - 'since' - 'from' - 'brandName') = (d.data - 'since' - 'from')), 2);
select pg_temp.eq('grid: the bell shows the second Grid off from 8 (Off minutes landed late)',
  (select (item->'data'->>'since')::bigint from bell835 where kind = 'grid_down' order by id desc limit 1), pg_temp.t(8));

-- Plant 9002: the 18 Sep lesson. The slave's logger froze at 240.1 V with an old
-- device_time while the master, newest, read 0 V. Off for 4 minutes: Grid off.
do $$ begin
  for k in 0..2 loop perform pg_temp.r(9002, k, 'M', 240.0); perform pg_temp.r(9002, k, 'S', 240.1, -100); perform pg_temp.step(k); end loop;
  for k in 3..6 loop perform pg_temp.r(9002, k, 'M', 0.0); perform pg_temp.r(9002, k, 'S', 240.1, -100, 80, 30 + (k - 2) * 60); perform pg_temp.step(k); end loop;
end $$;
select pg_temp.eq('grid: a frozen logger at 240 V does not hide a real outage', pg_temp.sent(9002, 'grid_down'), 1);
-- SOLAR-727: poll steps each minute as it is saved (alerts_now). A minute whose step failed
-- is stepped first, before the newer one, so a 1-minute outage in it is not passed over.
do $$ begin
  perform pg_temp.r(9002, 7, 'M', 240.0); perform pg_temp.r(9002, 7, 'S', 240.1, -100); perform pg_temp.step(7);
  perform pg_temp.r(9002, 8, 'M', 0.0); perform pg_temp.r(9002, 8, 'S', 0.0, -100);
  perform pg_temp.r(9002, 9, 'M', 240.0); perform pg_temp.r(9002, 9, 'S', 240.1, -100);
  insert into public.agg_minute (plant_id, ts) values (pg_temp.pid(9002), pg_temp.t(8)), (pg_temp.pid(9002), pg_temp.t(9));
  perform public.alerts_now(pg_temp.t(9), array[pg_temp.pid(9002)]);
end $$;
select pg_temp.eq('grid: a minute never stepped is stepped before the next: its outage sends Grid off and back',
  pg_temp.sent(9002, 'grid_down')::text || '/' || pg_temp.sent(9002, 'grid_back'), '2/2');

-- Plant 9003: an inverter that does not sense mains (reads 0 V always) and one that does
-- (239 V). Which one uploaded last changes minute to minute (on 538820 the slave was the
-- newest alone in 594 of 5405 minutes). No plant has a blind inverter yet; a three-phase one can.
do $$ begin
  for k in 0..6 loop
    perform pg_temp.r(9003, k, 'M', 239.0, 25, 80, case when k < 3 then 10 else 90 end);
    perform pg_temp.r(9003, k, 'S', 0.0, -100, 80, case when k < 3 then 90 else 10 end);
    perform pg_temp.step(k);
  end loop;
end $$;
select pg_temp.gap('grid: an inverter that cannot see mains does not decide Grid off', pg_temp.sent(9003, 'grid_down') = 0,
  'presence reads only the newest device_time, so a blind newer inverter outvotes one that sees 239 V');

-- ---- Uneven charge (plant 9003, now with a battery on each inverter) -----------------------
-- SOLAR-727: uneven on the first minute 10 points apart, even on the first minute under 8.
-- 9 points apart is neither: it stays as it was.
update public.plant_config set battery_banks = 'per-inverter' where plant_id = pg_temp.pid(9003);
do $$ begin
  for k in 7..20 loop
    perform pg_temp.r(9003, k, 'M', 239.0, 25, 80);
    perform pg_temp.r(9003, k, 'S', 239.0, 25, case when k <= 8 then 75 when k <= 12 then 68 when k <= 14 then 71 when k <= 16 then 77 else 68 end);
    perform pg_temp.step(k);
    if k = 8 then perform pg_temp.eq('uneven: 5 points apart sends nothing', pg_temp.sent(9003, 'bank_drift'), 0); end if;
    if k = 9 then perform pg_temp.eq('uneven: the first minute 12 points apart sends one email', pg_temp.sent(9003, 'bank_drift'), 1); end if;
    if k = 14 then
      perform pg_temp.eq('uneven: 9 points apart is still uneven: no back', pg_temp.sent(9003, 'bank_drift_back'), 0);
      perform pg_temp.eq('uneven: 12 then 9 points apart send no second email', pg_temp.sent(9003, 'bank_drift'), 1);
    end if;
    if k = 15 then perform pg_temp.eq('uneven: the first minute 3 points apart sends one back', pg_temp.sent(9003, 'bank_drift_back'), 1); end if;
  end loop;
end $$;
select pg_temp.eq('uneven: apart again sends a second email', pg_temp.sent(9003, 'bank_drift'), 2);
select pg_temp.eq('uneven: its back is paired and says when it evened',
  (select (data->>'at')::bigint = pg_temp.t(15) and (data->>'since')::bigint = pg_temp.t(9)
          and pair_key = 'bank_drift:' || pg_temp.pid(9003) || ':' || pg_temp.t(9) || ':1'
     from public.email_queue where plant_id = pg_temp.pid(9003) and kind = 'bank_drift_back'), true);

-- ---- Battery hot (plant 9004: master reads the pack, slave -100) -----------------------
-- SOLAR-727: hot on the first minute over 45 °C, cooled on the first at 43 °C or below.
do $$ begin
  for k in 0..2 loop perform pg_temp.r(9004, k, 'M', 239, 29); perform pg_temp.r(9004, k, 'S', 239, -100); perform pg_temp.step(k); end loop;
  -- 05:17 on 29 Oct: a half-failed answer stored 0 °C and 0 %; not hot, not cold
  perform pg_temp.r(9004, 3, 'M', 239, 0, 0); perform pg_temp.r(9004, 3, 'S', 239, -100); perform pg_temp.step(3);
end $$;
select pg_temp.eq('hot: 29 °C, -100 slaves and a 0 °C half-failed row send nothing', pg_temp.sent(9004, 'batt_hot'), 0);
do $$ begin
  perform pg_temp.r(9004, 4, 'M', 239, 45); perform pg_temp.r(9004, 4, 'S', 239, -100); perform pg_temp.step(4);
end $$;
select pg_temp.eq('hot: 45 °C is not over 45: nothing', pg_temp.sent(9004, 'batt_hot'), 0);
do $$ begin
  perform pg_temp.r(9004, 5, 'M', 239, 45.3); perform pg_temp.r(9004, 5, 'S', 239, -100); perform pg_temp.step(5);
end $$;
select pg_temp.eq('hot: the first minute at 45.3 °C sends Battery hot (not rounded down)', pg_temp.sent(9004, 'batt_hot'), 1);
select pg_temp.eq('hot: it carries the hot limit for its words (SOLAR-808)', (select (data->>'limitC')::float8 from public.email_queue where plant_id = pg_temp.pid(9004) and kind = 'batt_hot' order by id desc limit 1), plants.batt_hot_c());
-- 44 °C is still the same hot spell: neither a second Battery hot nor a Battery cooled.
do $$ begin
  perform pg_temp.r(9004, 6, 'M', 239, 47); perform pg_temp.r(9004, 6, 'S', 239, -100); perform pg_temp.step(6);
  perform pg_temp.r(9004, 7, 'M', 239, 44); perform pg_temp.r(9004, 7, 'S', 239, -100); perform pg_temp.step(7);
  perform pg_temp.r(9004, 8, 'M', 239, 46); perform pg_temp.r(9004, 8, 'S', 239, -100); perform pg_temp.step(8);
end $$;
select pg_temp.eq('hot: 47, 44, 46 °C send no second Battery hot', pg_temp.sent(9004, 'batt_hot'), 1);
select pg_temp.eq('hot: 44 °C sends no Battery cooled', pg_temp.sent(9004, 'batt_hot_back'), 0);
-- A part-failed minute without the hot inverter, the other reading 40 °C: not cooled.
do $$ begin
  perform pg_temp.r(9004, 9, 'S', 239, 40); perform pg_temp.step(9);
end $$;
select pg_temp.eq('hot: the hot inverter missing for a minute beside one at 40 °C sends no Battery cooled', pg_temp.sent(9004, 'batt_hot_back'), 0);
do $$ begin
  perform pg_temp.r(9004, 10, 'M', 239, 43); perform pg_temp.r(9004, 10, 'S', 239, -100); perform pg_temp.step(10);
end $$;
select pg_temp.eq('hot: the first minute at 43 °C sends Battery cooled', pg_temp.sent(9004, 'batt_hot_back'), 1);
select pg_temp.eq('hot: Battery cooled says when it cooled, 43 °C, paired to its alert',
  (select (data->>'at')::bigint = pg_temp.t(10) and (data->>'tempC')::int = 43 and (data->>'since')::bigint = pg_temp.t(5)
          and pair_key = 'batt_hot:' || pg_temp.pid(9004) || ':' || pg_temp.t(5) || ':1'
     from public.email_queue where plant_id = pg_temp.pid(9004) and kind = 'batt_hot_back'), true);
do $$ begin
  for k in 11..13 loop perform pg_temp.r(9004, k, 'M', 239, 30); perform pg_temp.r(9004, k, 'S', 239, -100); perform pg_temp.step(k); end loop;
  perform pg_temp.r(9004, 14, 'M', 239, 47); perform pg_temp.r(9004, 14, 'S', 239, -100); perform pg_temp.step(14);
end $$;
select pg_temp.eq('hot: cool minutes send no second Battery cooled', pg_temp.sent(9004, 'batt_hot_back'), 1);
select pg_temp.eq('hot: hot again after cooling sends a second Battery hot', pg_temp.sent(9004, 'batt_hot'), 2);

-- ---- Strings (plant 9005: master M, inputs 1 and 2) -------------------------------------
-- Input 1 as on 538820 since 25 Oct: about 1 V, 0 W, never made power. Input 2 makes power.
create function pg_temp.s(k int, sn text, no int, volt numeric, w numeric) returns void language sql as $$
  insert into public.strings (ts, sn, no, plant_id, volt_v, power_w) values (pg_temp.t(k), '9005' || sn, no, pg_temp.pid(9005), volt, w)
$$;
do $$ begin
  for k in 0..19 loop
    perform pg_temp.r(9005, k, 'M', 239);
    perform pg_temp.s(k, 'M', 1, 1.0, 0); perform pg_temp.s(k, 'M', 2, 241.6, 1800);
    perform pg_temp.step(k);
  end loop;
end $$;
select pg_temp.eq('strings: an input with no panels sends nothing (SOLAR-188)', pg_temp.sent(9005, 'string_dead'), 0);
-- SOLAR-727: input 3 makes 2.9 kW, then reads 1 V while input 2 makes power: Panels
-- stopped on that first minute; voltage again: Panels back on that first minute.
do $$ begin
  for k in 20..26 loop
    perform pg_temp.r(9005, k, 'M', 239);
    perform pg_temp.s(k, 'M', 2, 241.6, 1800);
    perform pg_temp.s(k, 'M', 3, case when k between 21 and 23 then 1.0 else 290 end, case when k between 21 and 23 then 0 else 2900 end);
    perform pg_temp.step(k);
    if k = 21 then perform pg_temp.eq('strings: the first dead minute sends Panels stopped', pg_temp.sent(9005, 'string_dead'), 1); end if;
    if k = 23 then perform pg_temp.eq('strings: more dead minutes send no second email', pg_temp.sent(9005, 'string_dead'), 1); end if;
    if k = 24 then perform pg_temp.eq('strings: the first minute with voltage sends Panels back', pg_temp.sent(9005, 'string_back'), 1); end if;
  end loop;
end $$;
select pg_temp.eq('strings: voltage minutes after send no second Panels back', pg_temp.sent(9005, 'string_back'), 1);
select pg_temp.eq('strings: Panels back says when the voltage came back, paired',
  (select (data->>'at')::bigint = pg_temp.t(24) and data->>'string' = 'String 3'
          and pair_key like 'string_dead:' || pg_temp.pid(9005) || ':9005M:3:%' from public.email_queue
    where plant_id = pg_temp.pid(9005) and kind = 'string_back'), true);
-- Inverter N: strings 1 and 2 stop together (one email, "Strings 1 and 2"); string 2 has
-- voltage for a minute while string 1 is still off, then stops again; then both are back.
create function pg_temp.n(k int, v1 boolean, v2 boolean) returns void language sql as $$
  select pg_temp.r(9005, k, 'N', 239), pg_temp.r(9005, k, 'M', 239), pg_temp.s(k, 'M', 2, 241.6, 1800),
         pg_temp.s(k, 'N', 1, case when v1 then 290 else 1.0 end, case when v1 then 2900 else 0 end),
         pg_temp.s(k, 'N', 2, case when v2 then 290 else 1.0 end, case when v2 then 2900 else 0 end),
         pg_temp.step(k)
$$;
select pg_temp.n(30, true, true), pg_temp.n(31, true, true), pg_temp.n(32, false, false) \g /dev/null
select pg_temp.eq('strings: an inverter''s strings stopping together send one email',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9005) and kind = 'string_dead' and key like '%:9005N:%'), 1);
select pg_temp.n(33, false, true), pg_temp.n(34, false, false) \g /dev/null
select pg_temp.eq('strings: one back for a minute and off again inside the open email sends no second email',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9005) and kind = 'string_dead' and key like '%:9005N:%'), 1);
select pg_temp.n(35, true, true) \g /dev/null
select pg_temp.eq('strings: both back send one Panels back naming both',
  (select string_agg(data->>'string', ',') from public.email_queue where plant_id = pg_temp.pid(9005) and kind = 'string_back' and key like '%:9005N:%'),
  'Strings 1 and 2');
select pg_temp.gap('strings: an input broken before it ever made power is reported',
  exists (select 1 from public.email_queue where plant_id = pg_temp.pid(9005) and kind = 'string_dead' and key like 'string_dead:' || pg_temp.pid(9005) || ':9005M:1:%'),
  'by design since SOLAR-188: an input that never made 200 W is never checked');

-- ---- No readings (logger_stale, email_sweep) --------------------------------------------
-- SOLAR-772: 60 minutes, whatever the upload pace, counted from the minute the newest reading
-- reached us to the last finished minute. Back on the first new reading. The edges of the 60
-- are in no-readings-tests.sql.
-- The local database may be in an outage left by an earlier run (plants.brand_state):
-- email_sweep sends no No readings during one. Start from none.
update plants.brand_state set down = false, up_at = null, clear_since = null;
-- The inverters SunSynk lists for each plant (an inverter no longer listed is left alone).
insert into private.inverters (sn, plant_id, account_id)
  select p || x, pg_temp.pid(p), ('00000000-0000-0000-0000-0000000a' || p)::uuid from unnest(array[9001, 9006, 9007]) p, unnest(array['M', 'S']) x;
create function pg_temp.now_k(back_min int) returns bigint language sql as
  $$ select (extract(epoch from now())::bigint / 60) * 60 - back_min * 60 $$;
create function pg_temp.r_at(p bigint, ts bigint, sn text, volt numeric, dev bigint) returns void language sql as $$
  insert into public.readings (ts, sn, plant_id, carried, device_time, grid_volt_v, batt_temp_c, batt_soc)
  values (ts, p || sn, pg_temp.pid(p), false, pg_temp.dt(dev), volt, 25, 80)
$$;
-- The last device time an inverter sent at or before minute ts, uploading every n minutes
-- until it stopped (stop: minutes before now): its rows carry the old upload in between.
create function pg_temp.dev(ts bigint, n int, stop int) returns bigint language sql as
  $$ select pg_temp.now_k((stop + (greatest((pg_temp.now_k(0) - ts) / 60, stop) - stop + n - 1) / n * n)::int) - 20 $$;
-- 9001: master every minute until now; slave every 5 minutes, last at 62 minutes back.
-- 9006: master every minute, last 62 minutes back; slave every 5 minutes, last 10 back.
-- 9007: one logger, every minute, last 62 minutes back. Its clock runs 5 minutes behind,
-- which must not count: the wait runs from when its reading reached us.
do $$ declare ts bigint; begin
  for back in reverse 80..0 loop
    ts := pg_temp.now_k(back);
    perform pg_temp.r_at(9001, ts, 'M', 239.3, pg_temp.dev(ts, 1, 0));
    perform pg_temp.r_at(9001, ts, 'S', 238.7, pg_temp.dev(ts, 5, 62));
    perform pg_temp.r_at(9006, ts, 'M', 239.3, pg_temp.dev(ts, 1, 62));
    perform pg_temp.r_at(9006, ts, 'S', 239.3, pg_temp.dev(ts, 5, 10));
    perform pg_temp.r_at(9007, ts, 'M', 239.3, pg_temp.dev(ts, 1, 62) - 300);
    perform pg_temp.step_at(ts);
  end loop;
end $$;
select pg_temp.eq('no readings: a 5-minute logger''s pace is learnt from its uploads',
  (select upload_s from private.inverter_alert_state where sn = '9001S'), 300);
select pg_temp.eq('no readings: a 1-minute logger''s pace is learnt from its uploads',
  (select upload_s from private.inverter_alert_state where sn = '9001M'), 60);
select pg_temp.logins('ok', now(), now());
select public.email_sweep();
select pg_temp.eq('no readings: a 5-minute slave 62 minutes quiet beside a live master sends one email',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9001) and kind = 'logger_stale' and data->>'inverter' = 'Inverter 9001S'), 1);
select pg_temp.eq('no readings: its email says the slave''s last reading',
  (select (data->>'since')::bigint from public.email_queue where plant_id = pg_temp.pid(9001) and kind = 'logger_stale'), pg_temp.dev(pg_temp.now_k(0), 5, 62));
select pg_temp.eq('no readings: a live plant sends no plant-wide email', pg_temp.sent(9001, 'logger_stale'), 1);
select pg_temp.eq('no readings: a 1-minute logger 62 minutes quiet beside a 5-minute one sends one email for it',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9006) and kind = 'logger_stale' and data->>'inverter' = 'Inverter 9006M'), 1);
select pg_temp.eq('no readings: the plant still reports through the other logger: no plant-wide email',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9006) and kind = 'logger_stale' and not data ? 'inverter'), 0);
select pg_temp.eq('no readings: a 5-minute logger 10 minutes quiet sends nothing',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9006) and kind = 'logger_stale' and data->>'inverter' = 'Inverter 9006S'), 0);
select pg_temp.eq('no readings: a plant whose 1-minute logger is 62 minutes quiet sends one email', pg_temp.sent(9007, 'logger_stale'), 1);
select pg_temp.eq('no readings: a plant quiet as a whole sends no per-inverter email as well',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9007) and kind = 'logger_stale' and data ? 'inverter'), 0);
select public.email_sweep();
select pg_temp.eq('no readings: a second sweep sends no second email',
  (select count(*)::int from public.email_queue where kind = 'logger_stale' and plant_id in (pg_temp.pid(9001), pg_temp.pid(9007))), 2);
-- The next minute both come back: Readings back on that first new reading, paired.
do $$ declare ts bigint := pg_temp.now_k(-1); begin
  perform pg_temp.r_at(9001, ts, 'M', 239.3, ts - 20);
  perform pg_temp.r_at(9001, ts, 'S', 238.7, ts - 20);
  perform pg_temp.r_at(9006, ts, 'M', 239.3, ts - 20);
  perform pg_temp.r_at(9007, ts, 'M', 239.3, ts - 320);
  perform pg_temp.step_at(ts);
end $$;
select pg_temp.eq('no readings: the slave''s first new reading sends Readings back, paired, with its time',
  (select count(*)::int from public.email_queue b join public.email_queue d on d.key = b.pair_key
    where b.plant_id = pg_temp.pid(9001) and b.kind = 'logger_back' and b.data->>'inverter' = 'Inverter 9001S'
      and (b.data->>'at')::bigint = pg_temp.now_k(-1) - 20), 1);
select pg_temp.eq('no readings: a whole plant''s first new reading sends one Readings back, paired',
  (select count(*)::int from public.email_queue b join public.email_queue d on d.key = b.pair_key
    where b.plant_id = pg_temp.pid(9007) and b.kind = 'logger_back' and not b.data ? 'inverter'), 1);
select pg_temp.eq('no readings: the fast logger''s first new reading sends its Readings back',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9006) and kind = 'logger_back' and data->>'inverter' = 'Inverter 9006M'), 1);
-- A clock fix: the slave's next device time only 30 s on. Not its pace: it stays 5 minutes.
do $$ declare ts bigint := pg_temp.now_k(-2); begin
  perform pg_temp.r_at(9001, ts, 'M', 239.3, ts - 20);
  perform pg_temp.r_at(9001, ts, 'S', 238.7, pg_temp.now_k(-1) - 20 + 30);
  perform pg_temp.step_at(ts);
end $$;
select pg_temp.eq('no readings: a 30 s step in device time is a clock fix, not the pace',
  (select upload_s from private.inverter_alert_state where sn = '9001S'), 300);
delete from public.email_queue where plant_id = pg_temp.pid(9006) and kind like 'logger%';
-- SOLAR-458: plant 9006 was stopped (no longer chosen), then chosen again: it gets the same
-- wait from the start before No readings (billing.readings_start, 0256).
select billing.set_chosen_plants((select id from billing.accounts where user_id = '00000000-0000-0000-0000-000000009006'),
                                 '{}', now() - interval '2 hours') \g /dev/null
-- Since 0277 stopping queues its history for deletion and refuses a re-choose until it is done:
-- the delete run has finished.
delete from private.history_delete_queue where plant_id = pg_temp.pid(9006);
delete from public.readings where plant_id = pg_temp.pid(9006);
update private.plant_alert_state set last_dev = pg_temp.now_k(120), new_ts = pg_temp.now_k(120), stale = false where plant_id = pg_temp.pid(9006);
update private.inverter_alert_state set last_dev = pg_temp.now_k(120), new_ts = pg_temp.now_k(120), stale = false where plant_id = pg_temp.pid(9006);
select billing.set_chosen_plants((select id from billing.accounts where user_id = '00000000-0000-0000-0000-000000009006'),
                                 array[pg_temp.pid(9006)], now()) \g /dev/null
select pg_temp.eq('no readings: choosing the plant again starts its wait now',
  (select started_at from private.plant_alert_state where plant_id = pg_temp.pid(9006)), extract(epoch from now())::bigint);
select pg_temp.logins('ok', now(), now());
select public.email_sweep();
select pg_temp.eq('no readings: a plant started a minute ago sends nothing', pg_temp.sent(9006, 'logger_stale'), 0);
-- The first reading lands from the master; the 5-minute slave has not sent yet.
update private.plant_alert_state set last_dev = pg_temp.now_k(0) - 30, new_ts = pg_temp.now_k(0) where plant_id = pg_temp.pid(9006);
update private.inverter_alert_state set last_dev = pg_temp.now_k(0) - 30, new_ts = pg_temp.now_k(0) where plant_id = pg_temp.pid(9006) and sn = '9006M';
select public.email_sweep();
select pg_temp.eq('no readings: an inverter not heard from since a minute-old start sends nothing', pg_temp.sent(9006, 'logger_stale'), 0);
-- 61 minutes after the start (now() is fixed in a transaction, so the start is back-dated)
update private.plant_alert_state set started_at = started_at - 3660 where plant_id = pg_temp.pid(9006);
select public.email_sweep();
select pg_temp.eq('no readings: a 5-minute slave quiet 61 minutes after the start sends one email',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9006) and kind = 'logger_stale' and data->>'inverter' = 'Inverter 9006S'), 1);
-- the whole plant
update private.plant_alert_state set last_dev = pg_temp.now_k(31), new_ts = pg_temp.now_k(50) where plant_id = pg_temp.pid(9006);
select public.email_sweep();
select pg_temp.eq('no readings: a plant 50 minutes quiet sends no plant-wide email',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9006) and kind = 'logger_stale' and not data ? 'inverter'), 0);
update private.plant_alert_state set new_ts = pg_temp.now_k(62) where plant_id = pg_temp.pid(9006);
select public.email_sweep();
select pg_temp.eq('no readings: a plant 62 minutes quiet after the start sends one email, with its last reading',
  (select count(*)::int from public.email_queue where plant_id = pg_temp.pid(9006) and kind = 'logger_stale' and not data ? 'inverter'
      and (data->>'since')::bigint = pg_temp.now_k(31)), 1);

-- ---- SunSynk down -----------------------------------------------------------------------
-- SOLAR-727: down after two failed rounds (nothing good for 2 minutes), back on the first
-- run it is not down. One login failing, the others not tried (as with two users, one down).
select pg_temp.logins('ok', now() - interval '1 hour', now() - interval '1 hour', '%');  -- every local login, rolled back
-- A round skipped, so the last good try is 5 minutes old, then one failed round: not down.
select pg_temp.logins('vendor', now(), now() - interval '5 minutes', 'w9001');
update plants.logins set vendor_n = 1 where username = 'w9001';
select public.email_sweep();
select pg_temp.eq('SunSynk down: one failed round after a skipped one is not down', (select down from plants.brand_state where brand = 'sunsynk'), false);
select public.login_outcomes(jsonb_build_array(jsonb_build_object('account', id, 'outcome', 'vendor'))) from plants.logins where username = 'w9001';
select pg_temp.eq('SunSynk down: a second failed round in a row counts two', (select vendor_n from plants.logins where username = 'w9001'), 2);
select public.email_sweep();
select pg_temp.eq('SunSynk down: the only login failing two rounds is reported', (select down from plants.brand_state where brand = 'sunsynk'), true);
select pg_temp.eq('SunSynk down: one SunSynk is down to its owner',
  (select count(*)::int from public.email_queue where kind = 'brand_down' and user_id = '00000000-0000-0000-0000-000000009001'), 1);
-- Two logins tried, one failing: that login's trouble, not SunSynk's. Back at once.
select pg_temp.logins('ok', now(), now(), 'w9002');
select public.login_outcomes(jsonb_build_array(jsonb_build_object('account', id, 'outcome', 'ok'))) from plants.logins where username = 'w9002';
select pg_temp.eq('SunSynk down: a good round ends the run', (select vendor_n from plants.logins where username = 'w9002'), 0);
select public.email_sweep();
select pg_temp.eq('SunSynk down: one of two logins failing is not SunSynk down', (select down from plants.brand_state where brand = 'sunsynk'), false);
select pg_temp.eq('SunSynk down: one SunSynk is back to the owner told it was down, on the first run not down',
  (select count(*)::int from public.email_queue where kind = 'brand_back' and user_id = '00000000-0000-0000-0000-000000009001'), 1);

do $$ begin raise notice 'all % checks passed', (select count(*) from pg_temp.t_passed); end $$;
rollback;
