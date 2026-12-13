#!/usr/bin/env node
// SOLAR-788: the database part of the 4 Dec audit's small reading fixes. LOCAL database only, at
// the newest migration (STATE_DB_URL, local-db.mjs). Made-up plants:
//   1. grid scale: a two-inverter plant whose slave last read 4 days ago still scales x2; one with
//      no reading yet gives null (the totals step waits); one inverter gives 1; three inverters
//      that all count the grid give 1
//   2. shared battery: two 5-minute inverters uploading 2 minutes apart, same charge and volts,
//      are found sharing one bank
//   4. day totals back to the first month: what the next full totals step starts from (history.day_months)
//   5. grid scale by date: a slave added mid-history keeps the years before it at x1; a slave that
//      stops but stays listed keeps its dated parts; a gap where nothing reads carries the part
//      before; inverters first reading or going quiet hours apart across midnight make no part;
//      the day check takes its day's part, none while today's scale is not known
//   3. strings: a 5-minute uploader also read every minute in between (the same upload again)
//      counts the same kWh as without the repeats, so a repeat never counts twice
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const P0 = 788000000;
const sql = (q) => psql(q, ['-At']);
const made = [];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.readings where plant_id between ${P0} and ${P0 + 21};
    delete from public.strings where plant_id between ${P0} and ${P0 + 21};
    delete from private.inverters where plant_id between ${P0} and ${P0 + 21};
    delete from public.plant_config where plant_id between ${P0} and ${P0 + 21};
    delete from public.plant_energy where plant_id between ${P0} and ${P0 + 21};
    delete from history.month_fetches where plant_id between ${P0} and ${P0 + 21};
    delete from plants.inverter_5m where plant_id between ${P0} and ${P0 + 21};
    delete from plants.string_5m where plant_id between ${P0} and ${P0 + 21};
    delete from plants.plant_5m where plant_id between ${P0} and ${P0 + 21};
    delete from plants.inverter_spans where plant_id between ${P0} and ${P0 + 21};
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
for (const t of ['readings', 'strings']) {
  made.push(...must(sql(`select '${t}_d' || to_char(d, 'YYYYMMDD') from (
      select (now() at time zone 'UTC')::date - g as d from generate_series(-1, 5) g) x
    where private.ensure_day_partition('${t}', d)`), `${t} day tables`).split('\n').filter(Boolean));
}
const now = Math.floor(Date.now() / 1000);

// 1. grid scale
const G2 = P0 + 1, G0 = P0 + 2, G1 = P0 + 3, G3 = P0 + 4, GS = P0 + 8, G31 = P0 + 9;
must(sql(`
  set session_replication_role = replica; -- made-up plants: past the guard that drops rows of a plant nobody has
  insert into private.inverters (sn, plant_id) values
    ('g2m', ${G2}), ('g2s', ${G2}), ('g0m', ${G0}), ('g0s', ${G0}), ('g1', ${G1}), ('g3a', ${G3}), ('g3b', ${G3}), ('g3c', ${G3}), ('gsm', ${GS}), ('gss', ${GS}), ('h3a', ${G31}), ('h3b', ${G31}), ('h3c', ${G31});
  insert into public.readings (plant_id, sn, ts, carried, grid_import_total_kwh) values
    (${G2}, 'g2m', ${now - 120}, false, 340), (${G2}, 'g2s', ${now - 4 * 86400}, false, 0),
    (${G1}, 'g1', ${now - 120}, false, 50),
    (${GS}, 'gss', ${now - 120}, false, 0), (${G31}, 'h3a', ${now - 120}, false, 4000),
    (${G3}, 'g3a', ${now - 120}, false, 5000), (${G3}, 'g3b', ${now - 120}, false, 5100), (${G3}, 'g3c', ${now - 120}, false, 5200);`), 'grid setup');
