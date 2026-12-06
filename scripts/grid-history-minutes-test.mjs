#!/usr/bin/env node
// SOLAR-783: a brand-history sample is not a minute. History comes every ~5 min, so a day filled
// from it counted a fifth of an outage, and the band broke between samples. LOCAL database only,
// at the newest migration (STATE_DB_URL, local-db.mjs). One made-up plant, three days:
//   1. 3 days ago, history only, grid off all day (0 Hz every 306 s): about 1,440 Off minutes
//      and no 5-minute slot of the day left out of the band
//   2. 2 days ago, a reading every minute, 30 of them Off: 30 Off minutes, as before. Two of the
//      Off minutes have no reading, and a history sample at 50 Hz two minutes before them: the Off
//      reading in between is newer, so the sample fills neither
//   3. 40 days ago, only the 5-minute tables (the minutes rolled up): an hour of readings_5m Off
//      slots on both inverters reads 60 Off minutes (one of them dropping out after a minute in a
//      slot of it), an hour Off on one inverter only reads On; an
//      hour of brand-history 5-minute slots at 0 Hz reads 60. The Grid screen reads that day's summed
//      blocks' off seconds (SOLAR-790 step 3); summed blocks carry no voltage, so no slot has one
//      (production, 6 Dec: no old 5-minute row at any summed block's time)
//   4. a history sample half a minute old fills no minute after its own (the poller's reading of
//      the next minute has not landed yet)
//   5. history every 1, 2, 5 and 10 minutes (one plant each), grid off all day, with an hour of no
//      samples at noon: each sample holds to the next, at most its hold (upload_hold), so the day reads Off
//      but for the part of the hour past the hold, which says nothing
//   6. two inverters, live readings and history overlapping on one: 10:00-11:00 A reads 230 V live
//      (and has 50 Hz history), B has 0 Hz history; 11:00-12:00 both 0 Hz history. 60 On, 60 Off,
//      and the same again after the history is imported a second time. A sample at 23:59:30 holds
//      across midnight: 1 Off minute on the day before, 5 on the day, 6 over both, none twice
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const P = 783000001, SN = 'gh783', SN2 = 'gh783b', TZ = 'Africa/Johannesburg';
const sql = (q) => psql(q, ['-At']);
const made = [];
const PACES = [1, 2, 5, 10];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.readings where plant_id in (${P}, ${P} + 30); delete from public.inverter_history where plant_id between ${P} and ${P} + 30;
    delete from public.readings_5m where plant_id = ${P}; delete from public.inverter_history_5m where plant_id = ${P};
    delete from plants.inverter_holds where plant_id between ${P} and ${P} + 30;
    delete from plants.inverter_5m where plant_id between ${P} and ${P} + 30; delete from plants.plant_5m where plant_id between ${P} and ${P} + 30;
    delete from plants.string_5m where plant_id between ${P} and ${P} + 30;
    delete from plants.inverter_spans where plant_id between ${P} and ${P} + 30;
    delete from public.readings where plant_id in (${P} + 28, ${P} + 29);
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
const today = must(sql(`select public.today_tz('${TZ}')`), 'today');
const day = (k) => must(sql(`select '${today}'::date - ${k}`), 'day');
const d0 = (k) => Number(must(sql(`select public.day_start_epoch_tz('${today}'::date - ${k}, '${TZ}')`), 'd0'));
made.push(...must(sql(`select 'readings_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(1, 6) g) x
  where private.ensure_day_partition('readings', d)`), 'day tables').split('\n').filter(Boolean));

