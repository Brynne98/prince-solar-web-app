#!/usr/bin/env node
// SOLAR-790 plan 2: rollup_old_days makes no 5-minute copy (readings_5m and strings_5m are gone): a raw
// day past the line goes once every plant with rows in it has a block there; until then it waits in
// private.rollup_progress (the plants named), and over 24 h waiting raises. The plant feed's minutes go
// with the raw days (plan 3b). q_prune_inverter_history only deletes the history samples past 8 days.
// LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs). Refuses a database with a
// lease or a raw day waiting. Its rows are removed. Exit 0: all held.
import { psql } from './local-db.mjs';

const P = 'rawwait-790';
const sql = (q) => psql(q, ['-At']);
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
let id = null;
let DAY = null;
const clean = () => sql(`${id ? `delete from plants.feed_minute where plant_id = ${id}; delete from public.plant_config where plant_id = ${id};
  delete from public.config_changes where plant_id = ${id}; delete from plants.now where plant = ${id};
  delete from public.inverter_history where plant_id = ${id}; delete from plants.inverter_5m where plant_id = ${id};
  delete from plants.plants where id = ${id};` : ''}
  ${DAY ? `delete from private.rollup_progress where part_name = '${DAY}'; delete from private.partitions_dropped where partition_name = '${DAY}';
  drop table if exists public.${DAY};` : ''}`);
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const one = (q, what = q) => must(sql(q), what);

if (one(`select (select count(*) from private.jobs_lease) + (select count(*) from private.rollup_progress)`) !== '0') {
  console.error('not a fresh database: a lease or a roll-up under way'); process.exit(1);
}
// a day 40-60 back with no raw day of any plant, nor a drop record
const BACK = one(`select min(b) from generate_series(40, 60) b
  where to_regclass('public.readings_d' || to_char((now() at time zone 'UTC')::date - b, 'YYYYMMDD')) is null
    and not exists (select 1 from private.partitions_dropped d
                     where d.partition_name = 'readings_d' || to_char((now() at time zone 'UTC')::date - b, 'YYYYMMDD'))`);
if (!BACK) { console.error('no free day 40-60 back'); process.exit(1); }
DAY = one(`select 'readings_d' || to_char((now() at time zone 'UTC')::date - ${BACK}, 'YYYYMMDD') from private.ensure_day_partition('readings', (now() at time zone 'UTC')::date - ${BACK})`);
const lo = one(`select extract(epoch from ((now() at time zone 'UTC')::date - ${BACK})::timestamp at time zone 'UTC')::bigint`);
const rawDay = () => one(`select to_regclass('public.${DAY}') is not null`) === 't';
const waiting = () => one(`select coalesce((select array_to_string(redo, ',') from private.rollup_progress where part_name = '${DAY}'), 'none')`);

id = one(`select plants.plant_for('sunsynk', '${P}')`);
one(`select public.plant_config_seed('[{"plant_id": ${id}, "timezone": "Africa/Johannesburg"}]') \\g /dev/null
  set session_replication_role = replica;   -- plant_row_guard drops a reading of a plant nobody links
  insert into public.readings (plant_id, sn, ts, pv_w) values (${id}, 'rw1', ${lo} + 3600, 1), (${id}, 'rw2', ${lo} + 3600, 1);
  set session_replication_role = origin;`, 'setup');
one(`insert into plants.feed_minute (plant_id, ts, pv_w) values (${id}, ${lo} + 3600, 1)`);

// 1. no block of the plant that day: the raw day waits, the plant named; the feed's minutes go
one('call private.rollup_old_days(31)');
check(rawDay() && waiting() === id && one(`select count(*) from plants.feed_minute where plant_id = ${id}`) === '0',
  `a raw day whose plant has no block there: kept, waiting for plant ${waiting()}; the feed's minutes of it go`);
check(one(`select count(*) from pg_class where relname in ('readings_5m', 'strings_5m') and relnamespace = 'public'::regnamespace`) === '0',
  'no 5-minute copy table');
// 2. over 24 h waiting: raises, naming the day and the plant
one(`update private.rollup_progress set created_at = now() - interval '25 hours' where part_name = '${DAY}'`);
const late = sql('call private.rollup_old_days(31)');
check(late.status !== 0 && late.stderr.includes(DAY) && late.stderr.includes(id), `waiting over 24 h raises: ${late.stderr.trim().split('\n')[0]}`);
// 3a. one inverter's block only: the other's raw day still waits
one(`update private.rollup_progress set created_at = now() where part_name = '${DAY}'`);
one(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) values (${id}, ${lo} + 3600, 'rw1', 60, 60)`);
one('call private.rollup_old_days(31)');
check(rawDay() && waiting() === id, `one of two inverters with a block: the raw day still waits (${waiting()})`);
// 3. the other inverter's block built: the raw day goes, its wait and the drop recorded
one(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) values (${id}, ${lo} + 3600, 'rw2', 60, 60)`);
one('call private.rollup_old_days(31)');
check(!rawDay() && waiting() === 'none' && one(`select rows_dropped from private.partitions_dropped where partition_name = '${DAY}'`) === '2',
  'every inverter with a block there: the raw day dropped, no wait left, 2 rows recorded');
// 4. the inverters' history past 8 days: deleted, no copy (the blocks hold it)
const old5 = one(`select ((extract(epoch from now())::bigint - 10 * 86400) / 300) * 300`);
one(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, ac_c, vac_v) values (${id}, 'rw1', ${old5}, 30, 230), (${id}, 'rw1', ${old5} + 60, 40, 228)`);
const pruned = one(`select public.q_prune_inverter_history(${id})`);
check(pruned === '2' && one(`select count(*) from public.inverter_history where plant_id = ${id}`) === '0'
  && one(`select to_regclass('public.inverter_history_5m') is null`) === 't', `history past 8 days: ${pruned} samples deleted, no 5-minute table`);
must(clean(), 'clean-up');
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
