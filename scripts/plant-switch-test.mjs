// Plant switch (SOLAR-646): an answer asked for before a switch must not land after it.
// Runs the app's modules (scripts/app-modules.mjs) with a Supabase stub
// whose replies come back only when the test lets them.
//   node scripts/plant-switch-test.mjs    exit 1 on any failure
import { browser, loadApp } from './app-modules.mjs';

const pending = [];
browser();
globalThis.sbStub = {
  auth: { onAuthStateChange() { return { data: { subscription: { unsubscribe() {} } } }; } },
  // each reply waits until release() and answers with the plant it was asked for
  rpc: (fn, params) => new Promise((res) => pending.push(() => res({ data: { plant: params.p_plant, days: params.p_plant }, error: null }))),
};
const ctx = await loadApp();
const release = async (i) => { pending[i](); await new Promise(r => setTimeout(r, 0)); };
const settle = (p) => p.then(v => ({ ok: v }), e => ({ stale: ctx.isStale(e), e }));

let failed = 0;
const test = async (name, fn) => {
  pending.length = 0;
  try { await fn(); console.log('ok   ' + name); } catch (e) { failed += 1; console.log('FAIL ' + name + ': ' + e.message); }
};
const eq = (got, want) => { if (JSON.stringify(got) !== JSON.stringify(want)) throw new Error('got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want)); };

await test('A answered after a switch to B is refused', async () => {
  ctx.setCurrentPlant(1);
  const a = settle(ctx.fetchPlantDays());
  ctx.setCurrentPlant(2);
  const b = settle(ctx.fetchPlantDays());
  await release(1); await release(0);
  eq([await a, await b].map(r => r.ok ?? (r.stale ? 'stale' : 'error')), ['stale', 2]);
});

await test('A, B, A: the first A answered last is refused, the second A is kept', async () => {
  ctx.setCurrentPlant(1);
  const a1 = settle(ctx.fetchPlantDays());
  ctx.setCurrentPlant(2);
  ctx.setCurrentPlant(1);
  const a2 = settle(ctx.fetchPlantDays());
  await release(1); await release(0);
  eq([await a1, await a2].map(r => r.ok ?? (r.stale ? 'stale' : 'error')), ['stale', 1]);
});

await test('the same plant set again (a settings reload) keeps answers in flight', async () => {
  ctx.setCurrentPlant(1);
  const a = settle(ctx.fetchPlantDays());
  ctx.setCurrentPlant(1);
  await release(0);
  eq((await a).ok, 1);
});

await test('a shared answer from before A, B, A is not handed to the second A', async () => {
  ctx.setCurrentPlant(1);
  const a1 = settle(ctx.fetchInverterHistory(null, 0));
  ctx.setCurrentPlant(2);
  ctx.setCurrentPlant(1);
  const a2 = settle(ctx.fetchInverterHistory(null, 0));
  eq(pending.length, 2);
  await release(0); await release(1);
  eq([(await a1).stale, (await a2).ok], [true, []]);
});

// SOLAR-710: while a picked day loads, the day on screen stays, and Where it went must scale
// its split to that day's total, not the picked day's
await test('a day still loading leaves the shown day its own total', async () => {
  // the hook's refs in its order: the day on screen, then the last 30 days' totals
  const ref = { current: { isToday: false, date: '2026-11-28', data: { points: [], totals: {} } } }, last = { current: null };
  let n = 0;
  globalThis.reactStub = { useState: (v) => [v, () => {}], useEffect() {}, useRef: () => (n++ % 2 ? last : ref) };
  try {
    const daily = [{ date: '2026-11-27', pv: 25.8 }, { date: '2026-11-28', pv: 25.0 }, { date: '2026-11-30', pv: 1 }];
    const s = ctx.useShownDay({ date: '2026-11-27', todayStr: '2026-11-30', isToday: false }, null, 0);
    eq([s.dim['aria-busy'], s.total(daily, 'pv', 3)], [true, 25.0]);
    // today held while a past day loads: today's live figure
    ref.current = { isToday: true, date: '2026-11-30', data: { points: [], totals: {} } };
    eq(ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-11-30', isToday: false }, null, 0).total(daily, 'pv', 3), 3);
    // and past the plant's midnight it is named by its date, as its figures are that day's
    const late = ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-12-01', isToday: false }, null, 0);
    eq([late.dayWord === 'today', late.total(daily, 'pv', 3)], [false, 1]);
    // a Refresh clears the 30 days while they load again: the last ones stay; a failed load doesn't
    const next = ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-12-01', isToday: false }, null, 1); // the next render
    eq([next.total(null, 'pv', 3), next.total(false, 'pv', 3)], [1, undefined]);
  } finally { delete globalThis.reactStub; }
});

// SOLAR-714: today, Where it went's total is Power flow's Today figure (plants.now), whatever the
// 30 days hold: none yet, failed, or loaded before the plant's midnight with no row for today
await test('Where it went today equals Power flow today', async () => {
  const ref = { current: null }, last = { current: null };
  let n = 0;
  globalThis.reactStub = { useState: (v) => [v, () => {}], useEffect() {}, useRef: () => (n++ % 2 ? last : ref) };
  try {
    const pick = { date: '2026-12-01', todayStr: '2026-12-01', isToday: true };
    const now = { pv: 36.06, load: 28.91, imp: 0, exp: 2.69 }; // a plants.now today
    const flows = { pvHome: 20.4, pvBatt: 12.9, pvGrid: 2.1, battHome: 8.2, gridHome: 0.3, gridBatt: 0 }; // 5-minute sums
    const shown = (parts, whole) => ctx.toDayTotal(parts, whole).filter(d => d[3] && d[1] >= 0.05).reduce((t, d) => t + d[1], 0);
    const kwh = (v) => (Math.round(v * 10) / 10).toFixed(1);
    const yesterdays = [{ date: '2026-11-30', pv: 30, load: 25, imp: 1, exp: 2 }];
    for (const daily of [yesterdays, [{ date: '2026-12-01', pv: 1, load: 1, imp: 1, exp: 1 }], null, false]) {
      const s = ctx.useShownDay(pick, { points: [], totals: {} }, 0);
      const cards = [
        [shown([['Home', flows.pvHome, '', true], ['Battery', flows.pvBatt, '', true], ['Grid', flows.pvGrid, '', true]], s.total(daily, 'pv', now.pv)), now.pv],
        [shown([['Solar', flows.pvHome, '', true], ['Battery', flows.battHome, '', true], ['Grid', flows.gridHome, '', true]], s.total(daily, 'load', now.load)), now.load],
        [shown([['Home', flows.gridHome, '', true], ['Battery', flows.gridBatt, '', true]], s.total(daily, 'imp', now.imp)), now.imp],
        [s.total(daily, 'exp', now.exp), now.exp],
      ];
      eq(cards.map(([card]) => kwh(card)), cards.map(([, flow]) => kwh(flow)));
    }
    // a total on a rounding tie: the parts add to the figure Power flow prints
    eq(kwh(shown([['Home', 0.1, '', true], ['Battery', 0.1, '', true]], 0.15)), kwh(0.15));
    // a past day whose counter is unknown keeps its split
    eq(shown([['Home', 4, '', true]], null), 4);
    // before the day's first reading plants.now has no today: Power flow reads 0.0, the card nothing
    eq(ctx.useShownDay(pick, { points: [], totals: {} }, 0).total(yesterdays, 'pv', null), 0);
  } finally { delete globalThis.reactStub; }
});

// SOLAR-714: no part of a split passes the day's own figure for that flow (Power flow's Today),
// and the parts add up to the total shown. 538820 on 30 Nov: solar into the battery read 14.8
// kWh against 14.7 charged.
await test('Where it went parts stay within Power flow today and add up', async () => {
  const tenths = (v) => Math.round(v * 10);
  const check = (parts, total) => {
    const out = ctx.toDayTotal(parts, total);
    const shown = parts.map((d, i) => [d, out[i]]).filter(([d]) => d[3]);
    const over = shown.filter(([d, o]) => d[4] != null && tenths(o[1]) > Math.max(0, tenths(d[4])));
    if (over.length) throw new Error(over.map(([, o]) => o[0] + ' ' + o[1]).join(', ') + ' over its cap');
    // every row shown, Not measured included, adds up to the total
    eq(out.filter(d => d[3]).reduce((t, d) => t + tenths(d[1]), 0), tenths(total));
    return shown.map(([, o]) => o[1]);
  };
  const now = { pv: 36.06, load: 29.04, chg: 14.72, dischg: 10.58, imp: 0, exp: 2.71 };
  eq(check([['Home', 20.107, '', true, now.load], ['Battery', 14.709, '', true, now.chg], ['Grid', 1.131, '', true, now.exp]], now.pv), [20.3, 14.7, 1.1]);
  eq(check([['Solar', 20.107, '', true, now.pv], ['Battery', 8.904, '', true, now.dischg], ['Grid', 0, '', true, now.imp]], now.load), [20.1, 8.9, 0]);
  // a part that measured nothing takes nothing: what the others have no room for is Not measured
  eq(check([['a', 1, '', true, 0], ['b', 0, '', true, 1]], 1), [0, 0]);
  // a hidden part's room doesn't count
  eq(check([['a', 1, '', false, 2], ['b', 1, '', true, 0.2], ['c', 1, '', true]], 1), [0.2, 0.8]);
  // many random days: every part within its cap, the parts adding up to the total
  let seed = 7;
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  for (let i = 0; i < 2000; i++) {
    const parts = [0, 1, 2].map(k => ['p' + k, rnd() < 0.1 ? 0 : rnd() * 20, '', rnd() > 0.1, rnd() < 0.2 ? undefined : rnd() < 0.1 ? 0 : rnd() * 25]);
    const room = parts.reduce((t, d) => t + (d[4] == null ? Infinity : d[4]), 0);
    check(parts, Math.min(room, rnd() * 40));
  }
});

// SOLAR-714, Sol's re-check of v0.69.3: one case each
await test('Where it went: no unlabelled kWh, one clamp, one rounding, bars as Power flow', async () => {
  const rows = (parts, total) => ctx.toDayTotal(parts, total).filter(d => d[3] && d[1] >= 0.05).map(d => [d[0], d[1]]);
  // 1. Solar 3.0, Home its only destination, capped at 2.0: the 1.0 left is a row of its own
  eq(rows([['Home', 3, '', true, 2]], 3), [['Home', 2], ['Not measured', 1]]);
  // 2. Solar 1.0 with every cap at 0: still 1.0 of rows, so the card isn't "No solar yet"
  eq(rows([['Home', 0.5, '', true, 0], ['Battery', 0.5, '', true, 0]], 1), [['Not measured', 1]]);
  // 3. Sent out 3.0, solar 1.0, discharged 1.0: the rows add up to 3.0
  eq(rows([['Solar', 1, '', true, 1], ['Battery', 2, '', true, 1]], 3), [['Solar', 1], ['Battery', 1], ['Not measured', 1]]);
  // 4. a negative counter reads 0 where Power flow and the cards both read it
  const agg = ctx.aggregate([], {}, { today: { load: -1, pv: 2, chg: -0.5, saved: -3 } });
  eq([agg.loadToday, agg.pvToday, agg.battChgToday, agg.savedToday], [0, 2, 0, -3]);
  // 5. 1004.96 kWh reads the same in Power flow (raw) and on the card (rounded to 0.1)
  eq(ctx.fmtEnergyParts(1004.96), ctx.fmtEnergyParts(rows([['Home', 1004.96, '', true, 1004.96]], 1004.96)[0][1]));
  eq(ctx.fmtEnergySmart(1004.96), ctx.fmtEnergySmart(1005));
  // 6. no live figure today: the bar reads 0, as Power flow does, not the 30-day row's 5.0
  eq(ctx.withLiveToday([{ date: '2026-12-01', pv: 5 }, { date: '2026-11-30', pv: 4 }], '2026-12-01', 'pv', null).map(r => r.pv), [0, 4]);
});

// SOLAR-714, Sol's re-check of v0.69.4: no split data, and totals in MWh
await test('Where it went: nothing guessed without readings, MWh parts add up, a Today bar', async () => {
  const rows = (parts, total) => ctx.toDayTotal(parts, total).filter(d => d[3] && d[1] >= 0.05).map(d => [d[0], d[1]]);
  // 1. a past day with 3.0 made and no 5-minute readings: all of it Not measured
  eq(rows([['Home', 0, '', true], ['Battery', 0, '', true], ['Grid', 0, '', true]], 3), [['Not measured', 3]]);
  // 2. 3.0 made, 5.0 used, no readings: none of it goes to Home on a guess
  eq(rows([['Home', 0, '', true, 5], ['Battery', 0, '', true, 2]], 3), [['Not measured', 3]]);
  // 3. 3.0 sent out with no readings: all of it Not measured
  eq(rows([['Solar', 0, '', true, 0], ['Battery', 0, '', true, 4]], 3), [['Not measured', 3]]);
  // 4. 2,010 kWh as 1,005 + 1,005: the parts as shown add up to the total as shown
  const mwh = (v) => Number(ctx.fmtEnergyParts(v)[0]);
  const parts = rows([['a', 1005, '', true], ['b', 1005, '', true]], 2010);
  eq(Math.round(parts.reduce((t, [, v]) => t + mwh(v), 0) * 100), Math.round(mwh(2010) * 100));
  // 5. rows that end yesterday, no live figure: a Today bar of 0, still 2 bars
  eq(ctx.withLiveToday([{ date: '2026-11-29', pv: 3 }, { date: '2026-11-30', pv: 4 }], '2026-12-01', 'pv', null).map(r => [r.date, r.pv]),
    [['2026-11-30', 4], ['2026-12-01', 0]]);
});

if (failed) console.log(failed + ' failed');
// the app's page clock (pageClock, SOLAR-709) keeps a timer armed, as on a page
process.exit(failed ? 1 : 0);
