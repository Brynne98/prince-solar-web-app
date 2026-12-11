#!/usr/bin/env node
// SOLAR-790: plants.blocks_build, the one 5-minute block builder. LOCAL database only, at the newest
// migration (STATE_DB_URL, local-db.mjs). Made-up plants on a past day (2026-11-20 UTC), readings
// written straight into public.readings / public.inverter_history / public.strings, then built:
//   1. a reading holds to the next one: uploads every 1, 2 and 5 min at 1,200 W read 100 Wh a block
//   2. a 10-minute uploader holds 360 s until 5 of its gaps are seen, then its gap x 1.5
//   3. jitter (50-70 s gaps) sums to the watts times the seconds
//   4. a reading split at a block edge and at midnight
//   5. carried rows (same upload time) stop counting at the cap after the last fresh upload
//   6. history under a live reading is not used, and takes over where it stops; live and history overlap built twice: same blocks
//   7. a rebuild with the raw readings gone never cuts a block down
//   8. three inverters, one importing, one exporting: each keeps its own in and out; the plant buys
//      the net; one inverter missing a moment: the plant does not count that moment
//   9. grid off: a dated 0 V is Off for the seconds it holds; one inverter On is On for the plant
//  10. strings every 5 minutes: 100 Wh a block at 1,200 W
//  11. the battery's own sign is kept: +500 W is batt_pos, -500 W batt_neg
//  12. three-phase: L1 kept in history (the other legs are shown live only)
//  13. poll_commit builds the blocks of the readings it saves
//  14. the day check: blocks that match the inverter's counters pass (no alarm row); a counter twice
//      the blocks fails the plant's admin alarm, with the figure named
//  15. a dead logger's repeats past the cap do not stop history taking over
//  16. temperature-only history rows cover nothing; a block with no power reading has no kWh
//  17. no block covers time not yet come
//  18. within the raw readings' days a rebuild is the truth, even with fewer seconds
//  19. the plant's grid vote is the newest evidence's: an older On does not outvote a newer Off
//  20. strings: repeats past the cap stop counting; the counter held over midnight is not today's
//  21. a 5-minute logger's battery is judged over 7 days: a day 6% over its counter, the week even, passes
//  22. a logger dead for an hour, its last upload repeated each minute: counts its hold, no more
//  23. an upload time that is no date (0000-00-00) does not stop the build
//  24. a held read (the last balanced watts) and then a settled read of the same upload: the settled one counts
//  25. a counter that went back (a reset) is not judged
//  26. a past window is built with the hold as of then, not today's stored one (a logger that sped up)
//  27. a new 10-minute logger (2 gaps seen, under 50): held 750 s, not 360 (upload_hold)
//  28. the day check with no battery watts but battery counters: kept unflagged, no error
//  29. poll_commit: an upload 25 min late (by its device time) lands in its own block
//  30. poll_commit while another build holds the block: the minute is kept, the build gives up in 2 s
//  31. a learned hold is kept through a silence (a refresh with under 2 gaps says nothing new)
//  32. inside the raw readings' days a block the rebuild leaves empty goes (inverter and plant)
//  33. a history sample cut by a short live hold goes on after it, to its own hold
//  34. two uploads dated the same second: the later read counts
//  35. the day check: a figure with watts half the day is kept unflagged; the others are judged
//  36. the day check: a counter read 25 min before midnight counts against the blocks after its read
//  37. a 5-minute logger's 7 days: a battery counter reset mid-week, hidden by the growth after it: not judged
//  38. a history sample going on after a live hold votes as of its own time, not the resume's
//  39. the day check: a last block before midnight without the battery counter: the block before it is the boundary
//  40. the day check: the plant's grid counts between the meter inverter's boundary blocks
//  41. the day check: battery counters moving with no battery watts: the balance is not covered
//  42. an upload read 14 min late builds its block; a rebuild whose window ends before the read keeps it
//  43. poll_commit with two plants, the first's build held by another: the second is still built
//  44. the day check: two inverters with different boundary blocks: the plant's grid is not judged
//  45. an inverter whose only read held out before the window is not one of the plant's inverters there
//  47. SOLAR-811: one inverter read to 10:02 (held 120 s), the plant feed's minutes 10:03 and 10:04: the
//      feed counts for the 60 s no reading covers, beside the inverter's block, in the figures, the
//      slot's watts and the plant's grid; built again: the same; the inverter's history filling the gap: gone
//  48. two inverters: where one reads, the feed adds the other's share (the feed less the one read); where
//      neither, the feed; the plant's grid takes the feed's where not both are known
//  49. a block stored summed before (not rest) with the feed's minutes: a rest block once the rest and the
//      inverters cover as much; one standing for more (converted history) stays, alone
//  50. the battery: two inverters discharging 500 W each (+ is discharging), the feed's -1,000 W (+ = charging)
//      where one or neither reads: discharged 1,000 W all 5 minutes, nothing charged
//  51. the battery turning round inside a feed minute one inverter read: the other's share in and out kept apart
//  52. a block stored summed with the plant's grid for 5 minutes: no rest block while the grid would be known shorter
//  53. an old block of the feed's minutes only, the minutes then gone: an inverter's history coming in later
//      does not count beside the rest block that already holds the plant
//  54. A reads the whole block, B none of it: the rest has no seconds of its own but B's share counts, in
//      the day's flows too
//  55. an old block whose stored inverter row this build can't see again (raw readings gone), the other inverter
//      silent, the feed's minutes coming in: stored as before, a summed block standing alone, its grid too
//  56. a slot with a rest block: its peak is never below its average
//  57. ... a refill of one minute, then the other four: the summed block takes all five
//  58. ... every inverter's stored block covers 300 s, no plant grid stored, one feed minute of grid only: its grid is
//      kept and the inverter's block still counts; marked as the feed's (plant_5m.feed_s), not a scale slot (SOLAR-888)
//  59. ... a summed block of one minute there before, inverter and grid stored for 300 s: a refill of five takes it to five
//  60. ... off grid, the inverter's stored block 300 s, a summed block of two minutes, this build sees the inverter 240 s and
//      the same two feed minutes: the summed block gives way, the inverter's 300 Wh counts
//  61. ... a summed block of 300 s, the plant's grid stored 60 s, this build knows the grid 180 s from the inverter and the
//      feed's two minutes of grid only: the plant's grid is the inverter's 180 s
//  62. ... off grid, the inverter's stored block 300 s of home only, this build reads it 120 s, a summed block of two
//      minutes of solar: a refill of five minutes of solar takes the summed block to five, not deleted
//  63. SOLAR-887: the feed's scale slots (public.q_day_agg): 'poller' the slots read live; 'history' also those
//      from the brand's history alone, not one with a plant block (the feed's rest or summed minutes) or one an
//      inverter misses
//  64. SOLAR-888: every block whose rest holds grid marked as the feed's; none marked without the feed's minutes
//  65. SOLAR-888: an equal-length rebuild whose grid is all the feed's keeps the measured grid stored
//  66. SOLAR-932: a day past the minute rows whose blocks were made from the old 5-minute rows (top watts,
//      no second): the day graph (public.api_day) gives each peak its watts and its slot's start
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql, session, said } from './local-db.mjs';

const P = 790000001, DAY = '2026-11-20';
const T0 = Date.parse(`${DAY}T00:00:00Z`) / 1000;
const sql = (q) => psql(q, ['-At']);
const SNS = ['b790a', 'b790b', 'b790c', 'b790d', 'b790e', 'b790f', 'b790g', 'b790h', 'b790i', 'b790j'];
const PLANTS = Array.from({ length: 69 }, (_, i) => P + i);
const made = [];
const clean = () => {
  const ids = PLANTS.join(',');
  const r = sql(`set session_replication_role = replica;
    delete from public.readings where plant_id in (${ids}); delete from public.strings where plant_id in (${ids});
    delete from public.inverter_history where plant_id in (${ids}); delete from plants.inverter_5m where plant_id in (${ids});
    delete from plants.feed_minute where plant_id in (${ids});
    delete from plants.string_5m where plant_id in (${ids}); delete from plants.plant_5m where plant_id in (${ids});
    delete from plants.day_checks where plant_id in (${ids}); delete from plants.inverter_holds where plant_id in (${ids}); delete from plants.inverter_spans where plant_id in (${ids});
    delete from private.nightly_plants where plant_id in (${ids});
    delete from private.job_checks where name in (${PLANTS.map((p) => `'reading:${p}','nightly:${p}'`).join(',')});
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what, got) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}${ok ? '' : `  (got ${JSON.stringify(got)})`}`); if (!ok) failed++; };
const near = (a, b, tol = 0.5) => a != null && Math.abs(a - b) <= tol;

// an upload time as SunSynk sends it: the plant's local time (Johannesburg, UTC+2)
const dt = (ts) => new Date((ts + 7200) * 1000).toISOString().slice(0, 19).replace('T', ' ');
// one live reading row: ts, sn, plant, fields
const rd = (plant, sn, ts, f = {}) => {
  const v = { pv_w: null, load_w: null, grid_w: null, batt_power_w: null, batt_w: null, batt_soc: null, grid_volt_v: null,
    grid_volt_l2_v: null, grid_volt_l3_v: null, device_time: dt(ts), carried: false, ...f };
  const q = (x) => (x == null ? 'null' : typeof x === 'string' ? `'${x}'` : x);
  return `(${ts}, '${sn}', ${plant}, ${q(v.pv_w)}, ${q(v.load_w)}, ${q(v.grid_w)}, ${q(v.batt_power_w)}, ${q(v.batt_w)}, ${q(v.batt_soc)}, ${q(v.grid_volt_v)}, ${q(v.grid_volt_l2_v)}, ${q(v.grid_volt_l3_v)}, ${q(v.device_time)}, ${v.carried})`;
};
const putReadings = (rows) => rows.length && must(sql(`set session_replication_role = replica; insert into public.readings (ts, sn, plant_id, pv_w, load_w, grid_w, batt_power_w, batt_w, batt_soc, grid_volt_v, grid_volt_l2_v, grid_volt_l3_v, device_time, carried) values ${rows.join(',')}`), 'readings');
// the holds as the hourly job (private.holds_refresh) would have stored them by the end of what is built
const holds = (plant, to) => `select private.holds_refresh(${plant}, least((${to} + 1800) - (${to} + 1800) % 300 + 300, extract(epoch from now())::bigint));`;
// the fixtures go in with the triggers off: the plant's inverter spans as the triggers would have written them (SOLAR-790)
const spans = (plant) => `select count(plants.spans_seen(e.plant_id, e.sn, e.from_ts, e.last_ts)) from (select * from plants.spans_evidence(${plant}) order by sn, from_ts) e;`;
const build = (plant, from, to) => must(sql(`${holds(plant, to)} ${spans(plant)} select plants.blocks_build(${plant}, ${from}, ${to})`), 'build').split('\n').at(-1);
const blocks = (plant, sn) => JSON.parse(must(sql(`select coalesce(json_agg(b order by ts), '[]') from plants.inverter_5m b where plant_id = ${plant} and sn = '${sn}'`), 'blocks'));
const pblocks = (plant) => JSON.parse(must(sql(`select coalesce(json_agg(b order by ts), '[]') from plants.plant_5m b where plant_id = ${plant}`), 'plant blocks'));
const sum = (xs, k) => xs.reduce((s, x) => s + (x[k] ?? 0), 0);

