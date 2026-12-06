-- The day's peak (SOLAR-676, 0278): the top moment, not the top 5-minute average. Ties go to the
-- earliest. api_day (SOLAR-717): the peaks and the slots from one read, one array per series.
-- SOLAR-790 step 3: read from the 5-minute blocks (plants.inverter_5m, plants.plant_5m); a slot
-- without a top moment (history summed into blocks) gives its average as its peak.
-- Needs the local database at the latest migration. Runs in one transaction, rolled back.
-- Exit code decides: any wrong case raises.
\set ON_ERROR_STOP 1
begin;
-- made-up readings for a plant nobody is linked to: past the plant_row_guard trigger
set local session_replication_role = replica;
create temp table t(step text, got text, want text);
-- one inverter's block (sn 'A', or '' for history summed into blocks) and the plant's row; watts in,
-- stored as Wh over the 300 s; a null peak: no plant row peak
create function pg_temp.blk(p bigint, ts bigint, sn text, live boolean, pv real, home real, grid real, soc real,
                            pv_max real, pv_s int, home_max real, home_s int, grid_max real, grid_s int) returns void
language sql as $f$
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh, batt_pos_wh, batt_neg_wh, soc_last, voted_s, grid_off_s)
  values (p, ts, sn, 300, case when live then 300 else 0 end, pv / 12, home / 12, greatest(grid, 0) / 12, greatest(-grid, 0) / 12, 0, 0, soc, 300, 0);
  insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s, pv_max_w, pv_max_s, load_max_w, load_max_s, grid_max_w, grid_max_s)
  values (p, ts, 300, greatest(grid, 0) / 12, greatest(-grid, 0) / 12, 300, 0, pv_max, pv_s, home_max, home_s, grid_max, grid_s);
$f$;
do $$
declare
  p bigint := 990676;
  d1 date := '2026-01-10'; d2 date := '2026-01-11'; d3 date := '2026-01-13';
  lo1 bigint := public.day_start_epoch_tz(d1, 'Africa/Johannesburg');
  lo2 bigint := public.day_start_epoch_tz(d2, 'Africa/Johannesburg');
  lo3 bigint := public.day_start_epoch_tz(d3, 'Africa/Johannesburg');
  pk jsonb;
  r jsonb;