const scale = (p) => must(sql(`select coalesce(public.q_grid_feed_scale(${p})::text, 'null')`), `scale ${p}`);
check(scale(G2) === '2', `parallel plant, slave quiet 4 days: x${scale(G2)} (want x2)`);
check(scale(G0) === 'null', `parallel plant, no reading yet: ${scale(G0)} (want null: wait)`);
check(scale(GS) === 'null', `parallel plant, only the slave read yet: ${scale(GS)} (want null: the CT one is unread)`);
// Sol follow-up: a parallel plant just linked, only its CT inverter read yet: null (the slave may be a second inverter
// without a counter); one reading for weeks whose other inverter never reads (gone): read / CT
const GN = P0 + 11, GG = P0 + 12;
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('gnm', ${GN}), ('gns', ${GN}), ('ggm', ${GG}), ('ggx', ${GG});
  insert into public.readings (plant_id, sn, ts, carried, grid_import_total_kwh) values
    (${GN}, 'gnm', ${now - 120}, false, 340), (${GG}, 'ggm', ${now - 120}, false, 340), (${GG}, 'ggm', ${now - 4 * 86400}, false, 330);`), 'new and ghost');
check(scale(GN) === 'null', `parallel plant just linked, only the CT inverter read: ${scale(GN)} (want null: wait)`);
check(scale(GG) === '1', `plant reading for days, one listed inverter never reads: x${scale(GG)} (want x1)`);
check(scale(G31) === 'null', `three inverters with their own grid counters, one read yet (new plant): ${scale(G31)} (want null, not x3 or x1)`);
check(scale(G1) === '1', `one inverter: x${scale(G1)}`);
check(scale(G3) === '1', `three inverters, each with its own grid counter: x${scale(G3)}`);

// 2. shared battery, two 5-minute uploaders 2 minutes apart
const B = P0 + 5;
must(sql(`
  set session_replication_role = replica;
  insert into public.plant_config (plant_id, battery_banks) values (${B}, 'per-inverter');
  insert into public.readings (plant_id, sn, ts, carried, batt_soc, batt_voltage_v)
  select ${B}, 'b' || k, t + 120 * k, false, 40 + (t - ${now - 20 * 3600}) / 3600, 52.1
    from generate_series(${now - 20 * 3600}, ${now - 600}, 300) t, generate_series(0, 1) k;`), 'battery setup');
const banks = JSON.parse(must(sql(`select public.battery_banks_detect(${B}, true)`), 'banks'));
check(banks.decided === true && banks.detected === 'shared', `two 5-minute uploaders, 2 min apart: ${banks.detected || 'nothing'} (${banks.pairs} pairs)`);

// 3. strings: repeats of the same upload do not add energy
// The last upload holds 360 s (no readings, so private.hold_s's default); it must end before the
// build, or each build cuts it at its own clock_timestamp() and the two differ by a second (SOLAR-969)
const S1 = P0 + 6, S2 = P0 + 7, t1 = now - (now % 300) - 600, t0 = t1 - 1800;
// a zone whose midnight was over an hour ago, so the half hour is all today's
const tz = (now % 86400) > 2 * 3600 ? 'UTC' : 'Etc/GMT+6';
must(sql(`
  set session_replication_role = replica;
  insert into public.strings (ts, sn, no, volt_v, current_a, power_w, today_kwh, plant_id)
  select t, 'once', 1, 300, 4, 1200, 0, ${S1} from generate_series(${t0}, ${t1}, 300) t;
  insert into public.strings (ts, sn, no, volt_v, current_a, power_w, today_kwh, plant_id)
  select t, 'again', 1, 300, 4, 1200, 0, ${S2} from generate_series(${t0}, ${t1}, 60) t;
  -- the blocks, as each saved reading builds them (the string check reads them, SOLAR-790)
  select plants.blocks_build(${S1}, ${t0}, ${now}), plants.blocks_build(${S2}, ${t0}, ${now});`), 'strings setup');
const def = fs.readFileSync(path.join(REPO, 'supabase/schemas/functions/public/api_string_health.sql'), 'utf8').split('$function$')[1].trim().replace(/;$/, '');
const kwh = (p) => {
  const body = def.replace('public.my_plant(p_plant)', `${p}::bigint`).replace('public.plant_tz((select id from pl))', `'${tz}'::text`);
  if (!body.includes(`${p}::bigint`) || !body.includes(`'${tz}'`)) { console.error('api_string_health changed shape: fix this test'); clean(); process.exit(1); }
  return JSON.parse(must(sql(`select (${body})`), `strings ${p}`)).todayKwh;
};
const once = kwh(S1), again = kwh(S2);
check(once > 0 && once === again, `strings today: one row per upload ${once} kWh, the same upload read every minute ${again} kWh`);

// 4. history.day_months
const D = P0 + 9;
must(sql(`set session_replication_role = replica;
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, synced_at) values
    (${D}, 'month', '2021-06-01', 0, now()), (${D}, 'month', '2021-07-01', 300, now()),
    (${D}, 'day', '2021-07-03', 10, now() - interval '2 days'),
    (${D}, 'day', date_trunc('month', now())::date, 20, now() - interval '10 minutes');`), 'energy rows');
const dm = JSON.parse(must(sql(`select history.day_months(${D})`), 'day_months'));
check(dm.first === '2021-07-01' && !dm.have.includes('2021-07-01') && dm.fresh === true,
  `day_months: first month with solar ${dm.first}, a month with 1 day of 31 not held ${JSON.stringify(dm.have)}, recent fetched within the hour ${dm.fresh}`);
must(sql(`set session_replication_role = replica;
  insert into history.month_fetches (plant_id, month, days, tries) values (${D}, '2021-07-01', 1, 3);`), 'month fetches');
const dm3 = JSON.parse(must(sql(`select history.day_months(${D})`), 'day_months'));
check(dm3.have.includes('2021-07-01'), `day_months: the same month after 3 fetches is held ${JSON.stringify(dm3.have)}`);

// 5. the grid scale by date (SOLAR-790 item 7): a plant whose slave came on 11 Mar 2025 keeps x1
// before it and x2 from it; a plant that never changed has one part, today's scale
const GA = P0 + 13, GB = P0 + 14;
const ep = (d) => `extract(epoch from (date '${d}' + time '12:00') at time zone 'Africa/Johannesburg')::bigint`;
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('gam', ${GA}), ('gas', ${GA}), ('gbm', ${GB}), ('gbs', ${GB});
  insert into public.readings (plant_id, sn, ts, carried, grid_import_total_kwh) values
    (${GA}, 'gam', ${now - 120}, false, 900), (${GA}, 'gas', ${now - 120}, false, 0),
    (${GB}, 'gbm', ${now - 120}, false, 900), (${GB}, 'gbs', ${now - 120}, false, 0);
  insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts) values
    (${GA}, 'gam', ${ep('2024-01-05')}, ${now - 120}), (${GA}, 'gas', ${ep('2025-03-11')}, ${now - 120}),
    (${GB}, 'gbm', ${ep('2024-01-05')}, ${now - 120}), (${GB}, 'gbs', ${ep('2024-01-05')}, ${now - 120});
  insert into plants.inverter_5m (plant_id, sn, ts, covered_s, live_s, grid_in_total) values
    (${GA}, 'gam', ${now - now % 300}, 300, 300, 900), (${GA}, 'gas', ${now - now % 300}, 300, 300, 0),
    (${GB}, 'gbm', ${now - now % 300}, 300, 300, 900), (${GB}, 'gbs', ${now - now % 300}, 300, 300, 0);`), 'scale by date setup');