clean();
made.push(...must(sql(`select t || '_d' || to_char(d, 'YYYYMMDD') from (select '${DAY}'::date + g as d from generate_series(-1, 1) g) x,
  unnest(array['strings', 'readings']) t where private.ensure_day_partition(t, d)`), 'day tables').split('\n').filter(Boolean));

const H = T0 + 10 * 3600; // 10:00 UTC, a whole hour from here
// 1. every 1, 2 and 5 minutes, 1,200 W for an hour (and one reading at the hour's end to close it)
for (const [i, gap] of [[0, 60], [1, 120], [2, 300]]) {
  const rows = [];
  for (let t = H; t <= H + 3600; t += gap) rows.push(rd(P, SNS[i], t, { pv_w: 1200 }));
  putReadings(rows);
}
build(P, H, H + 3601);
for (const [i, gap] of [[0, 60], [1, 120], [2, 300]]) {
  const b = blocks(P, SNS[i]).filter((x) => x.ts >= H && x.ts < H + 3600);
  check(b.length === 12 && b.every((x) => near(x.pv_wh, 100) && x.covered_s === 300),
    `1. a reading every ${gap / 60} min at 1,200 W: 12 blocks of 100 Wh`, b.map((x) => [x.pv_wh, x.covered_s]));
}

// 2. every 10 minutes: 360 s of each 600 s with under 50 gaps seen (upload_hold); with the day before's 50 uploads too, the whole hour
{
  const rows = [];
  for (let t = H; t <= H + 3600; t += 600) rows.push(rd(P + 1, SNS[3], t, { pv_w: 1200, device_time: `x${t}` }));
  putReadings(rows);
  build(P + 1, H, H + 3601);
  let b = blocks(P + 1, SNS[3]).filter((x) => x.ts >= H && x.ts < H + 3600);
  check(near(sum(b, 'covered_s'), 6 * 360, 1) && near(sum(b, 'pv_wh'), 6 * 120, 1),
    '2. a 10-minute uploader, gap not known: 360 s of each 600 s', [sum(b, 'covered_s'), sum(b, 'pv_wh')]);
  must(sql(`set session_replication_role = replica; delete from public.readings where plant_id = ${P + 1}`), 'clear');
  // the 50 uploads before the hour give upload_hold its 50 gaps (they hold only up to the hour)
  putReadings([...Array.from({ length: 50 }, (_, i) => rd(P + 1, SNS[3], H - (50 - i) * 600, { pv_w: 0 })),
    ...rows.map((r, i) => rd(P + 1, SNS[3], H + i * 600, { pv_w: 1200 }))]);
  build(P + 1, H, H + 3601);
  b = blocks(P + 1, SNS[3]).filter((x) => x.ts >= H && x.ts < H + 3600);
  check(sum(b, 'covered_s') === 3600 && near(sum(b, 'pv_wh'), 1200, 1),
    '2. its gap known (50 uploads 10 min apart before): the whole hour, 1.2 kWh', [sum(b, 'covered_s'), sum(b, 'pv_wh')]);
}

// 3. jitter: gaps of 50-70 s
{
  const rows = []; let t = H, wsec = 0; let k = 0;
  while (t < H + 3600) { const g = 50 + ((k * 37) % 21); rows.push(rd(P + 2, SNS[4], t, { pv_w: 1000 + k })); wsec += (1000 + k) * Math.min(g, H + 3600 - t); t += g; k++; }
  rows.push(rd(P + 2, SNS[4], H + 3600, { pv_w: 0 }));
  putReadings(rows);
  build(P + 2, H, H + 3601);
  const b = blocks(P + 2, SNS[4]).filter((x) => x.ts >= H && x.ts < H + 3600);
  check(sum(b, 'covered_s') === 3600 && near(sum(b, 'pv_wh'), wsec / 3600, 0.5), '3. jitter: watts times seconds', [sum(b, 'covered_s'), sum(b, 'pv_wh'), wsec / 3600]);
}

// 4. a block edge and midnight
{
  const e = H + 240; // 10:04, holds 120 s into 10:05
  putReadings([rd(P + 3, SNS[5], e, { pv_w: 600 }), rd(P + 3, SNS[5], e + 120, { pv_w: 0 })]);
  const m = T0 + 86400 - 120; // 23:58, holds into 00:00-00:02 of the next day
  putReadings([rd(P + 3, SNS[5], m, { load_w: 600 }), rd(P + 3, SNS[5], m + 240, { load_w: 0 })]);
  build(P + 3, e, e + 121); build(P + 3, m, m + 241);
  const b = blocks(P + 3, SNS[5]);
  const at = (ts) => b.find((x) => x.ts === ts) || {};
  check(near(at(H).pv_wh, 10) && near(at(H + 300).pv_wh, 10), '4. split at a block edge: 60 s each side', [at(H).pv_wh, at(H + 300).pv_wh]);
  check(near(at(T0 + 86400 - 300).load_wh, 20) && near(at(T0 + 86400).load_wh, 20), '4. split at midnight: 120 s each side', [at(T0 + 86400 - 300).load_wh, at(T0 + 86400).load_wh]);
}

// 5. carried rows: a fresh upload at 10:00, then the same upload repeated each minute for 10 min
{
  const rows = [rd(P + 4, SNS[6], H, { pv_w: 1200, device_time: dt(H) })];
  for (let i = 1; i <= 10; i++) rows.push(rd(P + 4, SNS[6], H + i * 60, { pv_w: 1200, device_time: dt(H), carried: true }));
  rows.push(rd(P + 4, SNS[6], H + 660, { pv_w: 1200, device_time: dt(H + 660) }));
  putReadings(rows);
  build(P + 4, H, H + 661);
  const b = blocks(P + 4, SNS[6]).filter((x) => x.ts < H + 600);
  check(sum(b, 'covered_s') === 360, '5. repeats of one upload count to 360 s after it, no further', sum(b, 'covered_s'));
}

