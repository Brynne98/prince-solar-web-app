#!/usr/bin/env node
// SOLAR-792: a trend whose matching day has no rows at all (older than our own rows) compares the
// finished days only, both sides, marked days: true; its cut is the last second of the day before
// the matching day. LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
//   1. year, week and month: no rows on the matching day -> finished days (cur vs prev), days: true
//   2. today: no finished days to compare -> none
//   3. rows on the matching day but too few -> none, as before
//   4. finished days that lack figures (base ok false) -> none
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P = 792000001;
const sql = (q) => psql(q, ['-At']);
const clean = () => {
  const r = sql(`set session_replication_role = replica; delete from public.agg_minute where plant_id = ${P}; delete from private.inverters where plant_id = ${P};`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
must(sql(`set session_replication_role = replica; insert into private.inverters (sn, plant_id) values ('t792', ${P});`), 'inverter');
const tz = must(sql(`select plants.tz(${P})`), 'tz');
// noon at the plant on Wed 18 Nov 2026: mid-week, mid-month, mid-year
const atOf = (hm) => Number(must(sql(`select extract(epoch from ('2026-11-18 ${hm}'::timestamp at time zone '${tz}'))::bigint`), 'at'));
const at = atOf('12:00');
const today = must(sql(`select (to_timestamp(${at}) at time zone '${tz}')::date`), 'today');
const back = (days) => must(sql(`select '${today}'::date - ${days}`), 'date');
const entry = (pa, ok = true, okc = true) => `jsonb_build_object('pa', '${pa}', 'ok', ${ok}, 'okc', ${okc}, 'cur', jsonb_build_array(110, 100, 10), 'prev', jsonb_build_array(100, 100, 20))`;
const base = (tr) => `jsonb_build_object('day', '${today}', 'tot', '{}'::jsonb, 'days', '[]'::jsonb, 'tr', ${tr})`;
const trends = (tr, t0 = at) => JSON.parse(must(sql(`select plants.now_figures(${P}, to_timestamp(${t0}), ${base(tr)}, null, null, null)->'trends'`), 'trends'));

const yearDay = back(365), monthDay = back(30), weekDay = back(7);
const t = trends(`jsonb_build_object('year', ${entry(yearDay)}, 'month', ${entry(monthDay)}, 'week', ${entry(weekDay)}, 'today', ${entry(back(1))})`);
const lastSec = (d) => Number(must(sql(`select public.day_start_epoch_tz('${d}'::date, '${tz}') - 1`), 'cut'));
for (const [k, d] of [['year', yearDay], ['month', monthDay], ['week', weekDay]]) {
  const x = t[k] || {};
  check(x.days === true && x.cut === lastSec(d) && x.pv?.pct === 10 && x.imp?.pct === -50,
    `${k}: no rows on ${d} -> finished days, solar +${x.pv?.pct}%, import ${x.imp?.pct}% (${JSON.stringify(x).slice(0, 90)})`);
}
check(t.today?.none === true, `today: none (${JSON.stringify(t.today)})`);

// 00:03: a slice too short to judge still takes the finished days when the matching day is empty
const t1 = trends(`jsonb_build_object('year', ${entry(yearDay)})`, atOf('00:03'));
check(t1.year?.days === true, `year at 00:03, no rows on the matching day: finished days (${JSON.stringify(t1.year).slice(0, 60)})`);
// this period's finished days lack figures (okc false): none
const t4 = trends(`jsonb_build_object('week', ${entry(weekDay, true, false)})`);
check(t4.week?.none === true, `week: a finished day this week without figures -> none (${JSON.stringify(t4.week)})`);
// rows on the matching day only after now (rows start at 18:00): not empty, none
const aLoM = Number(must(sql(`select public.day_start_epoch_tz('${monthDay}'::date, '${tz}')`), 'a_lo month'));
must(sql(`set session_replication_role = replica;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, batt_w, source) select ${P}, ${aLoM} + 18 * 3600 + m * 60, 1, 1, 0, 0, 'invhistory' from generate_series(0, 59) m;`), 'evening rows');
const t5 = trends(`jsonb_build_object('month', ${entry(monthDay)})`);
check(t5.month?.none === true, `month: the matching day has rows from 18:00 only -> none, not whole days (${JSON.stringify(t5.month)})`);

// rows on the matching day, too few: none as before
const aLo = Number(must(sql(`select public.day_start_epoch_tz('${weekDay}'::date, '${tz}')`), 'a_lo'));
must(sql(`set session_replication_role = replica;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, batt_w, source) values (${P}, ${aLo + 3600}, 1, 1, 0, 0, 'invhistory');`), 'one row');
const t2 = trends(`jsonb_build_object('week', ${entry(weekDay)})`);
check(t2.week?.none === true && !t2.week?.days, `week: one row on the matching day -> none (${JSON.stringify(t2.week)})`);
const t3 = trends(`jsonb_build_object('year', ${entry(yearDay, false)})`);
check(t3.year?.none === true, `year: finished days without figures -> none (${JSON.stringify(t3.year)})`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