const scales = (p) => JSON.parse(must(sql(`select public.q_grid_scales(${p})`), `scales ${p}`));
const parts = (p) => scales(p).parts;
const pa = scales(GA), pb = parts(GB);
check(JSON.stringify(pa) === JSON.stringify({ now: 2, parts: [{ from: '2024-01-05', scale: 1 }, { from: '2025-03-11', scale: 2 }] }),
  `slave added 11 Mar 2025: ${JSON.stringify(pa)} (want x1 from 2024-01-05, x2 from 2025-03-11, now x2)`);
check(pb.length === 1 && pb[0].scale === 2, `no change: one part ${JSON.stringify(pb)} (want x2, as q_grid_feed_scale)`);

// a slave that stopped 5 days ago but stays listed: q_grid_feed_scale still says x2 (now), the
// dated parts keep x2 while it read and x1 from 2 days past its last reading
const GC = P0 + 15, GD = P0 + 16;
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('gcm', ${GC}), ('gcs', ${GC}), ('gdm', ${GD}), ('gds', ${GD});
  insert into public.readings (plant_id, sn, ts, carried, grid_import_total_kwh) values
    (${GC}, 'gcm', ${now - 120}, false, 900), (${GC}, 'gcs', ${now - 5 * 86400}, false, 0),
    (${GD}, 'gdm', ${now - 120}, false, 900), (${GD}, 'gds', ${now - 120}, false, 0);
  insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts) values
    (${GC}, 'gcm', ${ep('2024-01-05')}, ${now - 120}), (${GC}, 'gcs', ${ep('2025-03-11')}, ${now - 5 * 86400}),
    (${GD}, 'gdm', ${ep('2024-01-05')}, ${ep('2024-06-01')}), (${GD}, 'gds', ${ep('2024-01-05')}, ${ep('2024-06-01')}),
    (${GD}, 'gdm', ${ep('2024-07-01')}, ${now - 120}), (${GD}, 'gds', ${ep('2024-07-01')}, ${now - 120});
  insert into plants.inverter_5m (plant_id, sn, ts, covered_s, live_s, grid_in_total) values
    (${GC}, 'gcm', ${now - now % 300}, 300, 300, 900), (${GC}, 'gcs', ${now - 5 * 86400 - now % 300}, 300, 300, 0),
    (${GD}, 'gdm', ${now - now % 300}, 300, 300, 900), (${GD}, 'gds', ${now - now % 300}, 300, 300, 0);`), 'stopped slave, gap setup');
const stop = must(sql(`select ((to_timestamp(${now - 5 * 86400}) at time zone 'Africa/Johannesburg')::date + 3)::text`), 'stop day');
const pc = scales(GC);
check(pc.now === 2 && JSON.stringify(pc.parts) === JSON.stringify([{ from: '2024-01-05', scale: 1 }, { from: '2025-03-11', scale: 2 }, { from: stop, scale: 1 }]),
  `slave stopped, still listed: ${JSON.stringify(pc)} (want x1, x2 from 2025-03-11, x1 from ${stop}; now x2)`);
const pd = parts(GD);
check(JSON.stringify(pd) === JSON.stringify([{ from: '2024-01-05', scale: 2 }]),
  `nothing read 4 Jun-30 Jun 2024: ${JSON.stringify(pd)} (want x2 throughout: the gap carries the part before)`);
// a fresh plant whose blocks hold no counter yet: the raw readings tell the CT, as q_grid_feed_scale
const GE = P0 + 17;
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('gem', ${GE}), ('ges', ${GE});
  insert into public.readings (plant_id, sn, ts, carried, grid_import_total_kwh) values
    (${GE}, 'gem', ${now - 120}, false, 900), (${GE}, 'ges', ${now - 120}, false, 0);
  insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts) values
    (${GE}, 'gem', ${now - 3600}, ${now - 120}), (${GE}, 'ges', ${now - 3600}, ${now - 120});`), 'fresh plant setup');