const [a, b, c] = [d0(3), d0(2), d0(40)];
must(sql(`
  set session_replication_role = replica; -- made-up plant: past the guard that drops rows of a plant nobody has
  insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz)
  select ${P}, '${SN}', t, 0 from generate_series(${a} + 240, ${a} + 86400 - 1, 306) t;
  insert into public.readings (plant_id, sn, ts, grid_volt_v, device_time)
  select ${P}, '${SN}', t, case when t < ${b} + 36000 + 1800 and t >= ${b} + 36000 then 0 else 230 end,
         to_char(to_timestamp(t) at time zone '${TZ}', 'YYYY-MM-DD HH24:MI:SS')
    from generate_series(${b}, ${b} + 86400 - 60, 60) t;
  delete from public.readings where plant_id = ${P} and ts in (${b} + 36000 + 180, ${b} + 36000 + 240);
  insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz) values (${P}, '${SN}', ${b} + 36000 + 10, 50);
  insert into public.readings_5m (plant_id, sn, ts, n, grid_off_min, grid_volt_v_avg, grid_volt_v_max)
  select ${P}, '${SN}', t, 5, case when t < ${c} + 36000 + 3600 and t >= ${c} + 36000 then 5 else 0 end,
         case when t < ${c} + 36000 + 3600 and t >= ${c} + 36000 then 0 else 230 end,
         case when t < ${c} + 36000 + 3600 and t >= ${c} + 36000 then 0 else 231 end
    from generate_series(${c}, ${c} + 43200 - 300, 300) t;
  -- a second inverter: Off with the first at 10:00, On while the first alone is Off at 08:00
  update public.readings_5m set grid_off_min = 5, grid_volt_v_avg = 0, grid_volt_v_max = 0
   where plant_id = ${P} and ts >= ${c} + 28800 and ts < ${c} + 32400;
  insert into public.readings_5m (plant_id, sn, ts, n, grid_off_min, grid_volt_v_avg, grid_volt_v_min, grid_volt_v_max)
  select ${P}, '${SN2}', t, 5, case when t < ${c} + 36000 + 3600 and t >= ${c} + 36000 then 5 else 0 end,
         case when t < ${c} + 36000 + 3600 and t >= ${c} + 36000 then 0 else 230 end,
         case when t < ${c} + 36000 + 3600 and t >= ${c} + 36000 then 0 else 229 end,
         case when t < ${c} + 36000 + 3600 and t >= ${c} + 36000 then 0 else 231 end
    from generate_series(${c}, ${c} + 43200 - 300, 300) t;
  update public.readings_5m set n = 1, grid_off_min = 1 where plant_id = ${P} and sn = '${SN2}' and ts = ${c} + 36000;
  insert into public.inverter_history_5m (plant_id, sn, ts, n, gfac_min, gfac_max)
  select ${P}, '${SN}', t, 1, 0, 0 from generate_series(${c} + 43200, ${c} + 43200 + 3600 - 300, 300) t;
  -- the same day as history converted to summed blocks (sn = '', SOLAR-790): the plant's grid
  -- off seconds in plants.plant_5m (10:00-11:00 both inverters, 12:00-13:00 the brand's history), no voltage
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s)
  select ${P}, t, '', 300, 0, 300, 0 from generate_series(${c}, ${c} + 43200 + 3600 - 300, 300) t;
  insert into plants.plant_5m (plant_id, ts, covered_s, voted_s, grid_off_s)
  select ${P}, t, 300, 300, case when (t >= ${c} + 36000 and t < ${c} + 39600) or t >= ${c} + 43200 then 300 else 0 end
    from generate_series(${c}, ${c} + 43200 + 3600 - 300, 300) t;`), 'setup');
// the rows went in past the triggers (replica): the inverters' spans from the same evidence the triggers use
must(sql(`select count(plants.spans_seen(e.plant_id, e.sn, e.from_ts, e.last_ts)) from (select * from plants.spans_evidence(${P}) order by sn, from_ts) e`), 'spans');

const off = (lo, hi) => Number(must(sql(`select count(*) from private.grid_minutes(${P}, ${lo}, ${hi}) where not present`), 'grid minutes'));

// 1. history-only outage day: every minute from the first sample on, and the band unbroken
const n1 = off(a, a + 86400);
check(n1 >= 1436 - 4 && n1 <= 1440, `history day: ${n1} Off minutes, all day is ~1,436 (first sample 00:04)`);
const fn = fs.readFileSync(path.join(REPO, 'supabase/schemas/functions/public/api_grid_today.sql'), 'utf8').split('$function$')[1].trim().replace(/;$/, '');
const grid = (k) => {
  // the day's blocks, as each saved reading builds them (SOLAR-790 step 3: the Grid screen reads them)
  if (k < 31) must(sql(`select plants.blocks_build(${P}, ${d0(k)}, ${d0(k)} + 86400)`), 'blocks');
  const q = fn.replace('public.my_plant(p_plant)', `${P}::bigint`).replaceAll('p_date', `'${day(k)}'::date`);
  if (!q.includes(`${P}::bigint`)) { console.error('api_grid_today changed shape: fix this test'); clean(); process.exit(1); }
  return JSON.parse(must(sql(q), 'grid today'));
};
const g1 = grid(3);
const offSlots = g1.buckets.filter((x) => x.off).map((x) => x.i);
check(g1.offMinutes === n1 && offSlots.length === 288, `history day on the Grid screen: ${g1.offMinutes} min, ${offSlots.length} of 288 slots red`);
// the band's runs are the server's (SOLAR-818): the off slots, grouped where they follow on
const runsOf = (g) => g.buckets.filter((x) => x.off).map((x) => x.i)
  .reduce((out, i) => { const r = out.at(-1); if (r && r[1] === i - 1) r[1] = i; else out.push([i, i]); return out; }, []);