// 6. live and history overlap, built twice
{
  const live = [], hist = [];
  for (let t = H; t <= H + 1800; t += 60) live.push(rd(P + 5, SNS[7], t, { pv_w: 1000 }));
  putReadings(live);
  for (let t = H + 30; t <= H + 3600; t += 300) hist.push(`(${P + 5}, '${SNS[7]}', ${t}, 500)`);
  must(sql(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, pv_w) values ${hist.join(',')}`), 'history');
  build(P + 5, H, H + 3601);
  const once = blocks(P + 5, SNS[7]);
  build(P + 5, H, H + 3601); build(P + 5, H + 600, H + 700);
  const twice = blocks(P + 5, SNS[7]);
  const firstHalf = once.filter((x) => x.ts >= H && x.ts < H + 1800);
  check(near(sum(firstHalf, 'pv_wh'), 500, 1) && firstHalf.every((x) => x.live_s === 300), '6. history under live readings not used', sum(firstHalf, 'pv_wh'));
  const all = once.filter((x) => x.ts >= H && x.ts < H + 3600);
  const late = once.filter((x) => x.ts >= H + 2400 && x.ts < H + 3600);
  check(all.every((x) => x.covered_s === 300) && late.every((x) => x.live_s === 0 && near(x.pv_wh, 500 * 300 / 3600, 0.5)),
    '6. history takes over where the live readings stop', all.map((x) => [x.pv_wh, x.covered_s]));
  const strip = (xs) => JSON.stringify(xs.map(({ built_at, ...x }) => x));
  check(strip(once) === strip(twice), '6. built twice: the same blocks');
}

// 7. a rebuild with the raw readings gone never cuts a block down
{
  const before = blocks(P, SNS[0]).filter((x) => x.ts >= H && x.ts < H + 3600);
  must(sql(`delete from public.readings where plant_id = ${P} and sn = '${SNS[0]}' and ts > ${H + 600}`), 'drop raw');
  build(P, H, H + 3601);
  const after = blocks(P, SNS[0]).filter((x) => x.ts >= H && x.ts < H + 3600);
  check(JSON.stringify(before.map((x) => [x.ts, x.pv_wh, x.covered_s])) === JSON.stringify(after.map((x) => [x.ts, x.pv_wh, x.covered_s])),
    '7. raw readings gone: blocks stay as they were');
}

// 8. three inverters: A imports 1,000 W, B exports 400 W, C 0 W; C misses 10:20-10:30
{
  const rows = [];
  for (let t = H; t <= H + 3600; t += 60) {
    rows.push(rd(P + 6, 'b790k', t, { grid_w: 1000 }), rd(P + 6, 'b790l', t, { grid_w: -400 }));
    if (t < H + 1200 || t >= H + 1800) rows.push(rd(P + 6, 'b790m', t, { grid_w: 0 }));
  }
  putReadings(rows);
  build(P + 6, H, H + 3601);
  const a = blocks(P + 6, 'b790k').filter((x) => x.ts >= H && x.ts < H + 3600);
  const bb = blocks(P + 6, 'b790l').filter((x) => x.ts >= H && x.ts < H + 3600);
  check(near(sum(a, 'grid_pos_wh'), 1000, 1) && sum(a, 'grid_neg_wh') === 0 && near(sum(bb, 'grid_neg_wh'), 400, 1),
    '8. each inverter keeps its own in and out', [sum(a, 'grid_pos_wh'), sum(bb, 'grid_neg_wh')]);
  const p = pblocks(P + 6).filter((x) => x.ts >= H && x.ts < H + 3600);
  // C uploads every minute, so its 10:19 reading holds 120 s (its usual gap x 1.25, at least 120 s), to 10:21
  check(near(sum(p, 'bought_wh'), 600 * (3600 - 540) / 3600, 1) && sum(p, 'sold_wh') === 0 && sum(p, 'covered_s') === 3060,
    '8. the plant buys the net; a moment one inverter is unknown does not count', [sum(p, 'bought_wh'), sum(p, 'sold_wh'), sum(p, 'covered_s')]);
  check(p.every((x) => x.covered_s === 0 || (x.grid_max_w === 600 && x.grid_max_s === 0)), '8. the plant\'s grid peak is the net at one moment, not each inverter\'s',
    p.map((x) => [x.grid_max_w, x.grid_max_s]));
}

// 9. grid off: A 0 V (dated) 10:10-10:20, B 230 V throughout vs B 0 V too
{
  const rows = [];
  for (let t = H; t <= H + 1800; t += 60) {
    const off = t >= H + 600 && t < H + 1200;
    rows.push(rd(P + 7, 'b790n', t, { grid_volt_v: off ? 0 : 230 }));
    rows.push(rd(P + 8, 'b790o', t, { grid_volt_v: off ? 0 : 230 }), rd(P + 8, 'b790p', t, { grid_volt_v: 230 }));
  }
  putReadings(rows);
  build(P + 7, H, H + 1801); build(P + 8, H, H + 1801);
  const b = blocks(P + 7, 'b790n');
  const p7 = pblocks(P + 7), p8 = pblocks(P + 8);
  // outage start and end are seconds into their blocks
  const offs = b.filter((x) => x.off_from != null);
  check(sum(b, 'grid_off_s') === 600 && offs[0].ts + offs[0].off_from === H + 600
    && offs.at(-1).ts + offs.at(-1).off_to === H + 1200, '9. Off for the 600 s a dated 0 V holds, with start and end', sum(b, 'grid_off_s'));
  check(sum(p7, 'grid_off_s') === 600 && sum(p8, 'grid_off_s') === 0, '9. plant Off only when no inverter is On', [sum(p7, 'grid_off_s'), sum(p8, 'grid_off_s')]);
}

// 10. strings every 5 minutes at 1,200 W
{
  const rows = [];
  for (let t = H; t <= H + 3600; t += 300) rows.push(`(${t}, 'b790q', 1, ${P + 9}, 300, 4, 1200, null)`);
  must(sql(`set session_replication_role = replica; insert into public.strings (ts, sn, no, plant_id, volt_v, current_a, power_w, today_kwh) values ${rows.join(',')}`), 'strings');
  build(P + 9, H, H + 3601);
  const s = JSON.parse(must(sql(`select json_agg(s order by ts) from plants.string_5m s where plant_id = ${P + 9} and ts >= ${H} and ts < ${H + 3600}`), 'strings'));
  check(s.length === 12 && s.every((x) => near(x.wh, 100) && x.covered_s === 300), '10. a string row every 5 minutes: 100 Wh a block', s.map((x) => x.wh));
}

// 11. battery: the brand's sign kept; 12. three-phase legs
{
  const rows = [];
  for (let t = H; t <= H + 600; t += 60) rows.push(rd(P + 10, 'b790r', t, { batt_power_w: t < H + 300 ? 500 : -500, batt_w: t < H + 300 ? -500 : 500,
    grid_volt_v: 231, grid_volt_l2_v: 228 + (t % 7), grid_volt_l3_v: 240 }));
  putReadings(rows);
  build(P + 10, H, H + 601);
  const b = blocks(P + 10, 'b790r');
  const at = (ts) => b.find((x) => x.ts === ts) || {};
  check(near(at(H).batt_pos_wh, 500 * 300 / 3600) && at(H).batt_neg_wh === 0 && near(at(H + 300).batt_neg_wh, 500 * 300 / 3600),
    '11. battery kept in the brand\'s sign', [at(H).batt_pos_wh, at(H + 300).batt_neg_wh]);
  // only L1 is kept in history (the grid screen's line); the legs are shown live
  check(at(H).grid_v_avg === 231 && !('grid_v2_min' in at(H)), '12. three-phase: L1 kept, the other legs not stored', at(H));
}

// 13. poll_commit builds the blocks of what it saves (rolled back: the day's tables stay as they were)
{
  const t = Math.floor(Date.now() / 60000) * 60 - 120;
  made.push(...must(sql(`select t || '_d' || to_char(d, 'YYYYMMDD') from (select (now() at time zone 'UTC')::date + g as d from generate_series(-1, 1) g) x,
    unnest(array['strings', 'readings']) t where private.ensure_day_partition(t, d)`), 'today tables').split('\n').filter(Boolean));
  const r = must(sql(`begin; set local billing.guarded = 'on';
    select public.poll_commit(gen_random_uuid(), ${t}, '[{"ts":${t},"sn":"b790s","plant_id":${P + 11},"pv_w":1200,"device_time":"x","carried":false}]'::jsonb, '[]', '[]', '[]', '[]', null, null) is not null;
    select count(*) || ' ' || max(covered_s) from plants.inverter_5m where plant_id = ${P + 11};
    rollback;`), 'poll_commit');
  const [n, cov] = r.split('\n').at(-1).split(' ').map(Number);
  check(n >= 1 && cov > 0, '13. poll_commit builds the blocks of what it saved', r);
}

// 14. the day check, on 2026-11-20 local (Johannesburg, UTC+2): 1,000 W of solar all day, counters
// rising 1 kWh an hour; the second plant's counter rises twice that
{
  const d0 = T0 - 7200, rows = { [P + 12]: [], [P + 13]: [] };
  for (let t = d0 - 600; t <= d0 + 86400; t += 60) for (const [pl, k] of [[P + 12, 1], [P + 13, 2]]) {
    const kwh = Math.max(0, t - d0) / 3600 * k;
    rows[pl].push(`(${t}, 'b790${pl === P + 12 ? 't' : 'u'}', ${pl}, 1000, ${100 + kwh}, ${kwh}, 't${t}', false)`);
  }
  for (const pl of [P + 12, P + 13]) {
    must(sql(`set session_replication_role = replica; insert into public.readings (ts, sn, plant_id, pv_w, pv_total_kwh, pv_today_kwh, device_time, carried) values ${rows[pl].join(',')}`), 'readings');
    build(pl, d0 - 600, d0 + 86401);
    must(sql(`select plants.day_check(${pl}, '2026-11-20')`), 'check');
  }
  const got = (pl) => must(sql(`select string_agg(figure || '=' || ours || '/' || theirs || '/' || flagged, ' ') from plants.day_checks where plant_id = ${pl}`), 'checks');
  const alarm = (pl) => must(sql(`select failing || ' ' || coalesce(detail->>'b790u pv', '') from private.job_checks where name = 'reading:${pl}'`), 'alarm');
  check(/pv=24\/23\.9\d\/false/.test(got(P + 12)) && alarm(P + 12) === '', '14. blocks that match the counters pass, and get no alarm row', [got(P + 12), alarm(P + 12)]);
  check(/pv=24\/47\.9\d\/true/.test(got(P + 13)) && /^true 24 vs 47\.9\d$/.test(alarm(P + 13)), '14. a counter twice the blocks fails the alarm, figure named', [got(P + 13), alarm(P + 13)]);
}

// 15. a fresh upload at 10:00, its repeats to 10:15, history samples at 10:05 and 10:10
{
  const rows = [rd(P + 14, 'b790v', H, { pv_w: 1000, device_time: dt(H) })];
  for (let i = 1; i <= 15; i++) rows.push(rd(P + 14, 'b790v', H + i * 60, { pv_w: 1000, device_time: dt(H), carried: true }));
  putReadings(rows);
  must(sql(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, pv_w) values (${P + 14}, 'b790v', ${H + 300}, 1000), (${P + 14}, 'b790v', ${H + 600}, 1000)`), 'history');
  build(P + 14, H, H + 961);
  const b = blocks(P + 14, 'b790v').filter((x) => x.ts >= H && x.ts < H + 900);
  check(sum(b, 'covered_s') === 900, '15. past a dead logger\'s cap, history takes over', b.map((x) => x.covered_s));
}

