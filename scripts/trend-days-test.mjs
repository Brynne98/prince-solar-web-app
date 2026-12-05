#!/usr/bin/env node
// SOLAR-793: week, month and year trends compare whole finished days only, both sides: this period
// to yesterday against the one before to the day before the matching day; their cut is the last
// second of that day. Today's slice never counts, so rows on the matching day change nothing.
// LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
//   1. week, month, year mid-period: finished days, even with rows on the matching day
//   2. today: as before, the slice; no rows on yesterday -> none
//   3. a finished day without figures, this period (okc) or the one before (ok) -> none
//   4. a period's first day (Monday, the 1st, 1 Jan) -> none, why 'first-day'
//   5. from real day rows (plants.now_base): the same changes as the emails' public.period_trends
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P = 792000001, Q = 1000000079300;
const sql = (q) => psql(q, ['-At']);
const clean = () => {
  const r = sql(`set session_replication_role = replica; delete from public.agg_minute where plant_id = ${P};
    delete from private.inverters where plant_id = ${P}; delete from plants.day_energy where plant_id = ${Q};
    delete from public.plant_config where plant_id = ${Q}; delete from plants.plants where id = ${Q};`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
must(sql(`set session_replication_role = replica; insert into private.inverters (sn, plant_id) values ('t792', ${P});`), 'inverter');
const tz = must(sql(`select plants.tz(${P})`), 'tz');
const atOn = (day, hm) => Number(must(sql(`select extract(epoch from ('${day} ${hm}'::timestamp at time zone '${tz}'))::bigint`), 'at'));
// noon at the plant on Wed 18 Nov 2026: mid-week, mid-month, mid-year
const today = '2026-11-18', at = atOn(today, '12:00');
const back = (days, from = today) => must(sql(`select '${from}'::date - ${days}`), 'date');
const entry = (pa, ok = true, okc = true) => `jsonb_build_object('pa', '${pa}', 'ok', ${ok}, 'okc', ${okc}, 'cur', jsonb_build_array(110, 100, 10), 'prev', jsonb_build_array(100, 100, 20))`;
const base = (tr, day = today) => `jsonb_build_object('day', '${day}', 'tot', '{}'::jsonb, 'days', '[]'::jsonb, 'tr', ${tr})`;
const trends = (tr, t0 = at, day = today) => JSON.parse(must(sql(`select plants.now_figures(${P}, to_timestamp(${t0}), ${base(tr, day)}, null, null, null)->'trends'`), 'trends'));
const lastSec = (d) => Number(must(sql(`select public.day_start_epoch_tz('${d}'::date, '${tz}') - 1`), 'cut'));

// 1. rows on the week's matching day (a full morning, big numbers): not read
const yearDay = back(365), monthDay = back(31), weekDay = back(7);
const aLoW = Number(must(sql(`select public.day_start_epoch_tz('${weekDay}'::date, '${tz}')`), 'a_lo week'));
must(sql(`set session_replication_role = replica;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, batt_w, source)
  select ${P}, ${aLoW} + m * 60, 50000, 1000, 0, 0, 'invhistory' from generate_series(0, 719) m;`), 'matching-day rows');
const t = trends(`jsonb_build_object('year', ${entry(yearDay)}, 'month', ${entry(monthDay)}, 'week', ${entry(weekDay)}, 'today', ${entry(back(1))})`);
for (const [k, d] of [['year', yearDay], ['month', monthDay], ['week', weekDay]]) {
  const x = t[k] || {};
  check(!x.none && x.cut === lastSec(d) && x.pv?.pct === 10 && x.imp?.pct === -50,
    `${k}: whole days to the day before ${d}, solar +${x.pv?.pct}%, import ${x.imp?.pct}% (${JSON.stringify(x).slice(0, 90)})`);
}
// 2. today: the slice as before; yesterday has no rows
check(t.today?.none === true, `today: no rows yesterday -> none (${JSON.stringify(t.today)})`);
// at 00:03 the week is still whole days
const t1 = trends(`jsonb_build_object('week', ${entry(weekDay)})`, atOn(today, '00:03'));
check(!t1.week?.none && t1.week?.cut === lastSec(weekDay), `week at 00:03: whole days (${JSON.stringify(t1.week).slice(0, 60)})`);

// 3. finished days without figures
const t3 = trends(`jsonb_build_object('week', ${entry(weekDay, true, false)}, 'year', ${entry(yearDay, false)})`);
check(t3.week?.none === true && !t3.week?.why, `week: a finished day this week without figures -> none (${JSON.stringify(t3.week)})`);
check(t3.year?.none === true && !t3.year?.why, `year: a finished day last year without figures -> none (${JSON.stringify(t3.year)})`);

// 4. first days: Mon 16 Nov (week), 1 Nov (month), 1 Jan 2027 (year); the others still compare
for (const [k, day, other] of [['week', '2026-11-16', 'month'], ['month', '2026-11-01', 'year'], ['year', '2027-01-01', 'week']]) {
  const pa = { week: back(7, day), month: must(sql(`select ('${day}'::date - interval '1 month')::date`), 'pa'), year: back(365, day) };
  const x = trends(`jsonb_build_object('${k}', ${entry(pa[k])}, '${other}', ${entry(pa[other])})`, atOn(day, '12:00'), day);
  const firstOther = other === 'week' ? false : other === 'month' ? day.endsWith('-01') : day.endsWith('-01-01');
  check(x[k]?.none === true && x[k]?.why === 'first-day' && (firstOther ? x[other]?.why === 'first-day' : !x[other]?.none),
    `${day}: ${k} none, first-day; ${other} ${JSON.stringify(x[other]).slice(0, 40)} (${JSON.stringify(x[k])})`);
}

// 5. real day rows, Sat 5 Dec 2026: the app's trends (now_base + now_figures) and the emails' period_trends agree
must(sql(`set session_replication_role = replica;
  insert into plants.plants (id, brand, vendor_id, time_zone) values (${Q}, (select code from plants.brands limit 1), 't793', 'Africa/Johannesburg');
  insert into public.plant_config (plant_id, tariff_import) values (${Q}, 3.4);
  insert into plants.day_energy (plant_id, day, pv, load, imp, exp, chg, dischg, pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt, measured, final, has_batt, has_grid)
  select ${Q}, d, 20 + (d - '2025-01-01'::date) % 7, 18 + (d - '2025-01-01'::date) % 5 * 0.37, 2 + (d - '2025-01-01'::date) % 3 * 0.41, 0, 5, 5,
         10, 5, 0, 5, 0, 2, 0, true, true, true, true
    from (select g::date as d from generate_series('2025-01-01'::date, '2026-12-04'::date, '1 day') g) x;`), 'day rows');
const appT = JSON.parse(must(sql(`select plants.now_figures(${Q}, '2026-12-05 12:00+02', plants.now_base(${Q}, '2026-12-05'), null, null, null)->'trends'`), 'app trends'));
const spans = { week: ['2026-11-30', '2026-12-04', '2026-11-23', '2026-11-27'], month: ['2026-12-01', '2026-12-04', '2026-11-01', '2026-11-04'],
  year: ['2026-01-01', '2026-12-04', '2025-01-01', '2025-12-04'] };
for (const [k, [a, z, pa, pz]] of Object.entries(spans)) {
  const mail = JSON.parse(must(sql(`select public.period_trends(${Q}, '${a}', '${z}', '${pa}', '${pz}')`), 'period_trends'));
  const { cut, ...app } = appT[k] || {};
  check(JSON.stringify(app) === JSON.stringify(mail) && cut === lastSec(back(-1, pz)),
    `${k}: app = email ${JSON.stringify(mail).slice(0, 80)}`);
}

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
