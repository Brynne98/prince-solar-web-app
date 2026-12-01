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
  const ref = { current: { isToday: false, date: '2026-11-28', data: { points: [] } } }, last = { current: null };
  let n = 0;
  globalThis.reactStub = { useState: (v) => [v, () => {}], useEffect() {}, useRef: () => (n++ % 2 ? last : ref) };
  try {
    const daily = [{ date: '2026-11-27', pv: 25.8 }, { date: '2026-11-28', pv: 25.0 }, { date: '2026-11-30', pv: 1 }];
    const s = ctx.useShownDay({ date: '2026-11-27', todayStr: '2026-11-30', isToday: false }, null, 0);
    eq([s.dim['aria-busy'], s.total(daily, 'pv', 3)], [true, 25.0]);
    // today held while a past day loads: today's live figure
    ref.current = { isToday: true, date: '2026-11-30', data: { points: [] } };
    eq(ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-11-30', isToday: false }, null, 0).total(daily, 'pv', 3), 3);
    // and past the plant's midnight it is named by its date, as its figures are that day's
    const late = ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-12-01', isToday: false }, null, 0);
    eq([late.dayWord === 'today', late.total(daily, 'pv', 3)], [false, 1]);
    // a Refresh clears the 30 days while they load again: the last ones stay; a failed load doesn't
    const next = ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-12-01', isToday: false }, null, 1); // the next render
    eq([next.total(null, 'pv', 3), next.total(false, 'pv', 3)], [1, undefined]);
  } finally { delete globalThis.reactStub; }
});

// SOLAR-717: one ask per plant and past day, shared by every chart and card, until its day rows
// change (rev) or a Refresh (rk); the reply's arrays as points
await test('a past day is asked once and kept until its rev changes', async () => {
  const rpc = globalThis.sbStub.rpc, asks = [];
  globalThis.sbStub.rpc = (fn, params) => { asks.push([fn, params.p_date]); return Promise.resolve({ data: {
    date: params.p_date, pv: [null, 1200], load: [null, 800], batt: [null, -300], grid: [null, 0], soc: [null, 55], est: [1],
    peak: { pv: { w: 1500, time: '00:07' } }, figures: { pv: 1.5 } }, error: null }); };
  try {
    ctx.setCurrentPlant(7);
    const [a, b] = await Promise.all([ctx.fetchDay('2026-11-29', 'r1', 0), ctx.fetchDay('2026-11-29', 'r1', 0)]);
    eq([asks.length, a === b], [1, true]);
    eq(a.points[1], { t: 5, pv: 1200, load: 800, batt: -300, grid: 0, soc: 55, est: true });
    eq([a.points[0].pv, a.points[0].est, ctx.dayPeak(a, 'pv'), a.figures], [null, false, { t: 7, pv: 1500 }, { pv: 1.5 }]);
    await ctx.fetchDay('2026-11-29', 'r1', 0);
    eq(asks.length, 1);
    await ctx.fetchDay('2026-11-28', 'r1', 0);
    await ctx.fetchDay('2026-11-29', 'r1', 0); // another day kept beside it
    eq(asks.length, 2);
    await ctx.fetchDay('2026-11-29', 'r2', 0); // a refill built the day again
    await ctx.fetchDay('2026-11-28', 'r1', 0); // an old rev's day is not kept
    await ctx.fetchDay('2026-11-29', 'r2', 1); // a Refresh
    await ctx.fetchDay(); await ctx.fetchDay(); // today: afresh each time
    eq(asks, [['api_day', '2026-11-29'], ['api_day', '2026-11-28'], ['api_day', '2026-11-29'], ['api_day', '2026-11-28'], ['api_day', '2026-11-29'], ['api_day', null], ['api_day', null]]);
  } finally { globalThis.sbStub.rpc = rpc; }
});

// SOLAR-714: Where it went on Solar, Home and Grid against Power flow's Today column
const ALL = { batt: true, grid: true };
const rowsOf = (sh, card) => sh[card].filter(d => d[1] >= 0.05).map(d => [d[0], d[1]]);
const rowOf = (sh, card, name) => (sh[card].find(d => d[0] === name) || [])[1] || 0;
// a total as shown, in tenths: 0.1 kWh, or 0.01 MWh from 1,000 kWh
const shownT = (v) => { const t = Math.round(v * 10), s = t >= 10000 ? 100 : 1; return Math.round(t / s) * s; };
const t10 = (v) => Math.round(v * 10);
// every rule at once: rows add up to the total shown, no set of flows above the day's figure,
// a shared flow the same on every card
function valid(raw, tot, has = ALL) {
  const sh = ctx.dayShares(raw, tot, has);
  for (const [card, key] of [['solar', 'pv'], ['home', 'load'], ['grid', 'imp'], ['out', 'exp']]) {
    if (sh[card].some(d => d[1] < 0)) throw new Error(card + ' has a row below 0');
    if (tot[key] != null && tot[key] >= 0) eq([card, sh[card].reduce((t, d) => t + t10(d[1]), 0)], [card, shownT(tot[key])]);
  }
  for (const [key, rows] of [['chg', [['solar', 'Battery'], ['grid', 'Battery']]], ['dischg', [['home', 'Battery'], ['out', 'Battery']]]])
    if (tot[key] != null && tot[key] >= 0 && rows.reduce((t, [c, n]) => t + t10(rowOf(sh, c, n)), 0) > shownT(tot[key])) throw new Error(key + ' passed');
  eq([rowOf(sh, 'solar', 'Home'), rowOf(sh, 'solar', 'Grid'), rowOf(sh, 'home', 'Grid')], [rowOf(sh, 'home', 'Solar'), rowOf(sh, 'out', 'Solar'), rowOf(sh, 'grid', 'Home')]);
  return sh;
}

