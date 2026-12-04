#!/usr/bin/env node
// SOLAR-785: a row is not a minute. An inverter that uploads every 5 minutes leaves a strings row
// every ~5 minutes, and a 5-minute slot of agg_minute can hold fewer than 5 minutes. LOCAL database
// only, at the newest migration (STATE_DB_URL, local-db.mjs). One made-up plant:
//   1. the string check's kWh: one string at 1,200 W with a row every 300 s today counts each row
//      for the time to the next one (at most 360 s), so it reads 1.2 kW x the hours, not a fifth
//   2. the day's flows: a slot with 2 minutes at 1,000 W counts 2 minutes, not 5
//   3. Equipment's inverter list: the newest reading is a minute with no strings row (a skipped
//      upload); the strings of the upload 3 minutes before still show
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const P = 785000001, SN = 'fm785', TZ = 'Africa/Johannesburg';
const sql = (q) => psql(q, ['-At']);
const made = [];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.strings where plant_id = ${P}; delete from public.readings where plant_id = ${P};
    delete from public.agg_minute where plant_id = ${P}; delete from private.inverters where sn = '${SN}';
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
const last = t0 + Math.floor((now - t0 - 60) / 300) * 300; // the newest 5-minute row, a minute or more ago
const nowMin = now - (now % 60);
must(sql(`
  set session_replication_role = replica; -- made-up plant: past the guard that drops rows of a plant nobody has
  insert into private.inverters (sn, plant_id) values ('${SN}', ${P});
  insert into public.strings (ts, sn, no, volt_v, current_a, power_w, plant_id)
  select m, '${SN}', 1, 300, 4, 1200, ${P} from generate_series(${t0}, ${last}, 300) m;
  -- a reading every minute (carried between uploads), up to this minute
  insert into public.readings (ts, sn, plant_id, pv_w) select m, '${SN}', ${P}, 1200 from generate_series(${t0}, ${nowMin}, 60) m;
  -- yesterday 10:00: one slot with 2 minutes, the next with all 5, all solar going to the home
  insert into public.agg_minute (ts, plant_id, pv_w, load_w, batt_w, grid_w)
  select ${t0} - 14 * 3600 + m * 60, ${P}, 1000, 1000, 0, 0 from unnest(array[0, 1, 5, 6, 7, 8, 9]) m;`), 'setup');

// 1. the string check, its own statement with the plant and zone put in (as string-health-read-test)
const sh = body('public/api_string_health.sql').split('$function$')[1].trim().replace(/;$/, '')
  .replace('public.my_plant(p_plant)', `${P}::bigint`).replace('public.plant_tz((select id from pl))', `'${TZ}'::text`);
if (!sh.includes(`${P}::bigint`) || !sh.includes(`'${TZ}'`)) { console.error('api_string_health changed shape: fix this test'); clean(); process.exit(1); }
const got = Number(JSON.parse(must(sql(sh), 'string check')).todayKwh);
const want = 1.2 * (last - t0 + Math.min(now - last, 360)) / 3600;
check(Math.abs(got - want) <= Math.max(0.02, want * 0.01), `string kWh today ${got.toFixed(2)}, held rows say ${want.toFixed(2)}`);

// 2. the flows of yesterday: 7 minutes at 1 kW = 0.117 kWh solar to home
const yday = must(sql(`select public.today_tz('${TZ}') - 1`), 'yesterday');
const f = JSON.parse(must(sql(`select to_json(plants.day_flows_raw(${P}, '${yday}'))`), 'flows'));
check(f && Math.abs(f[0] - 7 / 60) < 0.001, `solar to home ${f && f[0].toFixed(3)} kWh, 7 minutes at 1 kW say ${(7 / 60).toFixed(3)}`);

// 3. Equipment's list, as a function of the session with the plant put in
const inv = body('public/api_inverters.sql').replace(/CREATE OR REPLACE FUNCTION public\.api_inverters\([^)]*\)/, 'CREATE FUNCTION pg_temp.inv785()')
  .replace('public.my_plant(p_plant)', `${P}::bigint`);
if (!inv.includes('pg_temp.inv785()') || !inv.includes(`${P}::bigint`)) { console.error('api_inverters changed shape: fix this test'); clean(); process.exit(1); }
const list = JSON.parse(must(sql(`${inv}\nselect pg_temp.inv785();`), 'inverter list').split('\n').at(-1));
const st = list[0] && list[0].pv.strings;
check(nowMin > last && st && st.length === 1 && st[0].power === 1200, `strings on a minute with no strings row: ${JSON.stringify(st)}`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
