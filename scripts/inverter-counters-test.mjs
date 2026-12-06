#!/usr/bin/env node
// SOLAR-789: today's battery and the Lifetime tiles from the inverters' own counters. LOCAL database
// only, at the newest migration (STATE_DB_URL, local-db.mjs). A made-up parallel plant: the master
// holds the CT, both share a bank, one charges while the other discharges (538820 on 3 Dec).
//   1. today's battery in and out: each inverter's newest day counter since the plant's midnight,
//      summed per inverter; yesterday's rows do not count
//   2. lifetime: each inverter's newest lifetime counters, however old, grid x2 (one CT of two)
//   3. an inverter with no reading: neither from the counters (null): a partial sum is worse
//   4. plants.now_figures: lifetime's totals are the counters, each where every inverter has one, else
//      the rows; saved and independence from those as shown; counted names them; flows stay the rows (SOLAR-795)
//   5. yesterday filled from history from 00:04 still gives today's trend at 00:08 (SOLAR-789 item 2)
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P = 789000001, P2 = 789000002;
const sql = (q) => psql(q, ['-At']);
const made = [];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.readings where plant_id in (${P}, ${P2}); delete from public.agg_minute where plant_id = ${P2}; delete from plants.inverter_5m where plant_id in (${P}, ${P2}); delete from plants.plant_5m where plant_id in (${P}, ${P2}); delete from private.inverters where plant_id in (${P}, ${P2}); delete from public.plant_config where plant_id in (${P}, ${P2});
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
made.push(...must(sql(`select 'readings_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(-1, 3) g) x
  where private.ensure_day_partition('readings', d)`), 'day tables').split('\n').filter(Boolean));
const now = Math.floor(Date.now() / 1000), lo = now - 3600; // "midnight" an hour ago
must(sql(`
  set session_replication_role = replica; -- made-up plants: past the guard that drops rows of a plant nobody has
  insert into private.inverters (sn, plant_id) values ('m789', ${P}), ('s789', ${P}), ('a789', ${P2}), ('b789', ${P2});
  insert into public.readings (plant_id, sn, ts, carried, batt_chg_today_kwh, batt_dischg_today_kwh,
                               pv_total_kwh, load_total_kwh, grid_import_total_kwh, grid_export_total_kwh, batt_chg_total_kwh, batt_dischg_total_kwh) values
    -- yesterday's last rows: big day counters that must not count
    (${P}, 'm789', ${lo - 120}, false, 30, 20, 3000, 2500, 330, 70, 1500, 1200),
    (${P}, 's789', ${lo - 120}, false, 25, 25, 2100, 2200, 0, 70, 1500, 1200),
    -- today: an earlier and the newest row each
    (${P}, 'm789', ${lo + 600}, false, 5, 0.2, 3010, 2505, 335, 71, 1505, 1200.2),
    (${P}, 'm789', ${now - 60}, false, 15.1, 0.5, 3030, 2515, 337.3, 71.5, 1515.1, 1200.5),
    (${P}, 's789', ${now - 300}, false, 1.0, 11.9, 2105, 2230, 0, 70.2, 1501, 1211.9),
    (${P2}, 'a789', ${now - 60}, false, 2.0, 1.0, 100, 90, 10, 1, 50, 40);`), 'setup');

const r = JSON.parse(must(sql(`select to_jsonb(c) from plants.inverter_counters(${P}, ${lo}) c`), 'counters'));
check(r.chg === 16.1 && r.dischg === 12.4, `today: in ${r.chg}, out ${r.dischg} (want 16.1, 12.4: per inverter, not netted)`);
const want = [5135, 4745, 674.6, 283.4, 3016.1, 2412.4];
check(JSON.stringify(r.life.map((v) => Math.round(v * 10) / 10)) === JSON.stringify(want), `lifetime ${JSON.stringify(r.life)} (want ${JSON.stringify(want)}: grid x2)`);