check(JSON.stringify(g1.offRuns) === '[[0,287]]', `history day: one run, ${JSON.stringify(g1.offRuns)}`);

// 2. live minutes count as before
must(sql(`set session_replication_role = replica;
  update public.readings set device_time = '2026-02-30 10:00:00' where plant_id = ${P} and ts = ${b} + 7200;`), 'bad time');
check(off(b, b + 86400) === 28, `live day: ${off(b, b + 86400)} Off minutes, 28 stored (one reading with an impossible upload time: no error)`);
// two inverters on one minute: a real 230 V and a 0 V whose upload time is impossible. The impossible
// one is no date: it doesn't win "newest" (as text, '2026-02-30' beat '2026-02-28'), so the minute is On ('2099-02-30' sorts above any real time)
must(sql(`set session_replication_role = replica;
  insert into public.readings (plant_id, sn, ts, grid_volt_v, device_time) values
    (${P}, '${SN2}', ${b} + 50400, 0, '2099-02-30 10:00:00');
  update public.readings set grid_volt_v = 230 where plant_id = ${P} and sn = '${SN}' and ts = ${b} + 50400;`), 'impossible voter');
const both2 = must(sql(`select present from private.grid_minutes(${P}, ${b} + 50400, ${b} + 50460)`), 'impossible voter minute');
check(both2 === 't', `a 0 V reading with an impossible upload time beside a real 230 V: the minute reads ${both2 === 't' ? 'On' : 'Off'}`);
const held = must(sql(`select coalesce(string_agg((ts - ${b} - 36000) / 60 || ':' || present, ' ' order by ts), '') from private.grid_minutes(${P}, ${b} + 36000, ${b} + 36000 + 600)
  where ts in (${b} + 36000 + 180, ${b} + 36000 + 240)`), 'held minutes');
check(held === '', `a held sample stops at a newer reading: minutes 10:03, 10:04 ${held ? 'read ' + held : 'say nothing'}`);

// 3. past 31 days, from the 5-minute tables
const g3 = grid(40);
check(g3.offMinutes === 120, `40 days back: ${g3.offMinutes} Off minutes, the summed blocks' 120`);
check(g3.buckets.length === 156 && g3.buckets.every((x) => x.v == null), `40 days back: ${g3.buckets.length} slots, ${g3.buckets.filter((x) => x.v != null).length} with a voltage (summed blocks have none)`);
check(g3.offRuns.length > 0 && JSON.stringify(g3.offRuns) === JSON.stringify(runsOf(g3)), `40 days back: runs ${JSON.stringify(g3.offRuns)} are the off slots grouped`);

// 4. no minute taken ahead of its reading
const nw = Math.floor(Date.now() / 1000);
must(sql(`set session_replication_role = replica;
  insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz) values (${P}, '${SN}', ${nw - 30}, 0)`), 'fresh sample');
const top = Number(must(sql(`select coalesce(max(ts), 0) from private.grid_minutes(${P}, ${nw - 600}, ${nw + 60})`), 'fresh minutes'));
check(top === nw - 30 - ((nw - 30) % 60), `a sample 30 s old fills only its own minute (newest minute ${nw - top} s ago)`);

// 5. each pace, as toMinutes says: minute m takes the newest sample at or before m*60+59, under the hold older
for (const c of PACES) {
  const samples = [];
  for (let t = a + 30; t < a + 86400; t += c * 60) if (t < a + 43200 || t >= a + 46800) samples.push(t);
  must(sql(`set session_replication_role = replica;
    insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz) select ${P} + ${c}, '${SN}-' || ${c}, t, 0 from unnest(array[${samples}]::bigint[]) t;
    -- as the hourly job stores it (SOLAR-790)
    select private.holds_refresh(${P} + ${c}, ${a} + 86400);`), 'pace');
  const hold = Math.min(900, Math.max(120, Math.round(1.25 * c * 60)));
  let want = 0;
  for (let m = 0; m < 1440; m++) {
    const end = a + m * 60 + 59, s = samples.filter((t) => t <= end).at(-1);
    if (s != null && end - s < hold) want++;
  }
  const got = must(sql(`select count(*) filter (where not present) || ' ' || count(*) from private.grid_minutes(${P} + ${c}, ${a}, ${a} + 86400)`), 'pace minutes');
  check(got === `${want} ${want}`, `history every ${c} min: ${got.split(' ')[0]} Off minutes, the hold says ${want} (an hour gap leaves ${1440 - want} empty)`);
}

