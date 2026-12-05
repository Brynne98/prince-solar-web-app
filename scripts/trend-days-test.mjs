#!/usr/bin/env node
// SOLAR-793: week, month and year trends compare whole finished days only, both sides: this period
// to yesterday against the one before to yesterday a week, a month, a year back (to). Today's slice never counts, so rows on the matching day change nothing. They
// come from public.period_trends, the emails' function: one rule for both.
// LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
//   1. Sat 5 Dec 2026: week, month, year = period_trends on the expected spans, even with big
//      minute rows on the matching day
//   2. today: as before, the slice; no rows on yesterday -> none
//   3. a day without figures, or of zeros (SunSynk's filler), -> none, in the app and the emails
//   4. a period's first day (Monday, the 1st, 1 Jan) -> none, why 'first-day'
//   5. the month on 31 May compares to 30 Apr; on 29-31 Mar to 28 Feb (29 Feb in a leap year); the
//      year on 1 Mar after a 29 Feb to 28 Feb the year before
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const Q = 1000000079300, TZ = 'Africa/Johannesburg';
const sql = (q) => psql(q, ['-At']);
const clean = () => {
  const r = sql(`set session_replication_role = replica; delete from public.agg_minute where plant_id = ${Q};
    delete from plants.day_energy where plant_id = ${Q}; delete from public.plant_config where plant_id = ${Q};
    delete from plants.plants where id = ${Q}; delete from private.inverters where plant_id = ${Q};`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
const j = (q, what) => JSON.parse(must(sql(q), what) || 'null');
const trends = (day) => j(`select plants.now_figures(${Q}, ('${day} 12:00'::timestamp at time zone '${TZ}'), plants.now_base(${Q}, '${day}'), null, null, null)->'trends'`, 'trends');
const mail = (a, z, pa, pz) => j(`select public.period_trends(${Q}, '${a}', '${z}', '${pa}', '${pz}')`, 'period_trends');

clean();
// a day row for every day from 1 Jan 2025 to Fri 4 Dec 2026, varied so the changes are not 0
must(sql(`set session_replication_role = replica;
  insert into plants.plants (id, brand, vendor_id, time_zone) values (${Q}, (select code from plants.brands limit 1), 't793', '${TZ}');
  insert into public.plant_config (plant_id, tariff_import) values (${Q}, 3.4);
  insert into plants.day_energy (plant_id, day, pv, load, imp, exp, chg, dischg, pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt, measured, final, has_batt, has_grid)
  select ${Q}, d, 20 + (d - '2025-01-01'::date) % 7, 18 + (d - '2025-01-01'::date) % 5 * 0.37, 2 + (d - '2025-01-01'::date) % 3 * 0.41, 0, 5, 5,
         10, 5, 0, 5, 0, 2, 0, true, true, true, true
    from (select g::date as d from generate_series('2025-01-01'::date, '2026-12-04'::date, '1 day') g) x;
  -- the week's matching day (Sat 28 Nov) to 13:00 in minute rows, big numbers: never read
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, batt_w, source)
  select ${Q}, public.day_start_epoch_tz('2026-11-28', '${TZ}') + m * 60, 50000, 1000, 0, 0, 'invhistory' from generate_series(0, 780) m;`), 'rows');

// 1. app = emails' function on the spans, to the period before's last day
const day = '2026-12-05';
const spans = { week: ['2026-11-30', '2026-12-04', '2026-11-23', '2026-11-27'], month: ['2026-12-01', '2026-12-04', '2026-11-01', '2026-11-04'],
  year: ['2026-01-01', '2026-12-04', '2025-01-01', '2025-12-04'] };
let t = trends(day);
for (const [k, [a, z, pa, pz]] of Object.entries(spans)) {
  const m = mail(a, z, pa, pz);
  const { to, ...app } = t[k] || {};
  check(m && JSON.stringify(app) === JSON.stringify(m) && to === pz,
    `${k}: whole days ${a}..${z} vs ${pa}..${pz}, app = emails ${JSON.stringify(m).slice(0, 70)}`);
}
// 2. today: the slice; yesterday has no minute rows
check(t.today?.none === true, `today: no rows yesterday -> none (${JSON.stringify(t.today)})`);

// 3. Tue 24 Nov without figures: in the week before (23..27 Nov), not in either month span
must(sql(`update plants.day_energy set pv = null where plant_id = ${Q} and day = '2026-11-24'`), 'gap');
t = trends(day);
check(t.week?.none === true && !t.week?.why, `week: a day before without figures -> none (${JSON.stringify(t.week)})`);
check(!t.month?.none, `month: the gap is outside its spans -> shown`);
check(t.year?.none === true, `year: a day this year without figures -> none (${JSON.stringify(t.year)})`);
check(mail('2026-11-23', '2026-11-29', '2026-11-16', '2026-11-22') === null && mail('2026-11-16', '2026-11-22', '2026-11-09', '2026-11-15') !== null,
  'emails: the week report with the gap has no changes, the week before it has');
// a day of zeros (SunSynk's filler for a day with no readings) is a gap too, as the emails always had it
must(sql(`update plants.day_energy set pv = 0, load = 0, imp = 0 where plant_id = ${Q} and day = '2026-11-24'`), 'filler');
t = trends(day);
check(t.week?.none === true && mail('2026-11-23', '2026-11-29', '2026-11-16', '2026-11-22') === null,
  `a day of zeros: no week trend in the app or the emails (${JSON.stringify(t.week)})`);
// solar 0 but some use: a real day (a dark day still uses power)
must(sql(`update plants.day_energy set load = 15 where plant_id = ${Q} and day = '2026-11-24'`), 'dark day');
check(!trends(day).week?.none, 'no solar, some use: counted');
must(sql(`update plants.day_energy set pv = 20, load = 18, imp = 2 where plant_id = ${Q} and day = '2026-11-24'`), 'gap filled');

// 4. first days: Mon 30 Nov (week), Tue 1 Dec (month), Fri 1 Jan 2027 (year)
t = trends('2026-11-30');
check(t.week?.none === true && t.week?.why === 'first-day' && !t.month?.none, `30 Nov: week first-day, month shown (${JSON.stringify(t.week)})`);
t = trends('2026-12-01');
check(t.month?.none === true && t.month?.why === 'first-day' && !t.week?.none, `1 Dec: month first-day, week shown (${JSON.stringify(t.month)})`);
t = trends('2027-01-01');
check(t.year?.none === true && t.year?.why === 'first-day' && t.month?.why === 'first-day', `1 Jan: year and month first-day (${JSON.stringify(t.year)})`);

// 5. month ends: yesterday a month back
t = trends('2026-05-31');
check(t.month?.to === '2026-04-30' && JSON.stringify((({ to, ...x }) => x)(t.month)) === JSON.stringify(mail('2026-05-01', '2026-05-30', '2026-04-01', '2026-04-30')),
  `31 May: month to 30 Apr, app = emails (${JSON.stringify(t.month).slice(0, 60)})`);
// a base built before 0364 (31 May: no 31 Apr, so no matching day) gives the same month until its next build
const old = j(`select plants.now_figures(${Q}, ('2026-05-31 12:00'::timestamp at time zone '${TZ}'),
  plants.now_base(${Q}, '2026-05-31') || '{"tr": {"today": {"pa": "2026-05-30"}, "month": {"pa": null}}}'::jsonb, null, null, null)->'trends'->'month'`, 'old base');
check(JSON.stringify(old) === JSON.stringify(t.month), `31 May, a base from before 0364: the same month (${JSON.stringify(old).slice(0, 50)})`);
// a day the month or year before lacks: its last day, as the emails' spans
const same = (k, day, to, [a, z, pa, pz]) => {
  const x = trends(day)[k] || {};
  check(x.to === to && JSON.stringify((({ to: _, ...y }) => y)(x)) === JSON.stringify(mail(a, z, pa, pz)),
    `${day}: ${k} to ${to}, app = emails (${JSON.stringify(x).slice(0, 50)})`);
};
for (const day of ['2026-03-29', '2026-03-30', '2026-03-31'])
  same('month', day, '2026-02-28', ['2026-03-01', String(must(sql(`select '${day}'::date - 1`), 'y')), '2026-02-01', '2026-02-28']);
// a leap year: rows to 31 Mar 2028
must(sql(`set session_replication_role = replica;
  insert into plants.day_energy (plant_id, day, pv, load, imp, exp, chg, dischg, pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt, measured, final, has_batt, has_grid)
  select ${Q}, d, 20 + (d - '2025-01-01'::date) % 7, 18, 2, 0, 5, 5, 10, 5, 0, 5, 0, 2, 0, true, true, true, true
    from (select g::date as d from generate_series('2026-12-05'::date, '2028-03-31'::date, '1 day') g) x;`), 'rows to 2028');
same('month', '2028-03-31', '2028-02-29', ['2028-03-01', '2028-03-30', '2028-02-01', '2028-02-29']);
same('month', '2028-03-30', '2028-02-29', ['2028-03-01', '2028-03-29', '2028-02-01', '2028-02-29']);
same('year', '2028-03-01', '2027-02-28', ['2028-01-01', '2028-02-29', '2027-01-01', '2027-02-28']);

// 6. today at 00:03: yesterday has rows only from 18:00, so its slice so far is empty -> none, not a
//    comparison against 0 (Sol, follow-up review)
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('t793s', ${Q});
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, batt_w, source)
  select ${Q}, public.day_start_epoch_tz('2026-12-04', '${TZ}') + 18 * 3600 + m * 60, 0, 900, 900, 0, 'invhistory' from generate_series(0, 59) m;`), 'evening rows');
const t6 = j(`select plants.now_figures(${Q}, ('2026-12-05 00:03'::timestamp at time zone '${TZ}'), plants.now_base(${Q}, '2026-12-05'), '{"pv": 0.1, "load": 0.1, "imp": 0.1}'::jsonb, null, null)->'trends'->'today'`, 'today 00:03');
check(t6?.none === true, `today at 00:03, yesterday's slice empty -> none (${JSON.stringify(t6)})`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
