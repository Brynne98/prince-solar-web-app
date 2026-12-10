-- Silent inverter tests (SOLAR-555, 0202). A plant with two inverters; the master stops
-- reporting partway through today, so the newest minute holds the slave only. Needs the
-- local database at the latest migration. Runs inside one transaction, then rolls it back.
--   psql "$DB_URL" -v ON_ERROR_STOP=1 -f scripts/sql/silent-inverter-tests.sql
-- Exit code decides: any wrong case raises.
\set QUIET on
begin;
-- the day partitions of the last week (a fresh database has them only from today: the rows
-- here reach back past midnight UTC); rolled back with the rest
select count(private.ensure_day_partition(t, d::date)) from unnest(array['readings', 'strings']) t,
       generate_series(current_date - 7, current_date, interval '1 day') d \g /dev/null
create temp table fails (n serial, what text);
create temp table checks (n serial);
create function pg_temp.eq(label text, got anyelement, want anyelement) returns void language plpgsql as $$
begin
  insert into pg_temp.checks default values;
  if got is distinct from want then insert into pg_temp.fails (what) values (format('%s: got %s, want %s', label, got, want)); end if;
end $$;

-- Plant 9555001: master M555 silent for the last 12 minutes, slave S555 in every minute.
-- G555 is a ghost: known, but its last row is 3 days old (outside the 2-day window), so
-- it is not listed.
-- Yesterday at the same clock time: master 20.0, slave 15.0 kWh made.
create temp table fx as
  select '00000000-0000-0000-0000-000000000555'::uuid as u, plants.plant_for('sunsynk', '9555001') as p,
         -- the newest minute: now, but at least 30 min into the local day
         greatest((extract(epoch from now())::bigint / 60) * 60,
                  public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg') + 1800) as t;
grant select on fx to authenticated;

-- An owner on a paid Home plan with the plant chosen, from a day back (0252): with no plan
-- or seat, a plant is not read and its readings are refused.
create function pg_temp.owner(u uuid, p bigint, name text) returns void language plpgsql as $$
declare at timestamptz := now() - interval '1 day'; a uuid; l uuid := gen_random_uuid(); pr billing.prices;
begin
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

insert into auth.users (id, email) select u, 'silent@t.test' from fx;
insert into public.plant_config (plant_id) select p from fx;
select pg_temp.owner(u, p, 'Silent') from fx \g /dev/null
insert into private.inverters (sn, plant_id) select s, p from fx, unnest(array['M555', 'S555', 'G555']) s;
insert into private.meta (sn, alias, plant_id) select s, s, p from fx, unnest(array['M555', 'S555', 'G555']) s;

-- today: master minutes t-20 .. t-12, slave t-20 .. t; day totals rise each minute
insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, grid_w, batt_w, batt_soc,
                             pv_today_kwh, load_today_kwh, grid_import_today_kwh, grid_volt_v)