// today, the totals are Power flow's Today figure (plants.now), whatever the 30 days hold:
// none yet, failed, or loaded before the plant's midnight with no row for today
await test('Where it went today equals Power flow today', async () => {
  const ref = { current: null }, last = { current: null };
  let n = 0;
  globalThis.reactStub = { useState: (v) => [v, () => {}], useEffect() {}, useRef: () => (n++ % 2 ? last : ref) };
  try {
    const pick = { date: '2026-12-01', todayStr: '2026-12-01', isToday: true };
    const now = { pv: 36.06, load: 28.91, imp: 0, exp: 2.69, chg: 14.7, dischg: 10.4 }; // a plants.now today
    const a = { pvToday: now.pv, loadToday: now.load, gridFromToday: now.imp, gridToToday: now.exp, battChgToday: now.chg, battDischgToday: now.dischg };
    const flows = { pvHome: 20.4, pvBatt: 12.9, pvGrid: 2.1, battHome: 8.2, battGrid: 0.5, gridHome: 0.3, gridBatt: 0 }; // 5-minute sums
    const yesterdays = [{ date: '2026-11-30', pv: 30, load: 25, imp: 1, exp: 2, chg: 9, dischg: 9 }];
    for (const daily of [yesterdays, [{ date: '2026-12-01', pv: 1, load: 1, imp: 1, exp: 1, chg: 1, dischg: 1 }], null, false]) {
      const s = ctx.useShownDay(pick, { points: [] }, 0);
      const sh = valid(flows, { pv: s.total(daily, 'pv', a.pvToday), load: s.total(daily, 'load', a.loadToday), imp: s.total(daily, 'imp', a.gridFromToday),
        exp: s.total(daily, 'exp', a.gridToToday), chg: s.total(daily, 'chg', a.battChgToday), dischg: s.total(daily, 'dischg', a.battDischgToday) });
      eq([sh.total.solar, sh.total.home, sh.total.grid, sh.total.out], [36.1, 28.9, 0, 2.7]);
    }
    // a total on a rounding tie: the rows add to the figure Power flow prints
    eq(valid({ pvHome: 0.1, pvBatt: 0.1 }, { pv: 0.15 }).total.solar, 0.2);
    // a past day with no counter keeps its measured split
    eq(rowsOf(valid({ pvHome: 4 }, {}), 'solar'), [['Home', 4]]);
    // before the day's first reading plants.now has no today: Power flow reads 0.0, so does the card
    eq(ctx.useShownDay(pick, { points: [] }, 0).total(yesterdays, 'pv', null), 0);
  } finally { delete globalThis.reactStub; }
});

// 538820 on 30 Nov: solar into the battery read 14.8 against 14.7 charged, and solar to the
// home 20.3 on Solar against 20.1 on Home
await test('Where it went: one flow, one figure, within Power flow today', async () => {
  const raw = { pvHome: 20.107, pvBatt: 14.709, pvGrid: 1.131, battHome: 8.904, battGrid: 1.585, gridHome: 0, gridBatt: 0 };
  const sh = valid(raw, { pv: 36.06, load: 29.04, chg: 14.72, dischg: 10.58, imp: 0, exp: 2.71 });
  eq(rowsOf(sh, 'solar'), [['Home', 20.1], ['Battery', 14.7], ['Grid', 1.1], ['Not measured', 0.2]]);
  eq(rowsOf(sh, 'home'), [['Solar', 20.1], ['Battery', 8.9]]);
  eq(rowsOf(sh, 'out'), [['Solar', 1.1], ['Battery', 1.6]]);
  // hidden rows take nothing and count for nothing
  eq(rowsOf(valid({ pvHome: 1, pvBatt: 1, pvGrid: 1 }, { pv: 3 }, { batt: false, grid: true }), 'solar'), [['Home', 1], ['Grid', 1], ['Not measured', 1]]);
  // many random days: every rule holds
  let seed = 7;
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  const maybe = (v) => (rnd() < 0.15 ? undefined : rnd() < 0.1 ? 0 : v);
  for (let i = 0; i < 3000; i++) {
    const big = rnd() < 0.1 ? 200 : 1;
    const raw = Object.fromEntries(['pvHome', 'pvBatt', 'pvGrid', 'battHome', 'battGrid', 'gridHome', 'gridBatt'].map(k => [k, rnd() < 0.1 ? 0 : rnd() * 10 * big]));
    const tot = Object.fromEntries(['pv', 'load', 'imp', 'exp', 'chg', 'dischg'].map(k => [k, maybe(rnd() * 25 * big)]));
    valid(raw, tot, { batt: rnd() > 0.1, grid: rnd() > 0.1 });
  }
});

