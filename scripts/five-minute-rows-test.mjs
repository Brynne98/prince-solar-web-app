#!/usr/bin/env node
// SOLAR-785: a row is not a minute. Loggers upload every 1, 2, 5, 10 minutes or other, and leave a
// strings row that often; a 5-minute block can cover fewer than 5 minutes. LOCAL
// database only, at the newest migration (STATE_DB_URL, local-db.mjs). One made-up plant with four
// inverters uploading every 1, 2, 5 and 10 minutes (their readings' device times say so):
//   1. the string check's kWh (from the blocks): each inverter's string at 1,200 W counts each row for
//      the time to the next one, at most its hold (95th-percentile gap x 1.25, 120-900 s), so each reads 1.2 kW x the hours
//   2. the day's flows: a block covering 2 minutes at 1,000 W counts 2 minutes, not 5 (SOLAR-790: from the blocks)
//   3. Equipment's inverter list: the newest reading is a minute with no strings row (a skipped
//      upload); each inverter's strings of its last upload still show
//   4. a 10-minute logger's strings 8 min old still show; 20 min old (over its hold) don't
//   (readings carry impossible upload times, '2026-02-30' and '0000-00-00', one the newest: skipped, nothing throws)
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const P = 785000001, SN = 'fm785', TZ = 'Africa/Johannesburg', PACES = [1, 2, 5, 10];
const sn = (c) => `${SN}-${c}`;
const sql = (q) => psql(q, ['-At']);
const made = [];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.strings where plant_id = ${P}; delete from public.readings where plant_id = ${P};
    delete from private.inverters where plant_id = ${P};
    delete from plants.inverter_holds where plant_id = ${P};
    delete from plants.inverter_5m where plant_id = ${P}; delete from plants.string_5m where plant_id = ${P};
    delete from plants.plant_5m where plant_id = ${P};
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
const body = (file) => fs.readFileSync(path.join(REPO, 'supabase/schemas/functions', file), 'utf8');

clean();
// today's and yesterday's day tables, where missing (the ones this made go at the end)
made.push(...must(sql(`select t || '_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(-1, 2) g) x, unnest(array['strings', 'readings']) t
  where private.ensure_day_partition(t, d)`), 'day tables').split('\n').filter(Boolean));

const t0 = Number(must(sql(`select public.day_start_epoch_tz(public.today_tz('${TZ}'), '${TZ}')`), 't0'));
const now = Math.floor(Date.now() / 1000);
if (now - t0 < 1800) { console.log('skip  under 30 min since local midnight: run again later'); clean(); process.exit(0); }
// each pace's newest row, a minute or more ago
const last = (c) => t0 + Math.floor((now - t0 - 60) / (c * 60)) * (c * 60);
const nowMin = now - (now % 60);
const h0 = t0 - 24 * 3600; // readings from a day before midnight, so each pace has its 50 gaps to measure
must(sql(`
  set session_replication_role = replica; -- made-up plant: past the guard that drops rows of a plant nobody has
  insert into private.inverters (sn, plant_id) select '${SN}-' || c, ${P} from unnest(array[${PACES}]) c;
  insert into public.strings (ts, sn, no, volt_v, current_a, power_w, plant_id)
  select m, '${SN}-' || c, 1, 300, 4, 1200, ${P} from unnest(array[${PACES}]) c, generate_series(${t0}, ${nowMin}, c * 60) m
   where m <= ${t0} + (${now} - ${t0} - 60) / (c * 60) * (c * 60);
  -- a reading every minute (carried between uploads), up to this minute; its device time is the last upload's
  insert into public.readings (ts, sn, plant_id, pv_w, device_time)
  select m, '${SN}-' || c, ${P}, 1200, to_char(to_timestamp(${h0} + (m - ${h0}) / (c * 60) * (c * 60)) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    from unnest(array[${PACES}]) c, generate_series(${h0}, ${nowMin}, 60) m;
  -- yesterday 10:00: a block covering 2 minutes, the next all 5, 1,000 W, all solar going to the home
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh, batt_pos_wh, batt_neg_wh, voted_s, grid_off_s)
  values (${P}, ${t0} - 14 * 3600, '${SN}-1', 120, 120, 1000 * 2 / 60.0, 1000 * 2 / 60.0, 0, 0, 0, 0, 0, 0),
         (${P}, ${t0} - 14 * 3600 + 300, '${SN}-1', 300, 300, 1000 * 5 / 60.0, 1000 * 5 / 60.0, 0, 0, 0, 0, 0, 0);
  insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s)
  values (${P}, ${t0} - 14 * 3600, 120, 0, 0, 0, 0), (${P}, ${t0} - 14 * 3600 + 300, 300, 0, 0, 0, 0);`), 'setup');

