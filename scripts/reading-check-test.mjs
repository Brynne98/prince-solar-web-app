#!/usr/bin/env node
// SOLAR-745: "has this plant ever had a reading" opens its own index pages, never whole day tables.
// LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs). Two made-up plants, 5
// inverters, 29 days of minutes; then a tenth of one inverter's rows on every day deleted and not
// vacuumed, which is what made the planner leave the (plant_id, ts) index:
//   1. plants.now_build for a plant with no reading, its statements planned with the values hidden
//      (as a run of many plants does), opens under 1,000 pages in all and hardly a readings row
//   2. billing.has_history for a plant with none, and for one whose rows were deleted
//   3. the answers: none, one later than the moment asked about, one at it, deleted
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P = 745000000, EMPTY = P + 9, DAYS = 28; // inside the 31 days the rollup keeps
const sql = (q) => psql(q, ['-At']);
const DAY0 = `(extract(epoch from now())::bigint / 86400 - ${DAYS}) * 86400`;
const made = [];
const clean = () => {
  const r = sql(`delete from public.readings where plant_id between ${P} and ${P + 9};
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
made.push(...must(sql(`select 'readings_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(0, ${DAYS}) g) x
  where private.ensure_day_partition('readings', d)`), 'day tables').split('\n').filter(Boolean));
// as wide as a real row, so a day table is hundreds of pages
must(sql(`
  set session_replication_role = replica; -- made-up plants: past the guard that drops rows of a plant nobody has
  insert into public.readings (ts, sn, plant_id, carried, status, device_time, grid_relay_status, pv_w, pv_today_kwh, pv_total_kwh,
      batt_w, batt_soc, batt_voltage_v, batt_current_a, batt_temp_c, batt_chg_today_kwh, batt_dischg_today_kwh, batt_chg_total_kwh,
      batt_dischg_total_kwh, grid_w, grid_import_today_kwh, grid_import_total_kwh, grid_freq_hz, load_w, load_today_kwh,
      load_total_kwh, output_w, output_volt_v, output_freq_hz, grid_volt_v)
  select m, 'rc' || k, ${P} + (k / 4), false, 1, '2026-12-02 10:00:00', '1', 1,1,1, 1,50,1,1,1,1,1,1, 1,1,1,1,1,1,1, 1,1,1,1,230
    from generate_series(${DAY0}, extract(epoch from now())::bigint, 60) m, generate_series(0, 4) k
   order by m, k;`), 'setup');
const kids = must(sql("select c.relname from pg_inherits i join pg_class c on c.oid = i.inhrelid where i.inhparent = 'public.readings'::regclass order by 1"), 'kids').split('\n');
for (const k of kids) must(sql(`vacuum public.${k}`), `vacuum ${k}`);
// the tables has_history looks in first: rows earlier tests rolled back leave dead entries there too
for (const t of ['plants.inverter_5m', 'public.plant_energy', 'public.inverter_history']) must(sql(`vacuum analyze ${t}`), `vacuum ${t}`);
must(sql(`delete from public.readings where plant_id = ${P} and sn = 'rc3' and ts % 600 = 0; analyze public.readings;`), 'dead rows');

// one call, its pages with every statement in it, and the readings rows it opened
const cost = (call) => {
  const out = must(sql(`begin; set local plan_cache_mode = force_generic_plan; set local random_page_cost = 1.1;
    create temp table t0 on commit drop as select coalesce(sum(seq_tup_read + idx_tup_fetch), 0) as n from pg_stat_xact_user_tables where relname like 'readings\\_%' and schemaname = 'public';
    select ${call};
    explain (analyze, buffers, format json) select ${call};
    select '#' || (sum(x.seq_tup_read + x.idx_tup_fetch) - (select n from t0))::bigint / 2 from pg_stat_xact_user_tables x where x.relname like 'readings\\_%' and x.schemaname = 'public';
    rollback;`), call);
  const root = JSON.parse(out.slice(out.indexOf('[\n'), out.lastIndexOf(']') + 1))[0];
  return { pages: root.Plan['Shared Hit Blocks'] + root.Plan['Shared Read Blocks'], ms: root['Execution Time'], rows: +out.split('#').at(-1) };
};
const show = (what, c) => console.log(`      ${what}: ${c.pages} pages, ${c.rows} readings rows, ${c.ms.toFixed(1)} ms`);

const b = cost(`(plants.now_build(${EMPTY}, null::plants.now, now())).first_read`);
show('now_build, no reading', b);
check(b.pages < 1000 && b.rows < 100, 'building a plant with no reading opens under 1,000 pages and hardly a readings row');
const h = cost(`billing.has_history(${EMPTY})`);
show('has_history, no reading', h);
check(h.pages < 300 && h.rows < 100, 'has_history for a plant with no reading opens under 300 pages');
// the first ask after a delete walks the plant's own dead entries and marks them; cost() asks once before it counts.
// It can mark them only once no snapshot that still sees the rows is open: an autoanalyze left by earlier
// tests holds one, and then every ask walks the whole day tables (7,463 pages in a full run). So after the
// delete, wait those out (an autovacuum made to step aside by a waiting lock), within one 60 s deadline.
must(sql(`delete from public.readings where plant_id = ${P + 1};`), 'plant deleted');
const gone = must(sql('select txid_current() % 4294967296'), 'after the delete');   // a 32-bit xid, as backend_xmin
const until = Date.now() + 60000;
const older = () => must(sql(`select count(*) from pg_stat_activity where pid <> pg_backend_pid() and datname = current_database()
  and backend_xmin::text::bigint <= ${gone}`), 'snapshots');
while (older() !== '0') {
  const left = until - Date.now();
  if (left <= 0) { console.error('a snapshot older than the delete stayed open over 60 s'); clean(); process.exit(1); }
  const busy = must(sql(`select distinct substring(query from 'autovacuum: [A-Z ()]+ ([a-z_0-9.]+)') from pg_stat_activity
    where backend_type = 'autovacuum worker' and datname = current_database() and query ~ 'autovacuum: [A-Z ()]+ [a-z_0-9.]+'`), 'autovacuum').split('\n').filter(Boolean);
  for (const t of busy) sql(`begin; set local lock_timeout = '${Math.max(1, Math.min(left, 30000))}ms'; lock table ${t} in share update exclusive mode; commit;`);
  if (!busy.length) must(sql('select pg_sleep(0.5)'), 'wait');
}
const d = cost(`billing.has_history(${P + 1})`);
show('has_history, rows deleted, not vacuumed', d);
check(d.pages < 1500 && d.rows < 100, 'has_history for a plant whose rows were deleted opens under 1,500 pages and hardly a readings row');

const ask = (q, pre = '') => must(sql(`begin; set local session_replication_role = replica; ${pre} select ${q}; rollback;`), q);
const fr = (at) => `(plants.now_build(${EMPTY}, null::plants.now, to_timestamp(${at}))).first_read`;
const T = `${DAY0} + 86400 * 3`;
const ins = `insert into public.readings (ts, sn, plant_id) values (${T}, 'rcx', ${EMPTY});`;
check(ask(fr(T)) === 'f' && ask(`billing.has_history(${EMPTY})`) === 'f', 'no reading: no');
check(ask(fr(`${T} - 1`), ins) === 'f', 'a reading later than the moment: no');
check(ask(fr(T), ins) === 't' && ask(fr('extract(epoch from now())'), ins) === 't' && ask(`billing.has_history(${EMPTY})`, ins) === 't', 'one reading, at the moment or weeks old: yes');
check(ask(fr(T), `${ins} delete from public.readings where plant_id = ${EMPTY};`) === 'f', 'deleted: no');

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