// an inverter whose lifetime grid counter is missing: no lifetime grid from the counters, the rest stand
must(sql(`update public.readings set grid_import_total_kwh = null where plant_id = ${P} and sn = 's789' and ts = ${now - 300}`), 'null grid');
const rn = JSON.parse(must(sql(`select to_jsonb(c) from plants.inverter_counters(${P}, ${lo}) c`), 'counters null grid'));
check(rn.life[2] === null && rn.life[0] === 5135, `one inverter without a grid counter: lifetime import ${rn.life[2]} (want null), solar ${rn.life[0]}`);
const r2 = JSON.parse(must(sql(`select to_jsonb(c) from plants.inverter_counters(${P2}, ${lo}) c`), 'counters 2'));
check(r2.life === null && r2.chg === null, `an inverter with no reading: lifetime ${JSON.stringify(r2.life)}, today ${r2.chg} (want null both: the minutes stand)`);

const base = `jsonb_build_object('day', current_date, 'tot', jsonb_build_object('lifetime', to_jsonb(array[1,2,3,4,5,6,7,8,9,10,11,12,13]::float8[])), 'tr', '{}'::jsonb, 'days', '[]'::jsonb)`;
must(sql(`insert into public.plant_config (plant_id, tariff_import) values (${P}, 2) on conflict (plant_id) do update set tariff_import = 2`), 'rate');
const f = JSON.parse(must(sql(`select plants.now_figures(${P}, now(), ${base}, null, '{}'::jsonb, null, array[5135, 4745, null, 283.4, 3016.1, 2412.4]::float8[])->'lifetime'`), 'now_figures'));
// import has no counter (one inverter lacks it): the rows' 3. Independence 1 - 3 / 4745 to 0.1%, saved (4,745 kWh as shown - 3) x 2 (SOLAR-794)
check(f.pv === 5135 && f.load === 4745 && f.imp === 3 && f.exp === 283.4 && f.flows?.pvHome === 7 && f.own === undefined,
  `now_figures: lifetime ${JSON.stringify(f)}`);
check(JSON.stringify(f.counted) === '["pv","load","exp","chg","dischg"]' && f.independence === 99.9 && f.saved === 9484,
  `counted ${JSON.stringify(f.counted)}, independence ${f.independence} (want 99.9), saved ${f.saved} (want 9484)`);
const f0 = JSON.parse(must(sql(`select plants.now_figures(${P}, now(), ${base}, null, '{}'::jsonb, null)->'lifetime'`), 'now_figures without'));
check(f0.pv === 1 && JSON.stringify(f0.counted) === '[]', `no counters: the rows, counted ${JSON.stringify(f0.counted)}`);

// 5. now 00:08 at the plant (default zone); yesterday holds the plant feed's minutes from 00:04 (history.bank_minutes
// builds blocks from those only, SOLAR-811) (today's trend; week,
// month and year compare whole days since SOLAR-793)
const tz = must(sql(`select plants.tz(${P2})`), 'tz');
const at = must(sql(`select extract(epoch from (date_trunc('day', now() at time zone '${tz}') + interval '8 minutes') at time zone '${tz}')::bigint`), 'at');
const pa = must(sql(`select (now() at time zone '${tz}')::date - 1`), 'pa');
const aLo = Number(must(sql(`select public.day_start_epoch_tz('${pa}'::date, '${tz}')`), 'a_lo'));
must(sql(`set session_replication_role = replica;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, grid_w, batt_w, source)
  select ${P2}, ${aLo} + m * 60, 0, 400, 0, -400, 'plantfeed' from generate_series(4, 30) m;
  select plants.minute_blocks(${P2}, ${aLo}, ${aLo} + 1860);
  delete from private.inverters where plant_id = ${P2} and sn = 'b789';`), 'yesterday rows');
const trBase = `jsonb_build_object('day', (to_timestamp(${at}) at time zone '${tz}')::date, 'tot', '{}'::jsonb, 'days', '[]'::jsonb,
  'tr', jsonb_build_object('today', jsonb_build_object('pa', '${pa}', 'ok', true, 'cur', jsonb_build_array(0, 0, 0), 'prev', jsonb_build_array(0, 0, 0))))`;
const m = JSON.parse(must(sql(`select plants.now_figures(${P2}, to_timestamp(${at}), ${trBase}, null, null, null)->'trends'->'today'`), 'trend'));
check(!m.none, `today's trend at 00:08 over a history day starting 00:04: ${JSON.stringify(m)}`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