const pe = scales(GE);
check(pe.now === 2 && pe.parts.length === 1 && pe.parts[0].scale === 2, `fresh plant, no block counters: ${JSON.stringify(pe)} (want x2, as now)`);
// linked together, first read 4 minutes apart across midnight, all quiet 10 minutes apart across
// midnight: one part, carried; and a fresh plant whose second inverter has not read (now unknown)
const GLK = P0 + 18, GH = P0 + 19, GF = P0 + 20;
const at = (d, t) => `extract(epoch from (date '${d}' + time '${t}') at time zone 'Africa/Johannesburg')::bigint`;
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('gkm', ${GLK}), ('gks', ${GLK}), ('ghm', ${GH}), ('ghs', ${GH}), ('gfm', ${GF}), ('gfs', ${GF});
  insert into public.readings (plant_id, sn, ts, carried, grid_import_total_kwh) values
    (${GLK}, 'gkm', ${now - 120}, false, 900), (${GLK}, 'gks', ${now - 120}, false, 0),
    (${GH}, 'ghm', ${now - 120}, false, 900), (${GH}, 'ghs', ${now - 120}, false, 0),
    (${GF}, 'gfm', ${now - 120}, false, 900);
  insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts) values
    (${GLK}, 'gkm', ${at('2025-05-01', '23:58')}, ${now - 120}), (${GLK}, 'gks', ${at('2025-05-02', '00:02')}, ${now - 120}),
    (${GH}, 'ghm', ${at('2024-01-05', '12:00')}, ${at('2024-06-01', '23:55')}), (${GH}, 'ghs', ${at('2024-01-05', '12:00')}, ${at('2024-06-02', '00:05')}),
    (${GH}, 'ghm', ${at('2024-06-06', '23:58')}, ${now - 120}), (${GH}, 'ghs', ${at('2024-06-07', '00:02')}, ${now - 120}),
    (${GF}, 'gfm', ${now - 3600}, ${now - 120});`), 'stagger setup');
check(JSON.stringify(parts(GLK)) === JSON.stringify([{ from: '2025-05-01', scale: 2 }]), `first reads 4 min apart across midnight: ${JSON.stringify(parts(GLK))} (want x2 from 2025-05-01)`);
check(JSON.stringify(parts(GH)) === JSON.stringify([{ from: '2024-01-05', scale: 2 }]), `quiet 10 min apart across midnight, a gap, back 4 min apart across midnight: ${JSON.stringify(parts(GH))} (want x2 throughout)`);
const GI = P0 + 21;
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('gim', ${GI}), ('gin', ${GI});
  insert into public.readings (plant_id, sn, ts, carried, grid_import_total_kwh) values (${GI}, 'gim', ${now - 120}, false, 900), (${GI}, 'gin', ${now - 120}, false, 0);
  insert into plants.inverter_spans (plant_id, sn, from_ts, last_ts) values
    (${GI}, 'gim', ${at('2024-01-05', '12:00')}, ${at('2024-06-01', '12:00')}), (${GI}, 'gim', ${at('2024-06-06', '23:58')}, ${now - 120}),
    (${GI}, 'gin', ${at('2024-06-07', '00:02')}, ${now - 120});`), 'new slave after a gap setup');