// 16. temperature-only history rows at 11:00 and 11:05
{
  must(sql(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, ac_c) values (${P + 15}, 'b790w', ${H + 3600}, 40), (${P + 15}, 'b790w', ${H + 3900}, 42)`), 'history');
  build(P + 15, H + 3600, H + 3901);
  const b = blocks(P + 15, 'b790w');
  check(b.length >= 1 && b.every((x) => x.covered_s === 0 && x.pv_wh === null) && b[0].ac_c_max === 40,
    '16. temperature-only rows: no time covered, no kWh, temperature kept', b.map((x) => [x.covered_s, x.pv_wh, x.ac_c_max]));
}

// 17-18. the last hours (inside the raw readings' days)
{
  const now = Math.floor(Date.now() / 1000), t = now - (now % 300) - 7200;
  const rows = [];
  for (let x = t; x <= now - 60; x += 60) rows.push(rd(P + 16, 'b790x', x, { pv_w: 600 }));
  // an hour before, so upload_hold has its 50 gaps when the first block is built again below
  for (let x = t - 3600; x < t; x += 60) rows.push(rd(P + 16, 'b790x', x, { pv_w: 600 }));
  putReadings(rows);
  build(P + 16, t, now);
  const b = blocks(P + 16, 'b790x'), after = Math.ceil(Date.now() / 1000);
  check(b.length > 0 && b.every((x) => x.ts + x.covered_s <= after), '17. no block covers time not yet come', b.slice(-2).map((x) => [x.ts, x.covered_s, now]));
  must(sql(`set session_replication_role = replica; delete from public.readings where plant_id = ${P + 16} and ts > ${t} and ts < ${t + 600}`), 'thin');
  build(P + 16, t, t + 601);
  const c = blocks(P + 16, 'b790x').find((x) => x.ts === t);
  // a 1-minute uploader holds 120 s: the readings left in the first block are its first minute's
  check(c && c.covered_s === 120, '18. raw readings kept: a rebuild with fewer readings stands', c);
  const gone = must(sql(`select (select count(*) from plants.inverter_5m where plant_id = ${P + 16} and ts = ${t + 300})
                        || ' ' || (select count(*) from plants.plant_5m where plant_id = ${P + 16} and ts = ${t + 300})`), 'gone');
  check(gone === '0 0', '32. raw readings kept: a block the rebuild leaves empty goes', gone);
}

// 19. two inverters: A's reading at 10:02 says On (230 V), B's newer reading at 10:04 says Off (dated 0 V)
{
  putReadings([rd(P + 17, 'b790y', H + 120, { grid_volt_v: 230 }), rd(P + 17, 'b790z', H + 240, { grid_volt_v: 0 }),
    rd(P + 17, 'b790y', H + 300, { grid_volt_v: 230 }), rd(P + 17, 'b790z', H + 300, { grid_volt_v: 230 })]);
  build(P + 17, H, H + 301);
  const p = pblocks(P + 17).find((x) => x.ts === H) || {};
  check(p.grid_off_s === 60, '19. a newer Off is not outvoted by an older On', p);
}

// 20. strings: an upload at 10:00 repeated each minute to 10:15; a row at 23:59 with yesterday's counter
{
  const rows = [], rr = [rd(P + 18, 'b790q2', H, { device_time: dt(H) })];
  rows.push(`(${H}, 'b790q2', 1, ${P + 18}, 300, 4, 1200, 5)`);
  for (let i = 1; i <= 15; i++) { rows.push(`(${H + i * 60}, 'b790q2', 1, ${P + 18}, 300, 4, 1200, 5)`); rr.push(rd(P + 18, 'b790q2', H + i * 60, { device_time: dt(H), carried: true })); }
  const m = T0 + 86400 - 60;
  rows.push(`(${m}, 'b790q2', 1, ${P + 18}, 300, 4, 1200, 9.5)`);
  rr.push(rd(P + 18, 'b790q2', m, {}));
  putReadings(rr);
  must(sql(`set session_replication_role = replica; insert into public.strings (ts, sn, no, plant_id, volt_v, current_a, power_w, today_kwh) values ${rows.join(',')}`), 'strings');
  build(P + 18, H, H + 961); build(P + 18, m, m + 1);
  const st = JSON.parse(must(sql(`select json_agg(s order by ts) from plants.string_5m s where plant_id = ${P + 18}`), 'strings'));
  const day = st.filter((x) => x.ts < H + 900), mid = st.find((x) => x.ts === T0 + 86400);
  check(sum(day, 'covered_s') === 360, '20. string repeats past the cap stop counting', day.map((x) => x.covered_s));
  check(mid && mid.covered_s === 300 && mid.today_kwh === null, '20. a counter held over midnight is not today\'s', mid);
}

// 21. 600 W out of the battery every 5 minutes for 8 days to 2026-11-20 (local); the discharge counter
// rises 1.06x on the 20th and 0.99x on the other days, so the day is 6% off and the week even
{
  made.push(...must(sql(`select t || '_d' || to_char(d, 'YYYYMMDD') from (select '${DAY}'::date - g as d from generate_series(2, 8) g) x,
    unnest(array['strings', 'readings']) t where private.ensure_day_partition(t, d)`), 'week tables').split('\n').filter(Boolean));
  const d1 = T0 + 86400 - 7200, start = d1 - 8 * 86400;
  must(sql(`set session_replication_role = replica;
    insert into public.readings (ts, sn, plant_id, batt_power_w, batt_dischg_total_kwh, device_time, carried)
    select t, 'b790w7', ${P + 20}, 600,
           sum(case when t > ${d1 - 86400} then 0.05 * 1.06 else 0.05 * 0.99 end) over (order by t),
           to_char(to_timestamp(t) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'), false
      from generate_series(${start}, ${d1}, 300) t`), 'week');
  build(P + 20, start, d1 + 1);
  must(sql(`select plants.day_check(${P + 20}, '2026-11-20')`), 'check');
  const row = must(sql(`select days || ' ' || flagged || ' ' || ours || ' ' || theirs from plants.day_checks where plant_id = ${P + 20} and figure = 'batt_out'`), 'row');
  check(/^7 false /.test(row), '21. a 5-minute logger\'s battery: judged over 7 days, passes', row);
}

// 22. upload at 10:00, then the same upload read each minute to 11:00
{
  const rows = [];
  for (let i = 0; i <= 60; i++) rows.push(rd(P + 21, 'b790d1', H + i * 60, { pv_w: 3000, device_time: dt(H) }));
  putReadings(rows);
  build(P + 21, H, H + 3601);
  const b = blocks(P + 21, 'b790d1');
  check(sum(b, 'covered_s') === 360, '22. a dead logger\'s repeats count its hold only', sum(b, 'covered_s'));
}

// 23. a read whose upload time is no date (private.device_ts, in upload_hold and the build)
if (must(sql(`select prosrc ~ 'pg_input_is_valid|device_ts' from pg_proc where proname = 'upload_hold'`), 'upload_hold') !== 't') {
  console.log('skip  23. upload_hold does not check its upload times yet');
} else {
  putReadings([rd(P + 22, 'b790d2', H, { pv_w: 600, device_time: '0000-00-00 00:00:00' }), rd(P + 22, 'b790d2', H + 60, { pv_w: 600 })]);
  const r = sql(`${holds(P + 22, H + 61)} ${spans(P + 22)} select plants.blocks_build(${P + 22}, ${H}, ${H + 61})`);
  check(r.status === 0 && blocks(P + 22, 'b790d2').length > 0, '23. an upload time that is no date: built, read by its read time', r.stderr);
}

// 24. one upload read twice: first held (the last balanced 100 W), then settled (900 W)
{
  must(sql(`set session_replication_role = replica;
    insert into public.readings (ts, sn, plant_id, pv_w, device_time, carried, held) values
      (${H}, 'b790d3', ${P + 23}, 100, '${dt(H)}', false, 1), (${H + 60}, 'b790d3', ${P + 23}, 900, '${dt(H)}', false, null),
      (${H + 120}, 'b790d3', ${P + 23}, 0, '${dt(H + 120)}', false, null)`), 'held');
  build(P + 23, H, H + 121);
  const b = blocks(P + 23, 'b790d3').find((x) => x.ts === H) || {};
  check(near(b.pv_wh, 900 * 120 / 3600), '24. the settled read of an upload counts, not the held one', b.pv_wh);
}

// 25. the solar counter goes back over midnight (a reset): not judged
{
  const d0 = T0 - 7200, rows = [];
  for (let t = d0 - 1800; t <= d0 + 86400; t += 60) rows.push(`(${t}, 'b790d4', ${P + 24}, 1000, ${t < d0 ? 5000 : (t - d0) / 3600}, '${dt(t)}', false)`);
  must(sql(`set session_replication_role = replica; insert into public.readings (ts, sn, plant_id, pv_w, pv_total_kwh, device_time, carried) values ${rows.join(',')}`), 'reset');
  build(P + 24, d0 - 1800, d0 + 86401);
  must(sql(`select plants.day_check(${P + 24}, '2026-11-20')`), 'check');
  const n = must(sql(`select count(*) from plants.day_checks where plant_id = ${P + 24} and figure = 'pv'`), 'rows');
  check(n === '0', '25. a counter reset: no solar figure judged', n);
}


// 26. 5-minute uploads on the past day, with the 50 before them; today's stored hold says 120 s
{
  putReadings([...Array.from({ length: 50 }, (_, i) => rd(P + 25, 'b790s26', H - (50 - i) * 300, { pv_w: 0 })),
    ...Array.from({ length: 13 }, (_, i) => rd(P + 25, 'b790s26', H + i * 300, { pv_w: 1200 }))]);
  must(sql(`insert into plants.inverter_holds (plant_id, sn, live_s, history_s, live_n) values (${P + 25}, 'b790s26', 120, 360, 900)`), 'stored hold');
  must(sql(`${spans(P + 25)} select plants.blocks_build(${P + 25}, ${H}, ${H + 3601})`), 'build');
  const b = blocks(P + 25, 'b790s26').filter((x) => x.ts >= H && x.ts < H + 3600);
  check(sum(b, 'covered_s') === 3600 && near(sum(b, 'pv_wh'), 1200, 1),
    '26. a past hour of 5-minute uploads: the hold as of then (whole hour), not today\'s 120 s', [sum(b, 'covered_s'), sum(b, 'pv_wh')]);
}

// 27. three uploads 10 minutes apart: 2 gaps, held 1.25 x 600 = 750 s
{
  putReadings([0, 600, 1200].map((d) => rd(P + 26, 'b790s27', H + d, { pv_w: 1200 })));
  const h = must(sql(`select hold_s || ' ' || gaps from private.upload_hold(${P + 26}, ${H + 1201}, 'live') where sn = 'b790s27'`), 'hold');
  check(h === '750 2', '27. a new 10-minute logger: held 750 s on its 2 gaps, not 360', h);
}


// 28. solar all day with counters, battery counters rising but no battery watts
{
  const d0 = T0 - 7200, rows = [];
  for (let t = d0 - 600; t <= d0 + 86400; t += 60) {
    const kwh = Math.max(0, t - d0) / 3600;
    rows.push(`(${t}, 'b790s28', ${P + 27}, 1000, ${100 + kwh}, ${10 + kwh / 2}, ${20 + kwh / 2}, 't${t}', false)`);
  }
  must(sql(`set session_replication_role = replica; insert into public.readings (ts, sn, plant_id, pv_w, pv_total_kwh, batt_chg_total_kwh, batt_dischg_total_kwh, device_time, carried) values ${rows.join(',')}`), 'readings');
  build(P + 27, d0 - 600, d0 + 86401);
  const r = sql(`select plants.day_check(${P + 27}, '2026-11-20')`);
  const got = must(sql(`select string_agg(figure || '=' || coalesce(ours::text, '-') || '/' || flagged, ' ' order by figure) from plants.day_checks where plant_id = ${P + 27}`), 'checks');
  check(r.status === 0 && /batt_in=-\/false/.test(got) && /pv=24\/false/.test(got), '28. no battery watts: the check runs, battery kept unflagged', [r.stderr.trim(), got]);
}

// 29. a read now whose upload is 25 minutes old (allowed up to 30): its block is built
{
  const t = Math.floor(Date.now() / 60000) * 60 - 60, up = t - 1500;
  const r = must(sql(`begin; set local billing.guarded = 'on';
    select public.poll_commit(gen_random_uuid(), ${t}, '[{"ts":${t},"sn":"b790s29","plant_id":${P + 28},"pv_w":1200,"device_time":"${dt(up)}","carried":false}]'::jsonb, '[]', '[]', '[]', '[]', null, null) is not null;
    select coalesce(max(covered_s), 0) from plants.inverter_5m where plant_id = ${P + 28} and ts = ${up - (up % 300)};
    rollback;`), 'poll_commit');
  check(Number(r.split('\n').at(-1)) > 0, '29. an upload 25 min late lands in its own block', r);
}

// 30. another build holds the block row: poll_commit keeps its minute, the build waits 2 s at most
{
  const t = Math.floor(Date.now() / 60000) * 60 - 60, blk = t - (t % 300);
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) values (${P + 29}, ${blk}, 'b790s30', 1, 0)`), 'block');
  const a = session();
  a.send(`begin; select 1 from plants.inverter_5m where plant_id = ${P + 29} and ts = ${blk} for update; select 'locked=1'; select pg_sleep(6); rollback;`);
  await said(a, 'locked');
  const t0 = Date.now();
  const r = sql(`begin; set local billing.guarded = 'on';
    select public.poll_commit(gen_random_uuid(), ${t}, '[{"ts":${t},"sn":"b790s30","plant_id":${P + 29},"pv_w":1200,"device_time":"${dt(t)}","carried":false}]'::jsonb, '[]', '[]', '[]', '[]', null, null) is not null;
    select count(*) from public.readings where plant_id = ${P + 29} and ts = ${t};
    rollback;`);
  const ms = Date.now() - t0;
  a.end(''); await a.stop();
  check(r.status === 0 && r.stdout.trim().split('\n').at(-1) === '1' && ms < 5000, `30. a held block: the minute is kept, back in ${ms} ms`, [r.status, r.stderr.trim().split('\n')[0]]);
}