begin
  -- day 1, read live: a steady 9 kW at 08:50 (the top 5-minute average); a slot averaging 3116 W
  -- at 14:00 with an 11.58 kW moment at 14:02; home 5 kW at 10:50 and at 12:00; grid 4 kW at 03:02
  perform pg_temp.blk(p, lo1 + (8 * 60 + 50) * 60, 'A', true, 9000, 1000, 0, 50, 9000, 0, 1000, 0, 0, 0);
  perform pg_temp.blk(p, lo1 + 14 * 3600, 'A', true, 3116, 1000, 0, 50, 11580, 120, 1000, 0, 0, 0);
  perform pg_temp.blk(p, lo1 + (10 * 60 + 50) * 60, 'A', true, 500, 5000, 3000, 50, 500, 0, 5000, 0, 3000, 0);
  perform pg_temp.blk(p, lo1 + 12 * 3600, 'A', true, 500, 5000, 100, 50, 500, 0, 5000, 0, 100, 0);
  perform pg_temp.blk(p, lo1 + 3 * 3600, 'A', true, 0, 800, 2000, 50, 0, 0, 900, 0, 4000, 120);

  r := public.api_day(d1, p);
  pk := r -> 'peak';
  insert into t values ('solar is the top moment', pk #>> '{pv,w}' || ' at ' || (pk #>> '{pv,time}'), '11580 at 14:02');
  insert into t values ('home tie goes to the earliest', pk #>> '{load,w}' || ' at ' || (pk #>> '{load,time}'), '5000 at 10:50');
  insert into t values ('grid at its moment', pk #>> '{grid,w}' || ' at ' || (pk #>> '{grid,time}'), '4000 at 03:02');
  insert into t values ('a slot a value, 00:00 to 23:55', jsonb_array_length(r -> 'pv')::text || ' ' || jsonb_array_length(r -> 'soc'), '288 288');
  insert into t values ('no reading: null', (r -> 'pv' -> 0)::text || ' ' || (r -> 'soc' -> 0)::text, 'null null');
  insert into t values ('a slot is its block''s average', (r -> 'pv' -> 106)::text || ' ' || (r -> 'pv' -> 168)::text, '9000 3116');
  insert into t values ('grid and home of a slot', (r -> 'grid' -> 36)::text || ' ' || (r -> 'load' -> 36)::text, '2000 800');
  insert into t values ('the poller''s slots are not the cloud''s', (r -> 'est')::text, '[]');

  -- day 2: two live slots and one from the brand's history (summed, no top moment): the top
  -- moment wins over the history slot's average
  perform pg_temp.blk(p, lo2 + 9 * 3600, 'A', true, 5000, 400, 0, 50, 7000, 0, 600, 0, 20, 0);
  perform pg_temp.blk(p, lo2 + 12 * 3600 + 1800, 'A', true, 6000, 700, 0, 50, 6500, 0, 1200, 0, -5, 0);
  perform pg_temp.blk(p, lo2 + 15 * 3600, '', false, 6800, 300, 0, 50, null, null, null, null, null, null);
  r := public.api_day(d2, p);
  pk := r -> 'peak';
  insert into t values ('solar from the top moment', pk #>> '{pv,w}' || ' at ' || (pk #>> '{pv,time}'), '7000 at 09:00');
  insert into t values ('home from the top moment', pk #>> '{load,w}' || ' at ' || (pk #>> '{load,time}'), '1200 at 12:30');
  insert into t values ('288 slots', jsonb_array_length(r -> 'pv')::text || ' ' || (r -> 'pv' -> 108)::text || ' ' || (r -> 'pv' -> 180)::text, '288 5000 6800');
  insert into t values ('the history slot is the cloud''s', (r -> 'est')::text, '[180]');

  -- day 3: history only: the peak is the top slot's average, at its start
  perform pg_temp.blk(p, lo3 + 10 * 3600, '', false, 2500, 300, 0, 50, null, null, null, null, null, null);
  perform pg_temp.blk(p, lo3 + 11 * 3600, '', false, 1500, 300, 0, 50, null, null, null, null, null, null);
  r := public.api_day(d3, p);
  insert into t values ('history only: the top slot''s average', r #>> '{peak,pv,w}' || ' at ' || (r #>> '{peak,pv,time}'), '2500 at 10:00');

  -- SOLAR-821: the battery + = charging, as every figure: a block charging 1.2 kW (stored as the
  -- inverter's sign says: by default + = discharging, so in batt_neg_wh) while its charge rises
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, batt_pos_wh, batt_neg_wh, soc_last, voted_s, grid_off_s)
  values (p, lo3 + 12 * 3600, 'A', 300, 300, 200, 50, 0, 100, 40, 300, 0),
         (p, lo3 + 12 * 3600 + 300, 'A', 300, 300, 200, 50, 0, 100, 45, 300, 0);
  r := public.api_day(d3, p);
  insert into t values ('charging is +, and the charge rises', (r -> 'batt' -> 144)::text || ' ' || (r -> 'soc' -> 144)::text || ' ' || (r -> 'soc' -> 145)::text, '1200 40 45');

  -- a day with nothing: no peak, no slots
  r := public.api_day('2026-01-12', p);
  insert into t values ('empty day', (r - 'split')::text, '{"date": "2026-01-12", "approx": true}');
  insert into t values ('empty day: no Where it went', (r -> 'split')::text, 'null');
end $$;
select step, got, want, case when got is not distinct from want then 'ok' else 'WRONG' end as result from t;
do $$ begin
  if exists (select 1 from t where got is distinct from want) then raise exception 'day-peak tests failed'; end if;
  raise notice 'all % checks passed', (select count(*) from t);
end $$;
rollback;
