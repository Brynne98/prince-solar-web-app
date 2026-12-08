#!/usr/bin/env node
// SOLAR-839: the newest-counter lookups of one inverter of one plant read a few pages a day table,
// not each past day table's whole key. LOCAL database only, at the newest migration (STATE_DB_URL,
// local-db.mjs). Nine made-up plants with 13 inverters, 9 days of minutes written in minute order
// (as the poller writes them, so the day tables look like prod's), and one plant whose 3 listed
// inverters have no rows at all (the prod case: 7.9k pages a counters call, 8 Dec):
//   1. every readings day table, and one made by private.ensure_day_partition now, has the
//      (plant_id, sn, ts desc) index
//   2. public.q_grid_feed_scale and plants.inverter_counters for that plant, each called once before
//      (its generic plan made, as in a run of builds), read under 1,000 pages (old plans: ~2,000 and ~7,000)
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P0 = 839000000, PT = P0 + 20, DAYS = 9, LIMIT = 1000;
const sql = (q) => psql(q, ['-At']);
const made = [];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.readings where plant_id between ${P0} and ${PT};
    delete from private.inverters where plant_id between ${P0} and ${PT};
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
made.push(...must(sql(`select 'readings_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(-1, ${DAYS}) g union all select '2040-01-01') x
  where private.ensure_day_partition('readings', d)`), 'day tables').split('\n').filter(Boolean));
must(sql(`
  set session_replication_role = replica; -- made-up plants: past the guard that drops rows of a plant nobody has
  insert into private.inverters (sn, plant_id) values ('clz1', ${PT}), ('clz2', ${PT}), ('clz3', ${PT});
  insert into public.readings (ts, sn, plant_id, pv_total_kwh, load_total_kwh, grid_import_total_kwh, grid_export_total_kwh,
                               batt_chg_total_kwh, batt_dischg_total_kwh, batt_chg_today_kwh, batt_dischg_today_kwh)
  select m, 'cl' || s, ${P0} + s % 9, 1000 + m / 1e5, 1, 1, 1, 1, 1, 1, 1
    from generate_series((extract(epoch from now())::bigint / 86400 - ${DAYS}) * 86400, extract(epoch from now())::bigint, 60) m,
         generate_series(1, 13) s
   order by m, s;`), 'setup');
const kids = must(sql("select c.relname from pg_inherits i join pg_class c on c.oid = i.inhrelid where i.inhparent = 'public.readings'::regclass order by 1"), 'day tables').split('\n').filter(Boolean);
// every table the lookups read, with stats as its rows are now: suites before this one fill and empty
// plants.inverter_5m and private.inverters, and stats taken while one plant's blocks filled it (no counters)
// plan a whole-table read per inverter (5,695 pages, SOLAR-853) until autovacuum catches up
for (const k of [...kids.map((k) => `public.${k}`), 'plants.inverter_5m', 'private.inverters']) must(sql(`vacuum (analyze) ${k}`), `vacuum ${k}`);

// 1. every day table
const bad = must(sql(`select coalesce(string_agg(c.relname, ', '), '') from pg_inherits i join pg_class c on c.oid = i.inhrelid
  where i.inhparent = 'public.readings'::regclass
    and not exists (select 1 from pg_indexes x where x.schemaname = 'public' and x.tablename = c.relname and x.indexdef like '%(plant_id, sn, ts DESC)')`), 'index check');
check(bad === '', `every readings day table, a new one too, has the (plant_id, sn, ts desc) index${bad ? `: not ${bad}` : ''}`);

// 2. pages read by each lookup, its plan made by a first call in the same session
const pages = (call) => {
  const out = must(sql(`select ${call} is null; explain (analyze, buffers, format json) select ${call}`), call);
  const plan = JSON.parse(out.slice(out.indexOf('[')))[0].Plan;
  return plan['Shared Hit Blocks'] + plan['Shared Read Blocks'];
};
const from = `public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg')`;
const g = pages(`public.q_grid_feed_scale(${PT})`);
check(g < LIMIT, `the grid scale for a plant whose inverters have no rows reads under ${LIMIT} pages (${g})`);
const c = pages(`(select array_agg(x) from plants.inverter_counters(${PT}, ${from}) x)`);
check(c < LIMIT, `the counters for a plant whose inverters have no rows read under ${LIMIT} pages (${c})`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