select p, sn, t - m * 60, false,
       to_char(to_timestamp(t - m * 60) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
       '1', w, 500, 0, 0, 80,
       base - (m - upto) * 0.1, 10 - (m - upto) * 0.1, 0, 230
  from fx, (values ('M555', 9000, 24.7, 12), ('S555', 3000, 19.2, 0)) v(sn, w, base, upto),
       generate_series(v.upto, 20) m;
-- yesterday: one row each a minute before the same clock time; the ghost's only row is
-- 3 days back
insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, pv_today_kwh, load_today_kwh, grid_import_today_kwh)
select p, sn, t - d * 86400 - 60, false,
       to_char(to_timestamp(t - d * 86400 - 60) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
       '1', 1000, kwh, 5, 0
  from fx, (values ('M555', 20.0, 1), ('S555', 15.0, 1), ('G555', 7.0, 3)) v(sn, kwh, d);

-- Plant 9555002: Y555 silent since yesterday 23:00 local (30.0 kWh made yesterday),
-- L555 in every minute today (12.0 kWh made so far).
create temp table fy as
  select '00000000-0000-0000-0000-000000000556'::uuid as u, plants.plant_for('sunsynk', '9555002') as p, t,
         public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg') - 3600 as y
    from fx;
insert into auth.users (id, email) select u, 'silent2@t.test' from fy;
insert into public.plant_config (plant_id) select p from fy;
select pg_temp.owner(u, p, 'Silent 2') from fy \g /dev/null
insert into private.inverters (sn, plant_id) select s, p from fy, unnest(array['Y555', 'L555']) s;
insert into private.meta (sn, alias, plant_id) select s, s, p from fy, unnest(array['Y555', 'L555']) s;
insert into public.readings (plant_id, sn, ts, carried, device_time, status, pv_w, load_w, batt_w, batt_soc,
                             pv_today_kwh, load_today_kwh, batt_chg_today_kwh, grid_import_today_kwh)
select p, sn, ts, false, to_char(to_timestamp(ts) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'),
       '1', 2000, 500, 0, 80, kwh, 20, 5, 1
  from fy, lateral (values ('Y555', y - 1800, 29.5), ('Y555', y, 30.0),
                           ('L555', t - 1200, 11.5), ('L555', t, 12.0)) v(sn, ts, kwh);

do $$
declare
  p bigint := (select p from fx); t bigint := (select t from fx);
  ov jsonb; iv jsonb; ps jsonb; m jsonb; s jsonb;
begin
  -- the minutes' 5-minute blocks, as the poll builds them (Equipment shares today by them, SOLAR-715)
  perform plants.spans_seen(p, sn, t - 1200, t) from unnest(array['M555', 'S555']) sn;
  perform plants.blocks_build(p, t - 1500, t + 60);
  perform plants.now_save(p, to_timestamp(t));
  ov := public.api_overview(p);
  iv := public.api_inverters(p);   -- Equipment's list (SOLAR-716), as an older app asks for it
  perform pg_temp.eq('overview: 2 inverters listed', jsonb_array_length(iv), 2);
  m := (select i from jsonb_array_elements(iv) i where i->>'sn' = 'M555');
  s := (select i from jsonb_array_elements(iv) i where i->>'sn' = 'S555');
  perform pg_temp.eq('overview: master readAt is its last row, 12 min old', (m->>'readAt')::bigint, t - 720);
  perform pg_temp.eq('overview: slave readAt is the newest minute', (s->>'readAt')::bigint, t);
  -- SOLAR-715: each inverter's home use today is its share of the plant's, by its own blocks: the
  -- master keeps the share of its minutes before it went quiet, and the rows add up to the plant's
  -- before 00:30 local the fixture's minutes (t at least 00:30) are still to come, and no block is
  -- built for time to come (plants.blocks_build): the master's share is not known yet (SOLAR-846)
  if t <= extract(epoch from now())::bigint then
    perform pg_temp.eq('overview: master keeps its share of today''s home use', (m->'load'->>'today')::numeric > 0, true);
  else
    raise notice 'skip  master''s share of today''s home use: its minutes are still to come before 00:30 local';
  end if;
  perform pg_temp.eq('overview: the inverters'' home use adds up to the plant''s',
    (m->'load'->>'today')::numeric + (s->'load'->>'today')::numeric, round((ov->'state'->'figures'->'today'->>'load')::numeric, 1));
  perform pg_temp.eq('overview: live solar is the slave alone', (ov->'state'->'live'->>'pv')::numeric, 3000::numeric);
  perform pg_temp.eq('overview: ghost not listed', (select count(*) from jsonb_array_elements(iv) i where i->>'sn' = 'G555')::int, 0);

  perform set_config('request.jwt.claims', json_build_object('sub', (select u from fx), 'role', 'authenticated')::text, true);
  ps := (select e from jsonb_array_elements(public.api_plant_states()) e where (e->>'id')::bigint = p);
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.eq('plant states: 2 inverters, the ghost left out', (ps->'state'->>'total')::int, 2::int);
  perform pg_temp.eq('plant states: the master 12 min silent is late (SOLAR-705 R1)', (ps->'state'->>'late')::int, 1);
  -- late under 15 min is still Live (SOLAR-806: Delayed from 15 min, scripts/sql/quiet-rule-tests.sql)
  perform pg_temp.eq('plant states: so the plant is still Live', ps->'state'->>'status', 'live');

  -- silent since yesterday 23:00: listed and offline, adds nothing to today
  p := (select fy.p from fy);
  perform plants.now_save(p, to_timestamp(t));
  ov := public.api_overview(p);
  iv := public.api_equipment(p)->'inverters';
  m := (select i from jsonb_array_elements(iv) i where i->>'sn' = 'Y555');
  perform pg_temp.eq('since yesterday: 2 inverters listed', jsonb_array_length(iv), 2);
  perform pg_temp.eq('since yesterday: readAt is yesterday 23:00', (m->>'readAt')::bigint, (select y from fy));
  perform pg_temp.eq('since yesterday: reads offline (over 15 min old)', (m->>'readAt')::bigint < t - 900, true);
  perform pg_temp.eq('since yesterday: its card made today is none, not yesterday''s (D1)', m->'pv'->>'today', null::text);
  perform pg_temp.eq('since yesterday: its card used today is none', m->'load'->>'today', null::text);
  perform pg_temp.eq('since yesterday: its card charged today is none', m->'battery'->>'todayCharged', null::text);
  perform pg_temp.eq('since yesterday: live solar is the live inverter alone', (ov->'state'->'live'->>'pv')::numeric, 2000::numeric);
  perform set_config('request.jwt.claims', json_build_object('sub', (select u from fy), 'role', 'authenticated')::text, true);
  ps := (select e from jsonb_array_elements(public.api_plant_states()) e where (e->>'id')::bigint = p);
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.eq('since yesterday: plant states 2 inverters', (ps->'state'->>'total')::int, 2::int);
  perform pg_temp.eq('since yesterday: one not reporting', (ps->'state'->>'notReporting')::int, 1);
end $$;

-- SOLAR-802: Equipment's figures are the server's. Plant 9555001: a battery on each inverter (no
-- module count: one each), the master 31.6 C, the slave 28.4 C at their newest rows; a 10 kWh pack;
-- the slave's string 1 made 1.5 + 1.25 kWh in today's blocks while its counter says 9.9
do $$
declare
  p bigint := (select p from fx); t bigint := (select t from fx);
  b jsonb; iv jsonb; ov jsonb;
begin
  update public.readings r set batt_temp_c = case r.sn when 'M555' then 31.6 else 28.4 end
   where r.plant_id = p and r.ts = (select max(x.ts) from public.readings x where x.plant_id = p and x.sn = r.sn);
  insert into public.strings (ts, sn, no, volt_v, current_a, power_w, today_kwh, plant_id) values (t, 'S555', 1, 300, 4, 1200, 9.9, p);
  insert into plants.string_5m (plant_id, ts, sn, no, covered_s, wh)
  values (p, t - t % 300 - 600, 'S555', 1, 300, 1500), (p, t - t % 300 - 300, 'S555', 1, 300, 1250),
         (p, public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg') - 300, 'S555', 1, 300, 4000);
  update public.plant_config set battery_kwh = 10 where plant_id = p;
  perform plants.now_save(p, to_timestamp(t));
  b := public.api_equipment(p)->'battery';
  iv := public.api_equipment(p)->'inverters';
  perform pg_temp.eq('SOLAR-802 an older app''s list is the same inverters', public.api_inverters(p), iv);
  perform pg_temp.eq('SOLAR-802 both sensors read', (b->>'sensorOff')::boolean, false);
  perform pg_temp.eq('SOLAR-802 per-inverter packs: modules', (b->>'modules')::int, 2);
  perform pg_temp.eq('SOLAR-802 per-inverter packs: packs', (b->>'packs')::int, 2);
  perform pg_temp.eq('SOLAR-802 per-inverter packs: both rows', b->'packSns', '["M555", "S555"]'::jsonb);
  perform pg_temp.eq('SOLAR-802 hottest pack read now, whole degrees', (b->>'temp')::numeric, 32::numeric);
  perform pg_temp.eq('SOLAR-802 pack temperature whole degrees', ((select i from jsonb_array_elements(iv) i where i->>'sn' = 'S555')->'battery'->>'temperature')::numeric, 28::numeric);
  perform pg_temp.eq('SOLAR-802 a string''s today is its blocks since midnight, not the counter',
    ((select i from jsonb_array_elements(iv) i where i->>'sn' = 'S555')->'pv'->'strings'->0->>'today')::numeric, 2.75);
  ov := public.api_overview(p);
  perform pg_temp.eq('SOLAR-802 stored kWh at 80% of 10 kWh', (ov->'state'->'live'->>'battStoredKwh')::numeric, 8.00);
  -- the warmest inverter now, picked on the reading: 40.4 and 40.2 C both show 40, the master is it
  insert into public.inverter_history (plant_id, sn, ts, ac_c)
  values (p, 'M555', t - 600, 40.4), (p, 'S555', t - 300, 40.2);
  perform pg_temp.eq('SOLAR-802 warmest inverter picked before rounding',
    (select string_agg(i->>'sn' || ':' || (i->'temp'->>'ac') || ':' || (i->'temp'->>'warmest'), ' ' order by i->>'sn')
       from jsonb_array_elements(public.api_inverter_history(null, p)->'inverters') i), 'M555:40:true S555:40:false');
  -- the master not reporting: the hottest is the slave's
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"not_reporting"') where plant = p;
  perform pg_temp.eq('SOLAR-802 a pack not reporting is not the hottest', (public.api_equipment(p)->'battery'->>'temp')::numeric, 28::numeric);
  -- SOLAR-899: one waiting for its first upload since a reconnect holds its old reading: not judged
  -- either, its strings not checked; the page still lists it as reading (only not_reporting is offline)
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"waiting"') where plant = p;
  perform pg_temp.eq('SOLAR-899 a pack waiting since a reconnect is not the hottest', (public.api_equipment(p)->'battery'->>'temp')::numeric, 28::numeric);
  perform pg_temp.eq('SOLAR-899 its state reaches the page', (select i->>'state' from jsonb_array_elements(public.api_equipment(p)->'inverters') i where i->>'sn' = 'M555'), 'waiting');
  perform pg_temp.eq('SOLAR-899 its strings are not checked', public.api_string_health(p)->'silent', '["M555"]'::jsonb);
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"on_time"') where plant = p;
  perform pg_temp.eq('SOLAR-899 ... on time: checked', public.api_string_health(p)->'silent', '[]'::jsonb);
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"not_reporting"') where plant = p;
  -- the slave's second bank at 50 C: the hottest, with its own word
  update public.readings set batt2_soc = 80, batt2_temp_c = 50 where plant_id = p and sn = 'S555';
  b := public.api_equipment(p)->'battery';
  perform pg_temp.eq('SOLAR-802 a second bank can be the hottest', (b->>'temp')::numeric || ' ' || (b->>'tempWord'), '50 hot');
  perform pg_temp.eq('SOLAR-828 both banks read: sensor fine', (b->>'sensorOff')::boolean, false);
  -- the second bank reads its charge but no temperature: its sensor is not reading
  update public.readings set batt2_temp_c = null where plant_id = p and sn = 'S555';
  perform pg_temp.eq('SOLAR-828 second bank without a temperature: sensor not reading',
    (public.api_equipment(p)->'battery'->>'sensorOff')::boolean, true);
  update public.readings set batt2_soc = null, batt2_temp_c = null where plant_id = p and sn = 'S555';
  perform pg_temp.eq('SOLAR-828 no second bank: sensor fine again', (public.api_equipment(p)->'battery'->>'sensorOff')::boolean, false);
  -- one shared pack: counted once, its rows under the inverter that reads the sensor
  update public.readings set batt_temp_c = -100 where plant_id = p and sn = 'M555';
  update public.plant_config set battery_banks = 'shared' where plant_id = p;
  b := public.api_equipment(p)->'battery';
  perform pg_temp.eq('SOLAR-802 shared pack: modules', (b->>'modules')::int, 1);
  perform pg_temp.eq('SOLAR-802 shared pack: one pack', (b->>'packs')::int, 1);
  perform pg_temp.eq('SOLAR-802 shared pack: under the sensor''s reader', b->'packSns', '["S555"]'::jsonb);
  perform pg_temp.eq('SOLAR-802 shared pack, its reader reads: sensor fine', (b->>'sensorOff')::boolean, false);
  -- a shared second bank: its reader sends volts but no charge this minute, a slave reads -100: not judged
  update public.readings set batt2_voltage_v = 52 where plant_id = p and sn = 'S555';
  update public.readings set batt2_soc = 70, batt2_temp_c = -100 where plant_id = p and sn = 'M555';
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"on_time"') where plant = p;
  perform pg_temp.eq('SOLAR-828 shared second bank, its reader without a charge: not judged',
    (public.api_equipment(p)->'battery'->>'sensorOff')::boolean, false);
  update public.readings set batt2_soc = null, batt2_temp_c = null, batt2_voltage_v = null where plant_id = p and sn in ('M555', 'S555');
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"not_reporting"') where plant = p;
  update public.readings set batt_temp_c = -100 where plant_id = p and sn = 'S555';
  perform pg_temp.eq('SOLAR-802 shared pack, no inverter reads a temperature: sensor not reading',
    (public.api_equipment(p)->'battery'->>'sensorOff')::boolean, true);
  update public.plant_config set battery_banks = 'per-inverter' where plant_id = p;
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"on_time"') where plant = p;
  update public.readings set batt_temp_c = 30 where plant_id = p and sn = 'M555';
  perform pg_temp.eq('SOLAR-802 separate packs, one reads none: sensor not reading',
    (public.api_equipment(p)->'battery'->>'sensorOff')::boolean, true);
  -- SOLAR-899: that one waiting since a reconnect: its old row raises no "sensor off"; its old heat no "hot"
  update plants.now set answer = jsonb_set(answer, '{inverters,S555,state}', '"waiting"') where plant = p;
  perform pg_temp.eq('SOLAR-899 a pack waiting since a reconnect: no sensor off from its old row',
    (public.api_equipment(p)->'battery'->>'sensorOff')::boolean, false);
  update public.readings set batt_temp_c = 70 where plant_id = p and sn = 'S555';
  b := public.api_equipment(p)->'battery';
  perform pg_temp.eq('SOLAR-899 ... nor hot from its old row', (b->>'temp')::numeric || ' ' || (b->>'tempWord'), '30 ' || plants.batt_temp_word(30));
  update plants.now set answer = jsonb_set(answer, '{inverters,S555,state}', '"on_time"') where plant = p;
  perform pg_temp.eq('SOLAR-899 ... reporting again: judged', (public.api_equipment(p)->'battery'->>'temp')::numeric, 70::numeric);
  -- SOLAR-926: a shared pack; the master reads -100 now, the slave's old row has a temperature but it
  -- is waiting since a reconnect: the pack's rows go under the master, the size stays as it was
  update public.plant_config set battery_banks = 'shared' where plant_id = p;
  update public.readings set batt_temp_c = -100 where plant_id = p and sn = 'M555';
  -- the slave reads the pack's second bank too: two packs, whichever inverter the rows go under; its
  -- size is the slave's (4 modules, 200 Ah), so the size checks below see it if the slave drops out
  update public.readings set batt2_soc = 80 where plant_id = p and sn = 'S555';
  update private.meta set number_of_batteries = 4, capacity_ah = 200 where sn = 'S555';
  b := public.api_equipment(p)->'battery';
  perform pg_temp.eq('SOLAR-926 shared pack: size, packs', (b->>'modules') || ' ' || (b->>'ah') || ' ' || (b->>'packs'), '4 200 2');
  perform pg_temp.eq('SOLAR-926 shared pack, both reading: under the slave that reads the sensor', b->'packSns', '["S555"]'::jsonb);
  update plants.now set answer = jsonb_set(answer, '{inverters,S555,state}', '"waiting"') where plant = p;
  perform pg_temp.eq('SOLAR-926 the slave waiting: its old row does not win the pick',
    (public.api_equipment(p)->'battery') - 'temp' - 'tempWord' - 'sensorOff', (b - 'temp' - 'tempWord' - 'sensorOff') || '{"packSns": ["M555"]}'::jsonb);
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"not_reporting"') where plant = p;
  perform pg_temp.eq('SOLAR-926 none reading: the last known pick and size',
    (public.api_equipment(p)->'battery') - 'temp' - 'tempWord' - 'sensorOff', b - 'temp' - 'tempWord' - 'sensorOff');
  update plants.now set answer = jsonb_set(answer, '{inverters,M555,state}', '"on_time"') where plant = p;
  update plants.now set answer = jsonb_set(answer, '{inverters,S555,state}', '"on_time"') where plant = p;
  update public.readings set batt2_soc = null where plant_id = p and sn = 'S555';
  update private.meta set number_of_batteries = null, capacity_ah = null where sn = 'S555';
  update public.plant_config set battery_banks = 'per-inverter' where plant_id = p;
end $$;

-- the window lookup for an inverter silent since yesterday, timed: under 5 ms is the aim,
-- but a timing depends on the machine, so it only prints; it is not a check
do $$
declare t0 timestamptz := clock_timestamp(); x bigint; ms numeric;
begin
  select rd.ts into x from public.readings rd
   where rd.sn = 'Y555' and rd.plant_id = (select p from fy)
     and rd.ts >= extract(epoch from now())::bigint - 2 * 86400 and rd.ts <= (select t from fx)
   order by rd.ts desc limit 1;
  ms := extract(epoch from clock_timestamp() - t0) * 1000;
  perform pg_temp.eq('window lookup found yesterday 23:00', x, (select y from fy));
  raise notice 'window lookup took % ms (aim: under 5)', round(ms, 2);
end $$;

\set QUIET off
-- the silent inverter's lookup over the 2-day window, as api_inverters runs it: one
-- probe on the sn_ts index
explain (analyze, costs off, timing off, summary on)
select rd.ts from public.readings rd, fy
 where rd.sn = 'Y555' and rd.plant_id = fy.p
   and rd.ts >= extract(epoch from now())::bigint - 2 * 86400 and rd.ts <= fy.t
 order by rd.ts desc limit 1;

do $$ begin
  if exists (select 1 from pg_temp.fails) then
    raise exception E'silent inverter tests failed:\n%', (select string_agg(what, E'\n' order by n) from pg_temp.fails);
  end if;
  raise notice 'all % checks passed', (select count(*) from pg_temp.checks);
end $$;
rollback;