// 6. live and history overlapping on one of two inverters, imported twice; a sample across midnight
const e = d0(4), Q = P + 30;
const hist = `insert into public.inverter_history (plant_id, sn, ts, grid_fac_hz)
  select ${Q}, 'ovA', t, case when t < ${e} + 39600 then 50 else 0 end from generate_series(${e} + 36000, ${e} + 43199, 300) t
  union all select ${Q}, 'ovB', t, 0 from generate_series(${e} + 36000, ${e} + 43199, 300) t
  union all select ${Q}, 'ovB', ${e} - 30, 0
  on conflict (sn, ts) do update set grid_fac_hz = excluded.grid_fac_hz, plant_id = excluded.plant_id`;
must(sql(`set session_replication_role = replica;
  insert into public.readings (plant_id, sn, ts, grid_volt_v, device_time)
  select ${Q}, 'ovA', t, 230, to_char(to_timestamp(t) at time zone '${TZ}', 'YYYY-MM-DD HH24:MI:SS') from generate_series(${e} + 36000, ${e} + 39599, 60) t;
  ${hist};`), 'overlap');
const both = () => must(sql(`select count(*) filter (where present) || ' ' || count(*) filter (where not present) from private.grid_minutes(${Q}, ${e} + 36000, ${e} + 43200)`), 'overlap minutes');
const first = both();
must(sql(`set session_replication_role = replica; ${hist};`), 'second import');
const second = both();
check(first === '60 60' && second === first, `live and history on one of two inverters: On/Off ${first}, after a second import ${second}`);
const offIn = (lo, hi) => Number(must(sql(`select count(*) from private.grid_minutes(${Q}, ${lo}, ${hi}) where not present`), 'midnight'));
const before = offIn(e - 86400, e), after = offIn(e, e + 600), across = offIn(e - 600, e + 600);
check(before === 1 && after === 5 && across === 6, `a sample at 23:59:30: ${before} Off minute before midnight, ${after} after, ${across} over both`);


// 7. votes judged by their own inverter's freshness, before the newest is picked (SOLAR-790): a fast
//    inverter's carried vote 630 s old has run out; a slow one's 660 s old still holds (hold 900 s)
{
  const R = P + 29, t = Math.floor(Date.now() / 60000) * 60 - 60;
  const loc = (x) => `to_char(to_timestamp(${x}) at time zone '${TZ}', 'YYYY-MM-DD HH24:MI:SS')`;
  must(sql(`set session_replication_role = replica;
    insert into plants.inverter_holds (plant_id, sn, live_s, history_s, live_n) values (${R}, 'fast7', 120, 360, 60), (${R}, 'slow7', 900, 360, 60);
    insert into public.readings (plant_id, sn, ts, grid_volt_v, device_time) values
      (${R}, 'fast7', ${t}, 0, ${loc(t - 630)}), (${R}, 'slow7', ${t}, 230, ${loc(t - 660)});`), 'votes');
  const got = must(sql(`select present || ' ' || (until - ${t}) from private.grid_minutes(${R}, ${t}, ${t} + 60)`), 'fresh votes');
  check(got === 'true 300', `the slow inverter's fresh vote decides (On), held 960 s from its upload: ${got}`);
}


// 8. both inverters upload at T, the fast one 0 V, the slow one 230 V: On, held by the slow one's freshness
{
  const R = P + 28, t = Math.floor(Date.now() / 60000) * 60 - 60;
  const loc = (x) => `to_char(to_timestamp(${x}) at time zone '${TZ}', 'YYYY-MM-DD HH24:MI:SS')`;
  must(sql(`set session_replication_role = replica;
    insert into plants.inverter_holds (plant_id, sn, live_s, history_s, live_n) values (${R}, 'fast8', 120, 360, 60), (${R}, 'slow8', 900, 360, 60);
    insert into public.readings (plant_id, sn, ts, grid_volt_v, device_time) values
      (${R}, 'fast8', ${t}, 0, ${loc(t - 60)}), (${R}, 'slow8', ${t}, 230, ${loc(t - 60)});`), 'votes 8');
  const got = must(sql(`select present || ' ' || (until - ${t}) from private.grid_minutes(${R}, ${t}, ${t} + 60)`), 'until');
  check(got === 'true 900', `the On vote's own freshness holds it (960 s from its upload): ${got}`);
}

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