// two older readings with an impossible upload time (they fit the pattern): skipped, nothing throws
must(sql(`set session_replication_role = replica;
  update public.readings set device_time = '2026-02-30 10:00:00' where plant_id = ${P} and sn = '${sn(5)}' and ts = ${nowMin} - 3600;
  update public.readings set device_time = '0000-00-00 00:00:00' where plant_id = ${P} and sn = '${sn(5)}' and ts = ${nowMin} - 3540;
  update public.readings set device_time = '2026-02-30 10:00:00' where plant_id = ${P} and sn = '${sn(2)}' and ts = ${nowMin};
  -- the planner's row counts for the day's ~6,000 rows just bulk-inserted: on a fresh database (CI)
  -- they say "empty" until autovacuum runs, and the build below took 7-20 min on that plan, not 1 s
  analyze public.readings, public.strings;
  -- the holds as the hourly job stores them (SOLAR-790)
  select private.holds_refresh(${P});
  -- the blocks, as each saved reading builds them (SOLAR-790: the string check reads them)
  select plants.blocks_build(${P}, ${t0} - 1800, ${now});`), 'bad times');
check(must(sql(`select coalesce(private.device_ts('2026-02-30 10:00:00')::text, 'null') || ' ' || coalesce(private.device_ts('0000-00-00 00:00:00')::text, 'null') || ' ' || private.device_ts('2026-12-05 01:02:03')`), 'device_ts')
  === 'null null 2026-12-05 01:02:03', 'device_ts: impossible times are null, a real one reads');

// 1. the string check, its own statement with the plant and zone put in (as string-health-read-test)
const sh = body('public/api_string_health.sql').split('$function$')[1].trim().replace(/;$/, '')
  .replace('public.my_plant(p_plant)', `${P}::bigint`).replace('public.plant_tz((select id from pl))', `'${TZ}'::text`);
if (!sh.includes(`${P}::bigint`) || !sh.includes(`'${TZ}'`)) { console.error('api_string_health changed shape: fix this test'); clean(); process.exit(1); }
const health = JSON.parse(must(sql(sh), 'string check'));
for (const c of PACES) {
  const got = Number(health.inverters.find((i) => i.sn === sn(c)).strings[0].todayKwh);
  const want = 1.2 * (last(c) - t0 + Math.min(now - last(c), Math.min(900, Math.max(120, Math.round(1.25 * c * 60))))) / 3600;
  check(Math.abs(got - want) <= Math.max(0.02, want * 0.01), `every ${c} min: string kWh today ${got.toFixed(2)}, held rows say ${want.toFixed(2)}`);
}

// 2. the flows of yesterday: 7 minutes at 1 kW = 0.117 kWh solar to home
const yday = must(sql(`select public.today_tz('${TZ}') - 1`), 'yesterday');
const f = JSON.parse(must(sql(`select to_json(plants.day_flows_raw(${P}, '${yday}'))`), 'flows'));
check(f && Math.abs(f[0] - 7 / 60) < 0.001, `solar to home ${f && f[0].toFixed(3)} kWh, 7 minutes at 1 kW say ${(7 / 60).toFixed(3)}`);

// 2b. the day graph's and the CSV's slots (SOLAR-790 step 3): a block covering 2 minutes at 1,000 W
//     reads 1,000 W, not 400 (its watts over the seconds it covers); read live, so not the brand's estimate
const sl = must(sql(`select round(pv_w) || ' ' || round(load_w) || ' ' || est from plants.block_slots(${P}, ${t0} - 14 * 3600, ${t0} - 14 * 3600 + 300)`), 'slots');
check(sl === '1000 1000 false', `day graph slot: a 2-minute block at 1 kW reads 1000 W (${sl})`);

// 3. Equipment's list, as a function of the session with the plant put in
const inv = body('public/api_equipment.sql').replace(/CREATE OR REPLACE FUNCTION public\.api_equipment\([^)]*\)/, 'CREATE FUNCTION pg_temp.inv785()')
  .replace('public.my_plant(p_plant)', `${P}::bigint`);
if (!inv.includes('pg_temp.inv785()') || !inv.includes(`${P}::bigint`)) { console.error('api_equipment changed shape: fix this test'); clean(); process.exit(1); }
const listed = () => JSON.parse(must(sql(`${inv}\nselect pg_temp.inv785();`), 'inverter list').split('\n').at(-1)).inverters;
const two = listed().find((i) => i.sn === sn(2));
check(two && two.readAt === null, `an impossible upload time on the newest reading: no readAt, nothing throws (${two && two.readAt})`);
for (const i of listed()) {
  const st = i.pv.strings;
  check(st.length === 1 && st[0].power === 1200, `${i.sn}: strings shown ${nowMin - Math.max(...PACES.map((c) => i.sn === sn(c) ? last(c) : 0))} s after its last upload`);
}