// 31. a 10-minute logger learned at 750 s, silent for the last day: a refresh keeps 750
{
  must(sql(`insert into private.inverters (sn, plant_id) values ('b790s31', ${P + 30}) on conflict do nothing;
    insert into plants.inverter_holds (plant_id, sn, live_s, history_s, live_n, at) values (${P + 30}, 'b790s31', 750, 375, 140, now() - interval '25 hours');
    select private.holds_refresh(${P + 30});`), 'refresh');
  const h = must(sql(`select live_s || ' ' || history_s || ' ' || live_n from plants.inverter_holds where plant_id = ${P + 30} and sn = 'b790s31'`), 'hold');
  must(sql(`set session_replication_role = replica; delete from private.inverters where sn = 'b790s31'`), 'tidy');
  check(h === '750 375 140', '31. silent a day: the learned hold is kept', h);
}

// 33. live every minute from 09:00 to 09:59 (held 120 s), history at 10:00 (held 360 s), one live read at 10:02
{
  putReadings([...Array.from({ length: 60 }, (_, i) => rd(P + 31, 'b790s33', H - 3600 + i * 60, { pv_w: 1000 })),
    rd(P + 31, 'b790s33', H + 120, { pv_w: 1000 })]);
  must(sql(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, pv_w) values (${P + 31}, 'b790s33', ${H}, 500)`), 'history');
  build(P + 31, H - 3600, H + 121);
  const b = blocks(P + 31, 'b790s33'), at = (ts) => b.find((x) => x.ts === ts) || {};
  check(at(H).covered_s === 300 && near(at(H).pv_wh, (1000 * 180 + 500 * 120) / 3600) && at(H + 300).covered_s === 60 && at(H + 300).live_s === 0,
    '33. history goes on after a short live hold, to its own', [at(H), at(H + 300)].map((x) => [x.covered_s, x.live_s, x.pv_wh]));
}

// 34. 10:00:00 dated 10:00 (1,000 W), 10:00:20 undated (0 W), 10:00:40 dated 10:00 again (2,000 W), 10:01 0 W
{
  putReadings([rd(P + 32, 'b790s34', H, { pv_w: 1000 }), rd(P + 32, 'b790s34', H + 20, { pv_w: 0, device_time: null }),
    rd(P + 32, 'b790s34', H + 40, { pv_w: 2000, device_time: dt(H) }), rd(P + 32, 'b790s34', H + 60, { pv_w: 0 })]);
  build(P + 32, H, H + 61);
  const b = blocks(P + 32, 'b790s34').find((x) => x.ts === H) || {};
  check(near(b.pv_wh, 2000 * 20 / 3600, 0.05), '34. two uploads dated the same second: the later read counts', b.pv_wh);
}

// day check helpers: a day of 1-minute readings, 2026-11-20 local
const dayRows = (plant, sn, f) => {
  const d0 = T0 - 7200, rows = [];
  for (let t = d0 - 1800; t <= d0 + 86400; t += 60) rows.push(f(t, t - d0));
  must(sql(`set session_replication_role = replica; insert into public.readings (ts, sn, plant_id, pv_w, pv_total_kwh, batt_power_w, batt_dischg_total_kwh, device_time, carried) values ${rows.map((r) => `(${r.t}, '${sn}', ${plant}, ${r.pv ?? 'null'}, ${r.pvt ?? 'null'}, ${r.batt ?? 'null'}, ${r.bt ?? 'null'}, '${dt(r.t)}', false)`).join(',')}`), 'day');
  build(plant, d0 - 1800, d0 + 86401);
  must(sql(`select plants.day_check(${plant}, '2026-11-20')`), 'check');
  return must(sql(`select string_agg(figure || '=' || coalesce(ours::text, '-') || '/' || coalesce(theirs::text, '-') || '/' || covered || '/' || flagged, ' ' order by figure) from plants.day_checks where plant_id = ${plant}`), 'checks');
};

// 35. solar all day matching its counter; 600 W out of the battery only the first 12 hours, its counter rising 0.6 kWh an hour all day
{
  const got = dayRows(P + 33, 'b790s35', (t, x) => ({ t, pv: 1000, pvt: 100 + x / 3600, batt: x < 43200 ? 600 : null, bt: 10 + Math.max(0, x) / 3600 * 0.6 }));
  check(/batt_out=7\.2\/14\.\d+\/0\.5\d*\/false/.test(got) && /pv=24\/24\/1\/false/.test(got), '35. battery watts half the day: kept unflagged; solar judged', got);
}

// 36. 1,000 W all day; the counter's last read before midnight is 25 min before it (none after)
{
  const got = dayRows(P + 34, 'b790s36', (t, x) => ({ t, pv: 1000, pvt: x < -1500 + 300 || x >= 0 ? 100 + x / 3600 : null }));
  const [ours, theirs] = (got.match(/pv=([\d.]+)\/([\d.]+)/) || []).slice(1).map(Number);
  check(ours > 24 && Math.abs(ours - theirs) < 0.1, '36. counters and blocks from the same moment', got);
}

// 37. 600 W out every 5 minutes for 8 days to 2026-11-20; the discharge counter goes back to 0 four days in, then rises
{
  const d1 = T0 + 86400 - 7200, start = d1 - 8 * 86400, mid = d1 - 4 * 86400;
  must(sql(`set session_replication_role = replica;
    insert into public.readings (ts, sn, plant_id, batt_power_w, batt_dischg_total_kwh, device_time, carried)
    select t, 'b790s37', ${P + 35}, 600, case when t < ${mid} then 5 + (t - ${start}) / 3600.0 * 0.6 else (t - ${mid}) / 3600.0 * 0.6 end,
           to_char(to_timestamp(t) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'), false
      from generate_series(${start}, ${d1}, 300) t`), 'week');
  build(P + 35, start, d1 + 1);
  must(sql(`select plants.day_check(${P + 35}, '2026-11-20')`), 'check');
  const n = must(sql(`select count(*) from plants.day_checks where plant_id = ${P + 35} and figure = 'batt_out'`), 'rows');
  check(n === '0', '37. a battery counter reset mid-week: the 7 days not judged', n);
}

// 38. A: live every minute 09:00-10:01 (no grid vote), history at 10:00 saying On; B: one read at 10:03:30 saying Off (dated 0 V)
{
  putReadings([...Array.from({ length: 62 }, (_, i) => rd(P + 36, 'b790s38a', H - 3600 + i * 60, { pv_w: 100 })),
    rd(P + 36, 'b790s38b', H + 210, { grid_volt_v: 0 })]);
  must(sql(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, grid_v) values (${P + 36}, 'b790s38a', ${H}, 230)`), 'history');
  build(P + 36, H - 3600, H + 211);
  const p = pblocks(P + 36).find((x) => x.ts === H) || {};
  check(p.grid_off_s === 90, '38. a resumed history On is as old as its sample: a newer Off wins', p.grid_off_s);
}

// a day of 1-minute readings with every counter, 2026-11-20 local; f(t, x) gives the row's fields
const fullDay = (plant, sn, f) => {
  const d0 = T0 - 7200, rows = [];
  for (let t = d0 - 1800; t <= d0 + 86400; t += 60) {
    const r = f(t, t - d0), q = (v) => (v == null ? 'null' : v);
    rows.push(`(${t}, '${sn}', ${plant}, ${q(r.pv)}, ${q(r.load)}, ${q(r.grid)}, ${q(r.batt)}, ${q(r.pvt)}, ${q(r.lt)}, ${q(r.ct)}, ${q(r.dt)}, ${q(r.it)}, ${q(r.ot)}, '${dt(t)}', false)`);
  }
  must(sql(`set session_replication_role = replica; insert into public.readings (ts, sn, plant_id, pv_w, load_w, grid_w, batt_power_w, pv_total_kwh, load_total_kwh, batt_chg_total_kwh, batt_dischg_total_kwh, grid_import_total_kwh, grid_export_total_kwh, device_time, carried) values ${rows.join(',')}`), 'day');
};
const dayCheck = (plant) => {
  const d0 = T0 - 7200;
  build(plant, d0 - 1800, d0 + 86401);
  must(sql(`select plants.day_check(${plant}, '2026-11-20')`), 'check');
  return must(sql(`select string_agg(sn || ':' || figure || '=' || coalesce(ours::text, '-') || '/' || coalesce(theirs::text, '-') || '/' || covered || '/' || flagged, ' ' order by sn, figure) from plants.day_checks where plant_id = ${plant}`), 'checks');
};

// 39. 600 W out of the battery all day; the last 5 minutes' reads lack the battery counter
{
  fullDay(P + 37, 'b790s39', (t, x) => ({ pv: 1000, batt: 600, pvt: 100 + x / 3600, dt: x >= 86100 ? null : 10 + x / 3600 * 0.6 }));
  const got = dayCheck(P + 37);
  const m = got.match(/batt_out=([\d.]+)\/([\d.]+)/);
  check(m && Math.abs(Number(m[1]) - Number(m[2])) < 0.1, '39. a boundary block missing the battery counter: the one before it counts', got);
}

// 40. one inverter importing 1,000 W all day; no counter read in the 20 minutes before the opening midnight
{
  fullDay(P + 38, 'b790s40', (t, x) => {
    const on = x < -1200 || x >= 0;
    return { pv: 0, load: 1000, grid: 1000, batt: 0, pvt: on ? 50 : null, lt: on ? 200 + x / 3600 : null, ct: on ? 5 : null,
      dt: on ? 6 : null, it: on ? 300 + x / 3600 : null, ot: on ? 7 : null };
  });
  const got = dayCheck(P + 38);
  const m = got.match(/:bought=([\d.]+)\/([\d.]+)/);
  check(m && Number(m[1]) > 24 && Math.abs(Number(m[1]) - Number(m[2])) < 0.1, '40. the plant\'s grid counts between the meter inverter\'s boundaries', got);
}

// 41. two inverters: X's battery counters rise 0.5 kWh an hour with no battery watts read; Y reads 500 W out
{
  fullDay(P + 39, 'b790s41x', (t, x) => ({ pv: 1000, load: 1000, grid: 0, pvt: 100 + x / 3600, lt: 200 + x / 3600, ct: 5,
    dt: 6 + Math.max(0, x) / 3600 * 0.5, it: 300, ot: 7 }));
  fullDay(P + 39, 'b790s41y', (t, x) => ({ pv: 0, load: 500, grid: 0, batt: 500, pvt: 1, lt: 2 + x / 3600 * 0.5, ct: 3,
    dt: 4 + x / 3600 * 0.5, it: 5, ot: 6 }));
  const got = dayCheck(P + 39);
  check(/:balance=[^ ]*\/0\/false/.test(got), '41. battery counters moving with no battery watts: the balance is not covered', got);
}