check(JSON.stringify(parts(GI)) === JSON.stringify([{ from: '2024-01-05', scale: 1 }, { from: '2024-06-07', scale: 2 }]),
  `a new slave the day after the plant came back: ${JSON.stringify(parts(GI))} (want x1, x2 from 2024-06-07)`);
check(scales(GF).now === null, `second inverter not read yet: now ${scales(GF).now} (want null)`);
// the day check's scale: the line of plants.day_check, run for a day
const dcLine = fs.readFileSync(path.join(REPO, 'supabase/schemas/functions/plants/day_check.sql'), 'utf8')
  .match(/scale double precision := (\(with[\s\S]*?limit 1\));/);
if (!dcLine) { console.error('plants.day_check changed shape: fix this test'); clean(); process.exit(1); }
const dcRaw = (p, d) => must(sql(`select ${dcLine[1].replaceAll('p_plant', String(p)).replaceAll('p_day', `date '${d}'`)}`), 'day check scale');
const dcScale = (p, d) => Number(dcRaw(p, d));
check(dcScale(GA, '2023-06-01') === 1 && dcScale(GA, '2025-03-10') === 1 && dcScale(GA, '2025-03-11') === 2 && dcScale(GB, '2026-01-01') === 2,
  `day check scale by day: ${[dcScale(GA, '2023-06-01'), dcScale(GA, '2025-03-10'), dcScale(GA, '2025-03-11'), dcScale(GB, '2026-01-01')]} (want 1 1 2 2)`);
check(dcScale(GC, stop) === 1 && dcScale(GC, '2026-01-01') === 2 && dcRaw(GF, '2026-01-01') === '',
  `day check scale: stopped slave ${dcScale(GC, stop)} after, ${dcScale(GC, '2026-01-01')} before; now unknown '${dcRaw(GF, '2026-01-01')}' (want 1, 2, none)`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