// Sol's re-checks of v0.69.3 and v0.69.4: one case each
await test('Where it went: no unlabelled kWh, one clamp, one rounding, nothing guessed, a Today bar', async () => {
  // a cap leaves 1.0 of solar with no flow: a row of its own
  eq(rowsOf(valid({ pvHome: 3 }, { pv: 3, load: 2 }), 'solar'), [['Home', 2], ['Not measured', 1]]);
  // every cap at 0: still 1.0 of rows, so the card isn't "No solar yet"
  eq(rowsOf(valid({ pvHome: 0.5, pvBatt: 0.5 }, { pv: 1, load: 0, chg: 0 }), 'solar'), [['Not measured', 1]]);
  // Sent out 3.0, solar 1.0, discharged 1.0: the rows add up to 3.0
  eq(rowsOf(valid({ pvGrid: 1, battGrid: 2 }, { exp: 3, dischg: 1 }), 'out'), [['Solar', 1], ['Battery', 1], ['Not measured', 1]]);
  // a negative counter reads 0 where Power flow and the cards both read it
  const agg = ctx.aggregate({ today: { load: -1, pv: 2, chg: -0.5, saved: -3 } });
  eq([agg.loadToday, agg.pvToday, agg.battChgToday, agg.savedToday], [0, 2, 0, -3]);
  // 1004.96 kWh reads the same in Power flow (raw) and on the card
  eq(ctx.fmtEnergyParts(1004.96), ctx.fmtEnergyParts(rowOf(valid({ pvHome: 1004.96 }, { pv: 1004.96, load: 1004.96 }), 'solar', 'Home')));
  eq(ctx.fmtEnergySmart(1004.96), ctx.fmtEnergySmart(1005));
  // no readings: all Not measured, on a past day, with a bigger load, and for Sent out
  eq(rowsOf(valid({}, { pv: 3 }), 'solar'), [['Not measured', 3]]);
  eq(rowsOf(valid({}, { pv: 3, load: 5 }), 'solar'), [['Not measured', 3]]);
  eq(rowsOf(valid({}, { exp: 3, dischg: 4 }), 'out'), [['Not measured', 3]]);
  // 2,010 kWh as 1,005 + 1,005: the rows as shown add up to the total as shown
  const mwh = (v) => Number(ctx.fmtEnergyParts(v)[0]);
  const sh = valid({ pvHome: 1005, pvBatt: 1005 }, { pv: 2010 });
  eq(Math.round(rowsOf(sh, 'solar').reduce((t, [, v]) => t + mwh(v), 0) * 100), Math.round(mwh(2010) * 100));
  // no live figure today: the bar reads 0, as Power flow does; rows that end yesterday get one
  eq(ctx.withLiveToday([{ date: '2026-12-01', pv: 5 }, { date: '2026-11-30', pv: 4 }], '2026-12-01', 'pv', null).map(r => r.pv), [0, 4]);
  eq(ctx.withLiveToday([{ date: '2026-11-29', pv: 3 }, { date: '2026-11-30', pv: 4 }], '2026-12-01', 'pv', null).map(r => [r.date, r.pv]),
    [['2026-11-30', 4], ['2026-12-01', 0]]);
});

// SOLAR-734: a page reloaded for a release can get the old config.js from a cache; the code
// running is the build's, so the version shown and sent is the build's
await test('SOLAR-734: the version reported is the running build\'s, not a cached config.js\'s', async () => {
  const reg = [];
  browser({ posthog: { __loaded: true, register: (p) => reg.push(p) } });
  const cached = globalThis.APP_VERSION;
  globalThis.__BUILT_VERSION__ = 'v99.0.0';
  await loadApp({ fresh: true });
  eq([cached !== 'v99.0.0', globalThis.APP_VERSION, reg], [true, 'v99.0.0', [{ app_version: 'v99.0.0' }]]);
});

if (failed) console.log(failed + ' failed');
// the app's page clock (pageClock, SOLAR-709) keeps a timer armed, as on a page
process.exit(failed ? 1 : 0);