// 42. two hours ago: an upload made at X+60, read at X+900 (held 360 s from X+60)
{
  const now = Math.floor(Date.now() / 1000), x = now - (now % 300) - 7200;
  putReadings([rd(P + 41, 'b790s42', x + 900, { pv_w: 1200, device_time: dt(x + 60) })]);
  build(P + 41, x, x + 901);
  const before = (blocks(P + 41, 'b790s42').find((b) => b.ts === x) || {}).covered_s;
  build(P + 41, x - 3600, x - 1800);   // b = x + 300: block x in the window, the read 10 min past b
  const after = (blocks(P + 41, 'b790s42').find((b) => b.ts === x) || {}).covered_s;
  check(before === 240 && after === 240, '42. a late-read upload\'s block stays through a rebuild ending before the read', [before, after]);
}

// 43. another session holds plant A's build lock; one poll saves A and B
{
  const t = Math.floor(Date.now() / 60000) * 60 - 60, blk = t - (t % 300), A = P + 42, B = P + 43;
  const a = session();
  a.send(`begin; select pg_advisory_xact_lock(hashtext('plants.blocks'), hashtext('${A}')); select 'locked=1'; select pg_sleep(6); rollback;`);
  await said(a, 'locked');
  const t0 = Date.now();
  const r = sql(`begin; set local billing.guarded = 'on';
    select public.poll_commit(gen_random_uuid(), ${t}, '[{"ts":${t},"sn":"b790s43a","plant_id":${A},"pv_w":1200,"device_time":"${dt(t)}","carried":false},{"ts":${t},"sn":"b790s43b","plant_id":${B},"pv_w":1200,"device_time":"${dt(t)}","carried":false}]'::jsonb, '[]', '[]', '[]', '[]', null, null) is not null;
    select (select count(*) from plants.inverter_5m where plant_id = ${A} and ts = ${blk}) || ' ' || (select count(*) from plants.inverter_5m where plant_id = ${B} and ts = ${blk});
    rollback;`);
  const ms = Date.now() - t0;
  a.end(''); await a.stop();
  check(r.status === 0 && r.stdout.trim().split('\n').at(-1) === '0 1' && ms < 1500, `43. one plant's build held: skipped at once (${ms} ms), the poll's other plant still built`, [r.status, r.stdout.trim().split('\n').at(-1), r.stderr.trim().split('\n')[0]]);
}

// 44. two inverters importing 500 W each all day; X's counters stop 25 min before the opening midnight, Y's don't
{
  for (const [sn, gap] of [['b790s44x', true], ['b790s44y', false]]) fullDay(P + 44, sn, (t, x) => {
    const on = !gap || x < -1500 + 300 || x >= 0;
    return { pv: 0, load: 500, grid: 500, batt: 0, pvt: on ? 50 : null, lt: on ? 200 + x / 7200 : null, ct: on ? 5 : null,
      dt: on ? 6 : null, it: on ? 300 + x / 7200 : null, ot: on ? 7 : null };
  });
  const got = dayCheck(P + 44);
  check(!/:bought=/.test(got) && /b790s44x:load=/.test(got), '44. different boundary blocks: the plant\'s grid not judged, each inverter still is', got);
}

// 45. A reads 230 V each minute 10:00-10:10; B last read 2 days and an hour before (removed: it counts 2 days
// past its last reading, SOLAR-790), and has a string row at 10:01
{
  putReadings(Array.from({ length: 11 }, (_, i) => rd(P + 45, 'b790s45a', H + i * 60, { grid_w: 100, grid_volt_v: 230 })));
  must(sql(`select plants.spans_seen(${P + 45}, 'b790s45b', ${H - 2 * 86400 - 3600}, ${H - 2 * 86400 - 3600})`), 'old span');
  must(sql(`set session_replication_role = replica; insert into public.strings (ts, sn, no, plant_id, volt_v, current_a, power_w) values (${H + 60}, 'b790s45b', 1, ${P + 45}, 300, 1, 300)`), 'string');
  build(P + 45, H, H + 601);
  const p = pblocks(P + 45).find((x) => x.ts === H) || {};
  check(p.covered_s === 300, '45. an inverter removed over 2 days before does not stop the plant counting', p.covered_s);
}

// 46. the nightly, one plant per call (SOLAR-829): two plants with readings an hour and a half ago are
// rebuilt and marked done; a third, marked tried tonight by a call that was cut off, is left alone
// and shows as failing on the admin page; one that failed last night and finishes tonight is cleared and
// stays cleared; a second call finds nothing to do
{
  const now = Math.floor(Date.now() / 1000), r0 = now - 5400 - (now % 60);
  made.push(...must(sql(`select t || '_d' || to_char(d, 'YYYYMMDD') from (select (now() at time zone 'UTC')::date + g as d from generate_series(-2, 1) g) x,
    unnest(array['strings', 'readings']) t where private.ensure_day_partition(t, d)`), 'today\'s tables').split('\n').filter(Boolean));
  for (const k of [46, 47, 48]) {
    putReadings(Array.from({ length: 11 }, (_, i) => rd(P + k, `b790s${k}`, r0 + i * 60, { pv_w: 600 })));
    must(sql(spans(P + k)), 'spans');
  }
  must(sql(`insert into private.nightly_plants (night, plant_id, tried_at) values ((now() at time zone 'UTC')::date, ${P + 48}, now() - interval '10 minutes'), ((now() at time zone 'UTC')::date - 1, ${P + 47}, now() - interval '1 day')`), 'tried');
  must(sql('call plants.blocks_nightly()'), 'nightly');
  const st = () => must(sql(`select string_agg(n.plant_id - ${P} || ':' || (n.done_at is not null) || ':' ||
      (select count(*) from plants.inverter_5m b where b.plant_id = n.plant_id), ' ' order by n.plant_id)
    from private.nightly_plants n where n.night = (now() at time zone 'UTC')::date and n.plant_id in (${P + 46}, ${P + 47}, ${P + 48})`), 'state');
  const first = st();
  must(sql('call plants.blocks_nightly()'), 'nightly again');
  const flags = must(sql(`select string_agg(name || '=' || failing, ' ' order by name) from private.job_checks
    where name in ('nightly:${P + 46}', 'nightly:${P + 47}', 'nightly:${P + 48}')`), 'flags');
  check(/^46:true:[1-9]\d* 47:true:[1-9]\d* 48:false:0$/.test(first) && st() === first && flags === `nightly:${P + 47}=false nightly:${P + 48}=true`,
    '46. the nightly: each plant rebuilt and marked done, one cut off tonight left alone and failing, a second call does nothing', [first, st(), flags]);
}

// SOLAR-811: the plant feed's minutes beside the inverters' blocks
const feed = (plant, rows) => must(sql(`insert into plants.feed_minute (plant_id, ts, pv_w, load_w, grid_w, batt_w)
  values ${rows.map((r) => `(${plant}, ${r.ts}, ${r.pv ?? 'null'}, ${r.load ?? 'null'}, ${r.grid ?? 'null'}, ${r.batt ?? 'null'})`).join(',')}`), 'feed');
const restOf = (plant) => JSON.parse(must(sql(`select coalesce(json_agg(b order by ts), '[]') from plants.inverter_5m b where plant_id = ${plant} and sn = ''`), 'rest'));
const sums = (plant, lo, hi) => must(sql(`select concat_ws(' ', coalesce(round(pv::numeric / 60, 2)::text, '-'), coalesce(round(load::numeric / 60, 2)::text, '-'), coalesce(round(imp::numeric / 60, 2)::text, '-')) from plants.block_sums(${plant}, ${lo}, ${hi})`), 'sums');
const slotPv = (plant, ts) => Number(must(sql(`select round(pv_w::numeric) from plants.block_slots(${plant}, ${ts}, ${ts + 300})`), 'slot'));
const rows = (plant, ts) => must(sql(`select string_agg(sn || ':' || rest, ',' order by sn) from plants.block_rows(${plant}, ${ts}, ${ts + 300})`), 'rows');
// one inverter, every minute for an hour up to H + 120 (n = 63; its hold is then 120 s)
const upTo = (plant, sn, f, n = 63) => putReadings(Array.from({ length: n }, (_, i) => rd(plant, sn, H - 3600 + i * 60, f)));

// 47. one inverter at 1,200 W solar, 100 W from the grid; the feed's 10:03 and 10:04 at 600 W solar, 400 W home, 200 W grid
{
  const Q = P + 49;
  upTo(Q, 'b790s49', { pv_w: 1200, load_w: 1100, grid_w: 100, grid_volt_v: 230 });
  feed(Q, [{ ts: H + 180, pv: 600, load: 400, grid: 200 }, { ts: H + 240, pv: 600, load: 400, grid: 200 }]);
  build(Q, H - 3600, H + 300);
  const inv = blocks(Q, 'b790s49').find((x) => x.ts === H) || {}, r = restOf(Q), g = pblocks(Q).find((x) => x.ts === H) || {};
  check(inv.covered_s === 240 && r.length === 1 && r[0].rest && r[0].ts === H && r[0].covered_s === 60 && near(r[0].pv_wh, 10, 0.01) && near(r[0].load_wh, 400 / 60, 0.01),
    '47. the feed counts for the 60 s the inverter does not cover (10:03 is under its hold), as a rest block beside its own', [inv.covered_s, r]);
  check(g.covered_s === 300 && near(g.bought_wh, 240 * 100 / 3600 + 200 / 60, 0.01), '47. ... the plant\'s grid: the inverter\'s 240 s and the feed\'s 60 s', [g.covered_s, g.bought_wh]);
  check(sums(Q, H, H + 300) === '90.00 80.00 10.00' && rows(Q, H) === ':true,b790s49:false', '47. ... the figures add both: 80 + 10 Wh solar', [sums(Q, H, H + 300), rows(Q, H)]);
  check(slotPv(Q, H) === 1080, '47. ... the slot\'s watts by time: (1,200 W x 240 s + 600 W x 60 s) / 300 s', slotPv(Q, H));
  const before = JSON.stringify([restOf(Q), pblocks(Q)]);
  build(Q, H - 3600, H + 300);
  must(sql(`select plants.minute_blocks(${Q}, ${H + 180}, ${H + 241})`), 'minute_blocks');
  check(JSON.stringify([restOf(Q), pblocks(Q)]).replace(/"built_at":"[^"]*"/g, '') === before.replace(/"built_at":"[^"]*"/g, ''), '47. ... built again (and by minute_blocks): the same');
  must(sql(`set session_replication_role = replica; insert into public.inverter_history (plant_id, sn, ts, pv_w, load_w, grid_w)
    values (${Q}, 'b790s49', ${H + 180}, 1200, 1100, 100), (${Q}, 'b790s49', ${H + 240}, 1200, 1100, 100)`), 'history');
  build(Q, H - 3600, H + 300);
  const inv2 = blocks(Q, 'b790s49').find((x) => x.ts === H) || {};
  check(restOf(Q).length === 0 && inv2.covered_s === 300 && sums(Q, H, H + 300).startsWith('100.00 '), '47. ... the inverter\'s history fills the gap: the rest goes, no double count', [restOf(Q), inv2.covered_s, sums(Q, H, H + 300)]);
}