// 4. the 10-minute logger's last upload 8 min back: still shown (its hold is 12.5 min, not 6);
//    20 min back: not shown, an outage
const lastAt = (age) => must(sql(`set session_replication_role = replica;
  delete from public.strings where plant_id = ${P} and sn = '${sn(10)}' and ts >= ${nowMin} - ${age};
  insert into public.strings (ts, sn, no, volt_v, current_a, power_w, plant_id) values (${nowMin} - ${age}, '${sn(10)}', 1, 300, 4, 1200, ${P});`), 'move');
lastAt(480);
check(listed().find((i) => i.sn === sn(10)).pv.strings.length === 1, 'every 10 min, last strings 8 min old: shown');
lastAt(1200);
const ten = listed().find((i) => i.sn === sn(10));
check(ten.pv.strings.length === 0, `every 10 min, last strings over 20 min old: none shown (${JSON.stringify(ten.pv.strings)})`);

// 5. silent 10 days, its raw minutes gone (kept 8 days, SOLAR-790 step 4): Equipment still lists each
//    inverter and its battery from its newest blocks (SOLAR-790 plan 2), the block's time as its reading
//    time (not a block with no live reading; one inverter silent a day longer still listed; strings up to
//    15 min back)
const ts5 = Math.floor((nowMin - 10 * 86400) / 300) * 300;
must(sql(`set session_replication_role = replica;
  delete from public.strings where plant_id = ${P}; delete from public.readings where plant_id = ${P};
  delete from plants.inverter_5m where plant_id = ${P}; delete from plants.string_5m where plant_id = ${P};
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, soc_last, pv_total, batt_c_max)
    select ${P}, t, s, 300, 300, 55, 1234, 25 from unnest(array[${PACES.map((c) => `'${sn(c)}'`).join(', ')}]) s, unnest(array[${ts5} - 300, ${ts5}]) t;
  -- 900 W and 700 W over the block's 300 s
  insert into plants.string_5m (plant_id, ts, sn, no, covered_s, wh, volt_avg)
    select ${P}, t, s, 1, 300, case when t = ${ts5} - 300 then 75 else 58.3 end, 300
      from unnest(array[${PACES.filter((c) => c !== 5).map((c) => `'${sn(c)}'`).join(', ')}]) s, unnest(array[${ts5} - 600, ${ts5} - 300]) t;
  -- a second string read only in the older block: not mixed into the newest block's list
  insert into plants.string_5m (plant_id, ts, sn, no, covered_s, wh, volt_avg) values (${P}, ${ts5} - 600, '${sn(1)}', 2, 300, 58.3, 300);
  -- one inverter's last strings over 15 min before its newest block: none shown
  insert into plants.string_5m (plant_id, ts, sn, no, covered_s, wh, volt_avg) values (${P}, ${ts5} - 1200, '${sn(5)}', 1, 300, 58.3, 300);
  -- the newest block: no live reading (the brand's history only), no strings
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, soc_last)
    select ${P}, ${ts5} + 300, s, 120, 0, 11 from unnest(array[${PACES.map((c) => `'${sn(c)}'`).join(', ')}]) s;
  -- one inverter silent a day before the rest
  delete from plants.inverter_5m where plant_id = ${P} and sn = '${sn(10)}' and ts >= ${ts5} - 300;
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, soc_last, pv_total, batt_c_max) values (${P}, ${ts5} - 86400, '${sn(10)}', 300, 300, 55, 1234, 25);
  insert into plants.string_5m (plant_id, ts, sn, no, covered_s, wh, volt_avg) values (${P}, ${ts5} - 86400, '${sn(10)}', 1, 300, 75, 300);`), 'silent 10 days');
const eq = JSON.parse(must(sql(`${inv}\nselect pg_temp.inv785();`), 'equipment').split('\n').at(-1));
check(eq.inverters.length === PACES.length && eq.inverters.every((i) => i.readAt === (i.sn === sn(10) ? ts5 - 86400 : ts5) && i.battery.soc === 55 && i.pv.total === 1234
  && (i.sn === sn(5) ? i.pv.strings.length === 0 : i.pv.strings.length === 1 && i.pv.strings[0].power === 900)),
  `silent 10 days: every inverter listed from its newest blocks (${JSON.stringify(eq.inverters.map((i) => [i.sn, i.readAt - ts5, i.battery.soc, i.pv.strings.length]))})`);
check(eq.battery.packs >= 1, `silent 10 days: its battery packs still counted (${eq.battery.packs})`);
// the block keeps the inverter's sign (+ = discharging by default); Equipment's signedPower is + = charging
must(sql(`update plants.inverter_5m set batt_pos_wh = 50, batt_neg_wh = 0 where plant_id = ${P} and sn = '${sn(1)}' and ts = ${ts5}`), 'battery out');
const b1 = JSON.parse(must(sql(`${inv}\nselect pg_temp.inv785();`), 'equipment').split('\n').at(-1)).inverters.find((i) => i.sn === sn(1));
check(b1.battery.signedPower === -600, `silent 10 days: 600 W out of the battery reads -600 W, as a raw reading does (${b1.battery.signedPower})`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
