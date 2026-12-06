#!/usr/bin/env node
// SOLAR-790 step 4: rollup_old_days leaves a raw day while agg_minute still holds minutes of it
// (agg_minute_rollup reads those raw rows to tell which inverter read a refilled minute); once the
// minutes are rolled up, the day is rolled up and dropped. LOCAL database only, at the newest
// migration (STATE_DB_URL, local-db.mjs). Refuses a database with a lease or a roll-up under way.
// Its rows are removed. Exit 0: all held.
import { psql } from './local-db.mjs';

const P = 'rawwait-790';
const sql = (q) => psql(q, ['-At']);
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
let id = null;
let DAY = null;
let DAY2 = null;
const clean = () => sql(`${id ? `delete from public.agg_minute where plant_id = ${id}; delete from public.plant_config where plant_id = ${id};
  delete from public.config_changes where plant_id = ${id}; delete from plants.now where plant = ${id};
  delete from public.inverter_history where plant_id = ${id}; delete from public.inverter_history_5m where plant_id = ${id};
  delete from plants.plants where id = ${id};` : ''}
  ${DAY ? `delete from private.rollup_progress where part_name = '${DAY}'; delete from private.partitions_dropped where partition_name = '${DAY}';
  drop table if exists public.${DAY};` : ''}
  ${DAY2 ? `delete from private.rollup_progress where part_name = '${DAY2}'; delete from private.partitions_dropped where partition_name = '${DAY2}';
  drop table if exists public.${DAY2};` : ''}`);
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const one = (q, what = q) => must(sql(q), what);
// the drop takes its locks without waiting, so an autovacuum of agg_minute (left by the tests before)
// holds it off and the drop is left for the next run, as in prod; a lock that waits makes autovacuum
// step aside (it cancels itself for a waiter), so take one first and let go, then one call drops
const calmDrop = () => one(`begin; set local lock_timeout = '60s'; lock table public.agg_minute in share mode; commit;`, 'agg_minute lock');

if (one(`select (select count(*) from private.jobs_lease) + (select count(*) from private.rollup_progress)`) !== '0') {
  console.error('not a fresh database: a lease or a roll-up under way'); process.exit(1);
}
// two days back, the older first, with no minutes and no raw day of any plant: minutes another test
// left would hold the raw day (a full test:state run failed once on that); nor a day with a drop record
const BACK = one(`select min(b) from generate_series(40, 60) b
  where not exists (select 1 from public.agg_minute m
                     where m.ts >= extract(epoch from ((now() at time zone 'UTC')::date - b - 1)::timestamp at time zone 'UTC')
                       and m.ts < extract(epoch from ((now() at time zone 'UTC')::date - b + 1)::timestamp at time zone 'UTC'))
    and to_regclass('public.readings_d' || to_char((now() at time zone 'UTC')::date - b, 'YYYYMMDD')) is null
    and to_regclass('public.readings_d' || to_char((now() at time zone 'UTC')::date - b - 1, 'YYYYMMDD')) is null
    and not exists (select 1 from private.partitions_dropped d
                     where d.partition_name in ('readings_d' || to_char((now() at time zone 'UTC')::date - b, 'YYYYMMDD'),
                                                'readings_d' || to_char((now() at time zone 'UTC')::date - b - 1, 'YYYYMMDD')))`);
if (!BACK) { console.error('no free pair of days 40-61 back'); process.exit(1); }
DAY = one(`select 'readings_d' || to_char((now() at time zone 'UTC')::date - ${BACK}, 'YYYYMMDD') from private.ensure_day_partition('readings', (now() at time zone 'UTC')::date - ${BACK})`);
const lo = one(`select extract(epoch from ((now() at time zone 'UTC')::date - ${BACK})::timestamp at time zone 'UTC')::bigint`);
const rawDay = () => one(`select to_regclass('public.${DAY}') is not null`) === 't';

id = one(`select plants.plant_for('sunsynk', '${P}')`);
one(`select public.plant_config_seed('[{"plant_id": ${id}, "timezone": "Africa/Johannesburg"}]') \\g /dev/null
  set session_replication_role = replica;   -- plant_row_guard drops a minute of a plant nobody links
  insert into public.agg_minute (plant_id, ts, pv_w) values (${id}, ${lo} + 3600, 1);
  set session_replication_role = origin;`, 'setup');

one('call private.rollup_old_days(31)');
check(rawDay() && one(`select count(*) from private.rollup_progress where part_name = '${DAY}'`) === '0',
  'a raw day with minutes not yet rolled up: kept, not registered');
// main's code registers and drops it here; agg_minute_rollup then rolls up the minutes
one(`select private.agg_minute_rollup(31)`);
check(one(`select count(*) from public.agg_minute where plant_id = ${id}`) === '0', 'agg_minute_rollup takes the minutes');
calmDrop();
one('call private.rollup_old_days(31)');
check(!rawDay(), 'then rollup_old_days takes the raw day');
// a raw day registered first, then a History refill banks a minute of it
DAY2 = one(`select 'readings_d' || to_char((now() at time zone 'UTC')::date - ${BACK} - 1, 'YYYYMMDD') from private.ensure_day_partition('readings', (now() at time zone 'UTC')::date - ${BACK} - 1)`);
const raw2 = () => one(`select to_regclass('public.${DAY2}') is not null`) === 't';
one(`call private.rollup_old_days(31, '0 seconds')`);
check(raw2() && one(`select count(*) from private.rollup_progress where part_name = '${DAY2}'`) === '1', 'a second raw day: registered, not yet rolled up');
one(`set session_replication_role = replica; insert into public.agg_minute (plant_id, ts, pv_w) values (${id}, ${lo} - 86400 + 3600, 1)`);
one('call private.rollup_old_days(31)');
check(raw2(), 'a minute banked after it was registered: the raw day is kept');
one(`select private.agg_minute_rollup(31)`);
calmDrop();
one('call private.rollup_old_days(31)');
check(!raw2(), 'once the minute is rolled up, the raw day goes');
// inverter history past 8 days: a slot rolled up from a partial fetch, then retries; values merge, none lost
const old5 = one(`select ((extract(epoch from now())::bigint - 10 * 86400) / 300) * 300`);
const ins = (rows) => one(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, ac_c, vac_v) values ${rows}`);
const row5 = () => one(`select n || '|' || ac_max || '|' || vac_min || '|' || vac_last from public.inverter_history_5m where plant_id = ${id} and sn = 'rw1' and ts = ${old5}`);
ins(`(${id}, 'rw1', ${old5}, 30, 230)`);
one(`select public.q_prune_inverter_history(${id})`);
ins(`(${id}, 'rw1', ${old5}, 30, 230), (${id}, 'rw1', ${old5} + 60, 40, 228), (${id}, 'rw1', ${old5} + 120, 35, 231)`);
one(`select public.q_prune_inverter_history(${id})`);
check(row5() === '3|40|228|231', `a retry with more minutes is merged into the partial 5-minute row (${row5()})`);
ins(`(${id}, 'rw1', ${old5}, null, null), (${id}, 'rw1', ${old5} + 60, null, null), (${id}, 'rw1', ${old5} + 120, null, null), (${id}, 'rw1', ${old5} + 180, null, null)`);
one(`select public.q_prune_inverter_history(${id})`);
check(row5() === '4|40|228|231', `a longer retry with no temperatures or volts keeps them (${row5()})`);
one(`delete from public.inverter_history_5m where plant_id = ${id}; delete from public.agg_5m where plant_id = ${id}`);
must(clean(), 'clean-up');
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
