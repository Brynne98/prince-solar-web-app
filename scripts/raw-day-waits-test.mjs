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
const clean = () => sql(`${id ? `delete from public.agg_minute where plant_id = ${id}; delete from public.plant_config where plant_id = ${id};
  delete from public.config_changes where plant_id = ${id}; delete from plants.now where plant = ${id};
  delete from public.inverter_history where plant_id = ${id}; delete from public.inverter_history_5m where plant_id = ${id};
  delete from plants.plants where id = ${id};` : ''}
  ${DAY ? `delete from private.rollup_progress where part_name = '${DAY}'; delete from private.partitions_dropped where partition_name = '${DAY}';
  drop table if exists public.${DAY};` : ''}`);
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const one = (q, what = q) => must(sql(q), what);

if (one(`select (select count(*) from private.jobs_lease) + (select count(*) from private.rollup_progress)`) !== '0') {
  console.error('not a fresh database: a lease or a roll-up under way'); process.exit(1);
}
DAY = one(`select 'readings_d' || to_char((now() at time zone 'UTC')::date - 40, 'YYYYMMDD') from private.ensure_day_partition('readings', (now() at time zone 'UTC')::date - 40)`);
const lo = one(`select extract(epoch from ((now() at time zone 'UTC')::date - 40)::timestamp at time zone 'UTC')::bigint`);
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
one('call private.rollup_old_days(31)');
check(!rawDay(), 'then rollup_old_days takes the raw day');
// inverter history past 8 days: a slot rolled up from a partial fetch, then a retry with more minutes
const old5 = one(`select ((extract(epoch from now())::bigint - 10 * 86400) / 300) * 300`);
one(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, ac_c) values (${id}, 'rw1', ${old5}, 30)`);
one(`select public.q_prune_inverter_history(${id})`);
one(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, ac_c) values (${id}, 'rw1', ${old5}, 31), (${id}, 'rw1', ${old5} + 60, 40), (${id}, 'rw1', ${old5} + 120, 35)`);
one(`select public.q_prune_inverter_history(${id})`);
check(one(`select n || '|' || ac_max from public.inverter_history_5m where plant_id = ${id} and sn = 'rw1' and ts = ${old5}`) === '3|40',
  'a retry with more minutes replaces the partial 5-minute row');
one(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, ac_c) values (${id}, 'rw1', ${old5}, 99)`);
one(`select public.q_prune_inverter_history(${id})`);
check(one(`select n || '|' || ac_max from public.inverter_history_5m where plant_id = ${id} and sn = 'rw1' and ts = ${old5}`) === '3|40',
  'one with fewer minutes does not');
one(`delete from public.inverter_history_5m where plant_id = ${id}; delete from public.agg_5m where plant_id = ${id}`);
must(clean(), 'clean-up');
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
