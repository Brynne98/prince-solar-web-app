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
  eq([(await a1).stale, (await a2).ok], [true, { inverters: [], outRuns: [] }]);
});

// SOLAR-710: while a picked day loads, the day on screen stays, and Where it went with it: its own
// split, never the picked day's (SOLAR-800: the server's, today's with the plant's answer)
await test('a day still loading leaves the shown day its own split', async () => {
  const X = { total: { solar: 25 } }, T = { total: { solar: 3 } };
  const ref = { current: { isToday: false, date: '2026-11-28', data: { date: '2026-11-28', points: [], split: X } } };
  globalThis.reactStub = { useState: (v) => [v, () => {}], useEffect() {}, useRef: () => ref };
  try {
    const s = ctx.useShownDay({ date: '2026-11-27', todayStr: '2026-11-30', isToday: false }, null, 0, null, T);
    eq([s.dim['aria-busy'], s.split], [true, X]);
    // today held while a past day loads: today's, from the plant's answer
    ref.current = { isToday: true, date: '2026-11-30', data: { date: '2026-11-30', points: [] } };
    eq(ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-11-30', isToday: false }, null, 0, null, T).split, T);
    // and past the plant's midnight it is named by its date, with no split of today's
    const late = ctx.useShownDay({ date: '2026-11-28', todayStr: '2026-12-01', isToday: false }, null, 0, null, T);
    eq([late.dayWord === 'today', late.split], [false, null]);
  } finally { delete globalThis.reactStub; }
});

// SOLAR-717: one ask per plant and past day, shared by every chart and card, until its day rows
// change (rev) or a Refresh (rk); the reply's arrays as points
await test('a past day is asked once and kept until its rev changes', async () => {
  const rpc = globalThis.sbStub.rpc, asks = [];
  globalThis.sbStub.rpc = (fn, params) => { asks.push([fn, params.p_date]); return Promise.resolve({ data: {
    date: params.p_date, pv: [null, 1200], load: [null, 800], batt: [null, 300], grid: [null, 0], soc: [null, 55], est: [1],
    peak: { pv: { w: 1500, time: '00:07' } }, split: { total: { solar: 1.5 } } }, error: null }); };
  try {
    ctx.setCurrentPlant(7);
    const [a, b] = await Promise.all([ctx.fetchDay('2026-11-29', 'r1', 0), ctx.fetchDay('2026-11-29', 'r1', 0)]);
    eq([asks.length, a === b], [1, true]);
    eq(a.points[1], { t: 5, pv: 1200, load: 800, batt: -300, grid: 0, soc: 55, est: true }); // sent + = charging, drawn - (SOLAR-821)
    eq([a.points[0].pv, a.points[0].est, ctx.dayPeak(a, 'pv'), a.split], [null, false, { t: 7, pv: 1500 }, { total: { solar: 1.5 } }]);
    eq(ctx.dayPeak({ peak: { pv: { w: 1500, time: null } } }, 'pv'), null); // a day past the minute rows: no time, no peak (SOLAR-931)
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

// a negative counter reads 0 where Power flow and the cards both read it (SOLAR-714): the server's since
// SOLAR-715 (plant-state-journey-tests.sql); the page shows today as sent
await test('today as the server sent it', async () => {
  const td = ctx.periodFigs({ state: { figures: { today: { load: 0, pv: 2, chg: 0.5, saved: -3 } } } }).today;
  eq([td.load, td.pv, td.chg, td.saved], [0, 2, 0.5, -3]);
  // 1004.96 kWh reads the same in Power flow (raw) and on the card
  eq(ctx.fmtEnergySmart(1004.96), ctx.fmtEnergySmart(1005));
});

// Where it went's rows (SOLAR-714) are the server's since SOLAR-800: scripts/day-shares-test.mjs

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