// 48. A at 600 W read to 10:02 (held to 10:04), B to 10:01 (held to 10:03); the feed's 10:03 and 10:04 at 1,200 W
{
  const Q = P + 50;
  upTo(Q, 'b790s50a', { pv_w: 600, grid_w: 50, grid_volt_v: 230 });
  upTo(Q, 'b790s50b', { pv_w: 600, grid_w: 50, grid_volt_v: 230 }, 62);
  feed(Q, [{ ts: H + 180, pv: 1200, grid: 100 }, { ts: H + 240, pv: 1200, grid: 100 }]);
  build(Q, H - 3600, H + 300);
  const r = restOf(Q), g = pblocks(Q).find((x) => x.ts === H) || {};
  check(r.length === 1 && r[0].covered_s === 60 && near(r[0].pv_wh, 10 + 20, 0.01) && sums(P + 50, H, H + 300).startsWith('100.00 '),
    '48. two inverters: 10:03 (A read) adds B\'s 600 W, 10:04 (neither) the feed\'s 1,200 W: 100 Wh, as 1,200 W all 5 minutes', [r, sums(P + 50, H, H + 300)]);
  check(slotPv(Q, H) === 1200, '48. ... the slot\'s watts: 100 Wh over the 5 minutes, 1,200 W', slotPv(Q, H));
  check(g.covered_s === 300 && near(g.bought_wh, 180 * 100 / 3600 + 120 * 100 / 3600, 0.01), '48. ... the plant\'s grid: both known 180 s, the feed for the other 120 s', [g.covered_s, g.bought_wh]);
}

// 49. a block stored summed before SOLAR-811 (two feed minutes, 120 s), the inverter read to 10:02: a rest block
// (60 + 240 s); one standing for the whole 5 minutes (converted history), the inverter read to 10:00 and one feed
// minute (60 + 120 s): stays, alone
{
  for (const [Q, cov, mins, n] of [[P + 51, 120, [H + 180, H + 240], 63], [P + 52, 300, [H + 240], 61]]) {
    upTo(Q, `b790s${Q - P}`, { pv_w: 1200, grid_w: 100, grid_volt_v: 230 }, n);
    must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, '', ${cov}, 0, ${cov * 600 / 3600}, 0, 0)`), 'summed');
    feed(Q, mins.map((ts) => ({ ts, pv: 600 })));
    build(Q, H - 3600, H + 300);
  }
  const a = restOf(P + 51), b = restOf(P + 52);
  check(a.length === 1 && a[0].rest && a[0].covered_s === 60 && rows(P + 51, H) === ':true,b790s51:false', '49. a summed block of the feed\'s minutes becomes a rest block beside the inverter\'s', [a, rows(P + 51, H)]);
  check(b.length === 1 && !b[0].rest && b[0].covered_s === 300 && rows(P + 52, H) === ':false', '49. ... one standing for more stays, alone', [b, rows(P + 52, H)]);
}

// 50. A discharging 500 W read to 10:02, B to 10:01; the feed's 10:03 and 10:04 at -1,000 W
{
  const Q = P + 53;
  upTo(Q, 'b790s53a', { batt_power_w: 500, grid_volt_v: 230 });
  upTo(Q, 'b790s53b', { batt_power_w: 500, grid_volt_v: 230 }, 62);
  feed(Q, [{ ts: H + 180, batt: -1000 }, { ts: H + 240, batt: -1000 }]);
  build(Q, H - 3600, H + 300);
  const x = must(sql(`select round(chg::numeric / 60, 2) || ' ' || round(dischg::numeric / 60, 2) from plants.block_sums(${Q}, ${H}, ${H + 300})`), 'batt');
  check(x === '0.00 83.33', '50. the battery: the feed adds B\'s 500 W where A reads, 1,000 W where neither: 83.33 Wh out, none in', x);
}

// 51. A every minute, then at 10:03 charging 600 W (raw -600) for 30 s and discharging 600 W for 30 s; B read to 10:00
// (held to 10:02); the feed's 10:03 at 0 W: B's share then is 600 W out for 30 s and 600 W in for 30 s
{
  const Q = P + 54;
  upTo(Q, 'b790s54a', { batt_power_w: 0, grid_volt_v: 230 });
  putReadings([rd(Q, 'b790s54a', H + 180, { batt_power_w: -600 }), rd(Q, 'b790s54a', H + 210, { batt_power_w: 600 }),
    rd(Q, 'b790s54a', H + 240, { batt_power_w: 0 }), rd(Q, 'b790s54a', H + 300, { batt_power_w: 0 })]);
  upTo(Q, 'b790s54b', { batt_power_w: 0, grid_volt_v: 230 }, 61);
  feed(Q, [{ ts: H + 180, batt: 0 }]);
  build(Q, H - 3600, H + 300);
  const r = restOf(Q);
  check(r.length === 1 && near(r[0].batt_pos_wh, 5, 0.01) && near(r[0].batt_neg_wh, 5, 0.01), '51. the battery turning round in a minute: 5 Wh in and 5 Wh out, not netted to 0', r);
}

// 52. a summed block standing for 5 minutes with the plant's grid for all 5; the inverter read solar only to 10:02, one
// feed minute of solar only at 10:04: the plant would be known 300 s, its grid 0 s: the summed block and its grid stay
{
  const Q = P + 55;
  upTo(Q, 'b790s55', { pv_w: 1200 });
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, '', 300, 0, 100, 0, 0);
    insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s) values (${Q}, ${H}, 300, 10, 0, 0, 0)`), 'summed');
  feed(Q, [{ ts: H + 240, pv: 1200 }]);
  build(Q, H - 3600, H + 300);
  const r = restOf(Q), g = pblocks(Q).find((x) => x.ts === H) || {};
  check(r.length === 1 && !r[0].rest && r[0].covered_s === 300 && g.covered_s === 300 && near(g.bought_wh, 10, 0.01),
    '52. a summed block whose grid would be lost: it and its grid stay', [r, g]);
}

// 53. 10:00-10:04 the feed's minutes only, 600 W solar: a rest block; the minutes go (rolled up), then the inverter's
// history for the same minutes comes in
{
  const Q = P + 56;
  feed(Q, [0, 60, 120, 180, 240].map((d) => ({ ts: H + d, pv: 600 })));
  build(Q, H, H + 300);
  const before = sums(Q, H, H + 300);
  must(sql(`set session_replication_role = replica; delete from plants.feed_minute where plant_id = ${Q};
    insert into public.inverter_history (plant_id, sn, ts, pv_w) select ${Q}, 'b790s56', ${H} + i * 60, 600 from generate_series(0, 4) i`), 'roll up');
  build(Q, H, H + 300);
  check(before === '50.00 - -' && sums(Q, H, H + 300) === before && blocks(Q, 'b790s56').filter((x) => x.ts === H).length === 0,
    '53. the feed\'s old rest block stays the plant\'s; the history coming in later is not counted beside it', [before, sums(Q, H, H + 300), blocks(Q, 'b790s56')]);
}

// 54. A 600 W solar into 600 W home all block; B read to 9:57 only; the feed's 10:00-10:04 at 1,200 W solar, 1,200 W home
{
  const Q = P + 57;
  putReadings(Array.from({ length: 67 }, (_, i) => rd(Q, 'b790s57a', H - 3600 + i * 60, { pv_w: 600, load_w: 600 })));
  putReadings(Array.from({ length: 58 }, (_, i) => rd(Q, 'b790s57b', H - 3600 + i * 60, { pv_w: 600, load_w: 600 })));
  feed(Q, [0, 60, 120, 180, 240].map((d) => ({ ts: H + d, pv: 1200, load: 1200 })));
  build(Q, H - 3600, H + 300);
  const r = restOf(Q).find((x) => x.ts === H) || {};
  const day = must(sql(`select round((plants.day_flows_raw(${Q}, '${DAY}'))[1]::numeric * 1000, 2) || ' ' || round((select pv from plants.block_sums(${Q}, ${T0}, ${T0 + 86400}))::numeric / 60, 2)`), 'flows');
  const [home, pv] = day.split(' ');
  check(r.rest && r.covered_s === 0 && near(r.pv_wh, 50, 0.01) && home === pv, '54. B\'s share counts with no seconds of its own, in the day\'s flows as in its totals', [r.covered_s, r.pv_wh, day]);
}

// 55. A's stored block at 10:00 covers all 300 s (its readings gone); B one of the plant's then, never read;
// the feed's 10:00-10:04 at 1,200 W solar, 100 W grid
{
  const Q = P + 58;
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s58a', 300, 300, 50, 0, 0);
    select plants.spans_seen(${Q}, 'b790s58b', ${H - 600}, ${H + 600})`), 'stored');
  feed(Q, [0, 60, 120, 180, 240].map((d) => ({ ts: H + d, pv: 1200, grid: 100 })));
  build(Q, H, H + 300);
  const r = restOf(Q), g = pblocks(Q).find((x) => x.ts === H) || {};
  check(r.length === 1 && !r[0].rest && r[0].covered_s === 300 && near(r[0].pv_wh, 100, 0.01) && g.covered_s === 300 && near(g.bought_wh, 100 / 12, 0.01)
    && sums(Q, H, H + 300).startsWith('100.00 '), '55. a late feed over a block seen short: a summed block standing alone, its grid too', [r, g, sums(Q, H, H + 300)]);
}

// 56. one inverter read 100 W to 10:00 (held to 10:02), the feed's 10:02-10:04 at 1,000 W: 640 W average, peak not below it
{
  const Q = P + 59;
  upTo(Q, 'b790s59', { pv_w: 100, grid_volt_v: 230 }, 61);
  feed(Q, [120, 180, 240].map((d) => ({ ts: H + d, pv: 1000 })));
  build(Q, H - 3600, H + 300);
  const x = must(sql(`select round(pv_w::numeric) || ' ' || round(pv_max::numeric) || ' ' || (pv_max_ts - ts) from plants.block_slots(${Q}, ${H}, ${H + 300})`), 'peak');
  check(x === '640 640 0', '56. a slot with a rest block: peak 640 W, not the inverter\'s 100 W under its 640 W average', x);
}

// 57. as 55, the feed's 10:00 first, then 10:01-10:04
{
  const Q = P + 60;
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s60a', 300, 300, 50, 0, 0);
    select plants.spans_seen(${Q}, 'b790s60b', ${H - 600}, ${H + 600})`), 'stored');
  feed(Q, [{ ts: H, pv: 1200, grid: 100 }]);
  build(Q, H, H + 300);
  const first = restOf(Q).map((x) => x.covered_s).join();
  feed(Q, [60, 120, 180, 240].map((d) => ({ ts: H + d, pv: 1200, grid: 100 })));
  build(Q, H, H + 300);
  const r = restOf(Q), g = pblocks(Q).find((x) => x.ts === H) || {};
  check(first === '60' && r.length === 1 && !r[0].rest && r[0].covered_s === 300 && g.covered_s === 300, '57. a part refill, then the rest: the summed block takes all five minutes, its grid too', [first, r, g]);
}

// 58. one inverter whose stored block covers 300 s at 1,200 W, no plant grid stored; the feed's 10:00 with grid only
{
  const Q = P + 61;
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s61', 300, 300, 100, 0, 0)`), 'stored');
  feed(Q, [{ ts: H, grid: 100 }]);
  build(Q, H, H + 300);
  const g = pblocks(Q).find((x) => x.ts === H) || {};
  check(restOf(Q).length === 0 && g.covered_s === 60 && near(g.bought_wh, 100 / 60, 0.01) && sums(Q, H, H + 300).startsWith('100.00 '),
    '58. a grid-only feed minute: its grid kept, the inverter\'s 100 Wh still counts', [restOf(Q), g, sums(Q, H, H + 300)]);
  // SOLAR-888: that grid is marked as the feed's, and the feed's scale slots skip it
  const src = ['poller', 'history'].map((x) => must(sql(`select count(*) from public.q_day_agg(${Q}, '${DAY}', '${x}')`), 'q_day_agg'));
  check(g.feed_s === 60 && src.join() === '0,0', "58b. the feed's grid marked (60 s), not a scale slot", [g.feed_s, src]);
}

// 59. one inverter's stored block and the plant's grid cover 300 s, a summed block of one minute there before; the feed's five minutes at 600 W
{
  const Q = P + 62;
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s62', 300, 300, 100, 0, 0), (${Q}, ${H}, '', 60, 0, 10, 0, 0);
    insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s) values (${Q}, ${H}, 300, 5, 0, 0, 0)`), 'stored');
  feed(Q, [0, 60, 120, 180, 240].map((d) => ({ ts: H + d, pv: 600 })));
  build(Q, H, H + 300);
  const r = restOf(Q);
  check(r.length === 1 && !r[0].rest && r[0].covered_s === 300 && near(r[0].pv_wh, 50, 0.01), '59. a one-minute summed block takes a later refill of all five', r);
}

// 60. off grid: the inverter's stored block covers 300 s at 3,600 W, a summed block of 120 s; this build reads the
// inverter 240 s, and the feed's 10:03 and 10:04 at 3,600 W solar
{
  const Q = P + 63;
  upTo(Q, 'b790s63', { pv_w: 3600 });
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s63', 300, 300, 300, 0, 0), (${Q}, ${H}, '', 120, 0, 120, 0, 0)`), 'stored');
  feed(Q, [180, 240].map((d) => ({ ts: H + d, pv: 3600 })));
  build(Q, H - 3600, H + 300);
  check(restOf(Q).filter((x) => x.ts === H).length === 0 && sums(Q, H, H + 300).startsWith('300.00 '),
    '60. a summed block every inverter covers: it gives way, the inverter\'s 300 Wh counts', [restOf(Q), sums(Q, H, H + 300)]);
}

// 61. a summed block of 300 s, the plant's grid stored 60 s; the inverter's stored block 300 s, this build reads it 180 s
// at 100 W grid; the feed's 10:03 and 10:04 with grid only
{
  const Q = P + 64;
  upTo(Q, 'b790s64', { pv_w: 1200, grid_w: 100, grid_volt_v: 230 }, 62);
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s64', 300, 300, 100, 0, 0), (${Q}, ${H}, '', 300, 0, 100, 0, 0);
    insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s) values (${Q}, ${H}, 60, 2, 0, 0, 0)`), 'stored');
  feed(Q, [180, 240].map((d) => ({ ts: H + d, grid: 100 })));
  build(Q, H - 3600, H + 300);
  const r = restOf(Q).filter((x) => x.ts === H), g = pblocks(Q).find((x) => x.ts === H) || {};
  check(r.length === 1 && r[0].covered_s === 300 && g.covered_s === 180 && near(g.bought_wh, 5, 0.01),
    '61. the plant\'s grid: this build\'s own 180 s, longer than the stored 60 s and the feed\'s 120 s', [r, g]);
}

// 62. off grid: the inverter's stored block 300 s of home only, this build reads it 120 s; a summed block of 120 s
// at 600 W solar; the feed's five minutes at 600 W solar
{
  const Q = P + 65;
  upTo(Q, 'b790s65', { load_w: 600 }, 61);
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s65', 300, 300, null, 50, 0, 0), (${Q}, ${H}, '', 120, 0, 20, null, 0, 0)`), 'stored');
  feed(Q, [0, 60, 120, 180, 240].map((d) => ({ ts: H + d, pv: 600 })));
  build(Q, H - 3600, H + 300);
  const r = restOf(Q).filter((x) => x.ts === H);
  check(r.length === 1 && !r[0].rest && r[0].covered_s === 300 && near(r[0].pv_wh, 50, 0.01),
    '62. a refill longer than what the inverters this build reads cover: the summed block takes it, its solar kept', r);
}

// 63. two inverters: 10:00 history only (both), 10:05 read live (both), 10:10 history with a rest block,
// 10:15 history of one inverter only, 10:20 history of both and a summed block before (not rest)
{
  const Q = P + 66;
  must(sql(`select plants.spans_seen(${Q}, sn, ${H}, ${H + 1200}) from unnest(array['b790s66a', 'b790s66b']) sn;
    insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s, rest) values
      (${Q}, ${H}, 'b790s66a', 300, 0, 50, 0, 0, false), (${Q}, ${H}, 'b790s66b', 300, 0, 50, 0, 0, false),
      (${Q}, ${H + 300}, 'b790s66a', 300, 300, 50, 0, 0, false), (${Q}, ${H + 300}, 'b790s66b', 300, 300, 50, 0, 0, false),
      (${Q}, ${H + 600}, 'b790s66a', 300, 0, 50, 0, 0, false), (${Q}, ${H + 600}, 'b790s66b', 240, 0, 40, 0, 0, false),
      (${Q}, ${H + 600}, '', 60, 0, 10, 0, 0, true),
      (${Q}, ${H + 900}, 'b790s66a', 300, 0, 50, 0, 0, false),
      (${Q}, ${H + 1200}, 'b790s66a', 240, 0, 40, 0, 0, false), (${Q}, ${H + 1200}, 'b790s66b', 240, 0, 40, 0, 0, false),
      (${Q}, ${H + 1200}, '', 300, 0, 100, 0, 0, false)`), 'stored');
  const hm = (src) => must(sql(`select coalesce(string_agg(hm, ' ' order by hm), '') from public.q_day_agg(${Q}, '${DAY}', ${src})`), 'q_day_agg');
  const got = [hm(`'poller'`), hm(`'history'`), hm('null')];
  check(got[0] === '12:05' && got[1] === '12:00 12:05' && got[2] === '12:00 12:05 12:10 12:15 12:20',
    "63. the feed's scale slots: live only; history without a plant block or a missing inverter; all", got);
}

// 65. SOLAR-888: the inverter's stored block 180 s and the plant's grid 180 s measured; its history now covers 300 s
// of solar with no grid, the feed's 10:00-10:02 with grid: a rebuild as long, all of it the feed's, keeps the measured grid
{
  const Q = P + 67;
  must(sql(`select plants.spans_seen(${Q}, 'b790s67', ${H - 600}, ${H + 600});
    insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, voted_s, grid_off_s) values (${Q}, ${H}, 'b790s67', 180, 180, 60, 0, 0);
    insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s) values (${Q}, ${H}, 180, 10, 0, 0, 0);
    set session_replication_role = replica;
    insert into public.inverter_history (plant_id, sn, ts, pv_w) values ${[0, 60, 120, 180, 240].map((d) => `(${Q}, 'b790s67', ${H + d}, 1200)`).join(',')}`), 'stored');
  feed(Q, [0, 60, 120].map((d) => ({ ts: H + d, grid: 100 })));
  build(Q, H, H + 300);
  const i = must(sql(`select covered_s from plants.inverter_5m where plant_id = ${Q} and ts = ${H} and sn = 'b790s67'`), 'inv');
  const g = pblocks(Q).find((x) => x.ts === H) || {};
  check(i === '300' && g.covered_s === 180 && near(g.bought_wh, 10, 0.01) && g.feed_s === 0,
    "65. an equal-length rebuild of the feed's grid keeps the measured grid", [i, g]);
}

// 66. SOLAR-932: 2026-09-01, blocks as the old 5-minute rows made them: the slot's top watts, no second.
// The day graph gives each peak its watts and the slot's start, never a peak without a time
{
  const Q = P + 68, D = '2026-09-01', S = Date.parse(`${D}T10:00:00Z`) / 1000;
  must(sql(`insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, voted_s, grid_off_s)
      values (${Q}, ${S}, 'b790s68', 300, 0, 400, 200, 0, 0), (${Q}, ${S + 300}, 'b790s68', 300, 0, 250, 300, 0, 0);
    insert into plants.plant_5m (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s, pv_max_w, load_max_w, grid_max_w)
      values (${Q}, ${S}, 300, 50, 0, 0, 0, 6008, 3100, 900), (${Q}, ${S + 300}, 300, 100, 0, 0, 0, 4000, 4200, 1500)`), 'stored');
  const pk = JSON.parse(must(sql(`select public.api_day('${D}', ${Q}) -> 'peak'`), 'api_day'));
  const hm = (ts) => new Date(ts * 1000 + 2 * 3600 * 1000).toISOString().slice(11, 16); // the plant's clock (UTC+2)
  check(pk.pv?.w === 6008 && pk.pv?.time === hm(S) && pk.load?.w === 4200 && pk.load?.time === hm(S + 300)
    && pk.grid?.w === 1500 && pk.grid?.time === hm(S + 300),
    "66. a day of blocks from the old 5-minute rows: each peak with its watts and its slot's start", pk);
}

// SOLAR-888: across every plant above, a block whose rest holds grid has its plant grid marked as the feed's;
// a block marked has the feed's minutes stored beside it (a rest or summed block), case 58 apart
{
  const x = must(sql(`select count(*) filter (where r.ts is not null) || ' ' || count(*) filter (where r.ts is not null and g.feed_s = 0)
      || ' ' || count(*) filter (where g.feed_s > 0 and g.plant_id <> ${P + 61}
                                   and not exists (select 1 from plants.inverter_5m z where z.plant_id = g.plant_id and z.ts = g.ts and z.sn = ''))
    from plants.plant_5m g
    left join plants.inverter_5m r on r.plant_id = g.plant_id and r.ts = g.ts and r.sn = '' and r.rest
          and (r.grid_pos_wh is not null or r.grid_neg_wh is not null)
   where g.plant_id between ${P} and ${P + 99}`), 'feed marks');
  const [withRest, unmarked, stray] = x.split(' ').map(Number);
  check(withRest > 0 && unmarked === 0 && stray === 0, "64. every block whose rest holds grid marked as the feed's; none marked without the feed", x);
}

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
