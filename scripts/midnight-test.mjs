// The plant's midnight on every device (SOLAR-769): the page's own store, loaders and charts against
// a stand-in server with its own clock, on devices whose clock, zone, sleep and replies differ. The
// same checks for each: the day, today's figures, and the graph (graph: 'empty' or 'line'; 'skeleton'
// is never right past midnight).
//   node scripts/midnight-test.mjs     exit 1 on any failure
import fs from 'node:fs';
import { browser, closeApp, loadApp } from './app-modules.mjs';

// plant-day.mjs when there is one, so the checks run (and fail) on the code before it
const FILES = ['auth.jsx', 'link.jsx', 'data.jsx', 'components.jsx', 'app.jsx', 'flow.jsx', 'chart.jsx', 'tabs.jsx', ...(fs.existsSync(new URL('../public/plant-day.mjs', import.meta.url)) ? ['plant-day.mjs'] : [])];
const MIN = 60000, DAY = 86400000, RealDate = Date, realSetTimeout = setTimeout, realClear = clearTimeout;
const flush = () => new Promise(r => setImmediate(r));
let failed = 0, n = 0;
const eq = (name, got, want) => {
  n++;
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) failed++;
  console.log((ok ? 'ok   ' : 'FAIL ') + name + (ok ? '' : ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want)));
};

// One device: the true (server's) time t, the device clock's lead, its zone, the plant's zone.
// mono: the timers' clock, which stands still while the device sleeps.
async function device({ midnight, tz = 'Africa/Johannesburg', lead = 0, start = -5 * MIN, standalone = false, zone = null, firstRead = 20000, buildLag = 3000, slowDay = false, onAuth = null }) {
  let t = midnight + start, mono = 0, id = 0, hidden = false, net = { wait: 40, fail: false };
  const timers = new Map(), listeners = {};
  const env = { asks: [], net };
  class FakeDate extends RealDate {
    constructor(...a) { if (a.length) super(...a); else super(t + lead); }
    static now() { return t + lead; }
  }
  if (zone) process.env.TZ = zone; else delete process.env.TZ;
  browser({ matchMedia: (q) => ({ matches: standalone && /standalone/.test(q), addEventListener() {}, removeEventListener() {} }),
    document: new Proxy(function () {}, { get: (o, k) => (k === 'visibilityState' ? (hidden ? 'hidden' : 'visible') : k === 'hidden' ? hidden
      : k === 'addEventListener' ? (ev, f) => { (listeners[ev] ||= []).push(f); } : k === 'removeEventListener' ? () => {} : k === Symbol.toPrimitive ? () => '' : () => null) }) });
  const ymd = (ms) => new Intl.DateTimeFormat('en-CA', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit' }).format(new RealDate(ms));
  const at = midnight, before = ymd(at - 1), after = ymd(at);
  // the plant's answer as the server has it: built each minute, the new day's a few seconds past midnight
  const overview = () => {
    const built = t < at + buildLag ? at - MIN : t, newDay = built >= at;
    const read = t >= at + firstRead ? Math.floor(t / MIN) * MIN : Math.min(at - MIN, Math.floor(t / MIN) * MIN);
    const today = newDay ? (read >= at ? { pv: 0, load: 0.1, imp: 0, exp: 0, chg: 0, dischg: 0, saved: 0, independence: 100 } : null) : { pv: 30, load: 15, imp: 1, exp: 0, chg: 2, dischg: 2, saved: 9, independence: 90 };
    return { generatedAt: new RealDate(t).toISOString(), lastTs: read / 1000, plant: { id: 900001, name: 'Test' }, config: { currency: 'ZAR', timezone: tz }, sync: null,
      state: { at: built / 1000, day: newDay ? after : before, dayStart: (newDay ? at : at - DAY) / 1000, nextMidnight: (newDay ? at + DAY : at) / 1000, tz, status: 'live', total: 1, notReporting: 0,
        today, live: {}, grid: { now: 'on', kind: 'grid' }, gaps: newDay ? [] : [{ from: (at - 4 * 3600000) / 1000, to: (at - 3 * 3600000) / 1000, state: 'lost' }],
        figures: { days: [] }, lastTs: read / 1000 } };
  };
  const series = () => {
    const day = ymd(t), k = day === before ? 288 : t >= at + firstRead ? Math.floor((t - at) / (5 * MIN)) + 2 : 0;
    return { date: day, ...(k ? { pv: Array(k).fill(1), load: Array(k).fill(1), peak: {} } : { approx: true }) };
  };
  globalThis.sbStub = { auth: { onAuthStateChange(f) { onAuth?.(f); return { data: { subscription: { unsubscribe() {} } } }; } },
    rpc: (fn) => new Promise((res) => {
      env.asks.push(fn);
      const go = () => { const b = env.net.fail ? { data: null, error: { message: 'down' }, status: 0 } : { data: fn === 'api_overview' ? overview() : fn === 'api_day' ? series() : fn === 'api_notifications' ? { pinned: [] } : fn === 'api_alerts' ? { items: [] } : [], error: null };
        add(() => res(b), env.net.back ?? 20); };
      if (env.net.wait !== Infinity && !(slowDay && fn === 'api_day')) add(go, env.net.wait);
    }) };
  const add = (f, ms) => { timers.set(++id, { f, at: mono + Math.max(0, ms || 0) }); return id; };
  globalThis.Date = FakeDate; globalThis.setTimeout = add; globalThis.clearTimeout = (x) => timers.delete(x);
  const real = async (f) => { globalThis.setTimeout = realSetTimeout; globalThis.clearTimeout = realClear; globalThis.Date = RealDate; try { return await f(); } finally { globalThis.Date = FakeDate; globalThis.setTimeout = add; globalThis.clearTimeout = (x) => timers.delete(x); } };
  const app = await real(() => loadApp({ fresh: true, files: FILES }));
  const store = app.plantStore;
  env.graphs = new Set();
  // what the page shows now
  env.shown = () => {
    const s = store.get(), day = app.plantToday ? app.plantToday() : app.plantNow.day, today = app.dayFor(s.today, day);
    const snap = s.snap && (s.turned && s.snap.state.nextMidnight === s.turned ? app.dayTurned(s.snap) : s.snap);
    const pv = !snap ? null : snap.aggregate.pvToday ?? ((app.serverClock || Date).now() < app.todayZeroUntil(snap) ? 0 : null);
    return { day, pv, graph: !s.snap ? 'page skeleton' : !today ? 'skeleton' : app.realPoints(today) > 1 ? 'line' : 'empty' };
  };
  store.subscribe(() => { if (t >= at) env.graphs.add(env.shown().graph); });
  env.advance = async (ms) => {
    const end = mono + ms;
    for (;;) {
      await flush(); await flush();
      const next = [...timers.entries()].sort((a, b) => a[1].at - b[1].at || a[0] - b[0])[0];
      if (!next || next[1].at > end) break;
      timers.delete(next[0]); const d = Math.max(0, next[1].at - mono); mono += d; t += d; next[1].f();
      await flush();
      if (t >= at && env.shown().day) env.graphs.add(env.shown().graph);
    }
    t += end - mono; mono = end; await flush();
  };
  env.to = (ms) => env.advance(midnight + ms - t);
  env.sleep = (ms) => { t += ms; };
  env.hide = () => { hidden = true; listeners.visibilitychange?.forEach(f => f()); };
  env.show = () => { hidden = false; listeners.visibilitychange?.forEach(f => f()); };
  env.lead = (ms) => { lead = ms; };
  env.days = { before, after };
  app.setCurrentPlant(900001, 'ZAR', tz);
  store.setPlant(900001); store.start(); store.request('first');
  env.store = store; env.app = app;
  await env.advance(500);
  env.graphs.clear();
  return env;
}
const JHB = RealDate.UTC(2026, 11, 2, 22), plain = { day: '2026-12-03', pv: 0, graph: 'empty' };
// 23:59:50 yesterday; from 00:00:00.5 the new day, 0 and the empty graph; by 00:02 the first reading and its line
async function over(name, opts = {}, { day = '2026-12-03' } = {}) {
  const d = await device({ midnight: JHB, ...opts });
  await d.to(-3000);
  eq(name + ': 3 s before, yesterday', d.shown(), { day: d.days.before, pv: 30, graph: 'line' });
  await d.to(600);
  eq(name + ': at midnight, the empty day and 0', d.shown(), { ...plain, day });
  await d.to(150000);
  eq(name + ': after the first reading, its line', [d.shown().day, d.shown().pv, d.shown().graph], [day, 0, 'line']);
  eq(name + ': never a skeleton', [...d.graphs].includes('skeleton'), false);
  return d;
}
await over('clock right');
await over('clock 5 min late', { lead: -5 * MIN });
await over('clock 5 min early', { lead: 5 * MIN });
await over('clock 50 s late', { lead: -50000 });
await over('another time zone', { zone: 'Pacific/Auckland' });
await over('another time zone, clock 5 min late', { zone: 'America/Los_Angeles', lead: -5 * MIN });
await over('Home Screen app', { standalone: true });
await over('Home Screen app, clock 5 min early', { standalone: true, lead: 5 * MIN });
await over('a plant in Perth', { midnight: RealDate.UTC(2026, 11, 2, 16), tz: 'Australia/Perth' });
await over('a plant in Sydney, its clock put back 3 h later, device 5 min late', { midnight: RealDate.UTC(2027, 3, 3, 13), tz: 'Australia/Sydney', lead: -5 * MIN }, { day: '2027-04-04' });
// the first answers were slow (a tablet waking): the server's time is still right
{
  const d = await device({ midnight: JHB, lead: 5 * MIN, start: -2 * MIN });
  d.net.wait = 8000; await d.to(-70000); d.net.wait = 40; await d.to(-100);
  eq('slow replies before midnight: not early', d.shown().day, d.days.before);
  await d.to(600);
  eq('slow replies before midnight: on time', d.shown(), plain);
}
// the page in the background over midnight
{
  const d = await device({ midnight: JHB, lead: -5 * MIN });
  d.hide(); await d.to(30 * 1000); d.show(); await d.advance(1);
  await d.advance(320);
  eq('background over midnight: back, the new day', d.shown(), plain);
  await d.advance(3 * MIN);
  eq('background over midnight: then the line, never a skeleton', [d.shown().graph, d.graphs.has('skeleton')], ['line', false]);
}
// asleep over midnight and woken; nothing told the page it was away (a lid with the page on screen)
for (const event of [true, false]) {
  const d = await device({ midnight: JHB });
  await d.to(-60000); if (event) d.hide();
  d.sleep(60000 + 8 * 3600000); d.net.wait = Infinity;       // wakes at 08:00 with no network
  if (event) d.show();
  await d.advance(event ? 400 : 10100);
  eq('asleep over midnight' + (event ? '' : ', no word of it') + ': woken, the new day at once', [d.shown().day, d.shown().graph], ['2026-12-03', 'empty']);
  eq('... yesterday\'s figure is gone', d.shown().pv === 30, false);
}
// ... and over two midnights
{
  const d = await device({ midnight: JHB });
  await d.to(-60000); d.hide(); d.sleep(60000 + DAY + 3600000); d.net.wait = Infinity; d.show(); await d.advance(400);
  eq('asleep over two midnights: the day it is', d.shown().day, '2026-12-04');
}
// first load just after midnight: the server's answer still yesterday's, then with no reading yet
for (const [name, start, lead] of [['answer still yesterday\'s', 1000, 0], ['no reading yet', 6000, 0], ['clock 5 min late', 1000, -5 * MIN], ['clock 5 min early', 6000, 5 * MIN]]) {
  const d = await device({ midnight: JHB, start, lead });
  eq('first load after midnight, ' + name, d.shown(), plain);
}
// ... and the graph does not wait for a slow day answer
{
  const d = await device({ midnight: JHB, start: 6000, slowDay: true });
  eq('first load after midnight, the day answer slow: the empty graph, no skeleton', d.shown(), plain);
}
// slow or failed replies at midnight: the day still turns
for (const lead of [0, -5 * MIN]) for (const [name, net] of [['hang', { wait: Infinity }], ['fail', { fail: true, wait: 40 }], ['take 9 s', { wait: 9000 }]]) {
  const d = await device({ midnight: JHB, lead });
  await d.to(-1000); Object.assign(d.net, net); await d.to(600);
  eq(`replies ${name} at midnight${lead ? ', clock 5 min late' : ''}`, d.shown(), plain);
  await d.to(100000);
  eq('... never a skeleton after', d.graphs.has('skeleton'), false);
}
// a clock put right while the page is open: the next answer is followed
{
  const d = await device({ midnight: JHB, lead: 5 * MIN });
  await d.to(-3 * MIN); d.lead(0); await d.to(-5000); await d.to(600);
  eq('a clock put right before midnight', d.shown(), plain);
}
// no server time known yet: nothing is shown as a day of the device's
{
  const d = await device({ midnight: JHB, lead: 5 * MIN, start: -4 * MIN });
  d.app.setCurrentPlant(900002, 'ZAR', 'Africa/Johannesburg');
  eq('a plant with no answer yet: its date at the server\'s time', d.app.plantToday?.(), d.days.before);
  eq('... and no day of its own', d.app.plantNow.day, null);
}
{
  // a slow answer's own bounds: late by at most the reply's way back, never early; a better one mends it
  const mod = await import('../public/plant-day.mjs').catch(() => ({})), sc = mod.createServerClock?.(() => 0);
  sc?.heard(1000, 0, 9000); eq('a first answer 9 s on its way back: not early', sc?.now(), -8000);
  sc?.heard(1000, 0, 100); eq('... the next answer mends it', sc?.now(), 900);
  sc?.heard(3000, 0, 9000); eq('... a slow one later leaves it', sc?.now(), 900);
  eq('a 25 hour day', [mod.plantDay?.({ day: '2027-04-04', nextMidnight: RealDate.UTC(2027, 3, 4, 14) / 1000, tz: 'Australia/Sydney' }, RealDate.UTC(2027, 3, 4, 13, 59)),
    mod.plantDay?.({ day: '2027-04-04', nextMidnight: RealDate.UTC(2027, 3, 4, 14) / 1000, tz: 'Australia/Sydney' }, RealDate.UTC(2027, 3, 4, 14))], ['2027-04-04', '2027-04-05']);
  const { createServerClock, plantDay } = await import('../public/plant-day.mjs').catch(() => ({}));
  const c = createServerClock?.(() => 5000);
  eq('no server time yet: the device\'s', c?.now(), 5000);
  c?.heard(NaN, 1, 2);
  eq('an answer without a time changes nothing', c?.now(), 5000);
  eq('no answer: no day', plantDay?.(null, 5000), null);
  eq('no time zone in the answer: the next day', plantDay?.({ day: '2026-12-31', nextMidnight: 100 }, 100000), '2027-01-01');
}
// a clock moved forward just before midnight and put back: yesterday again until its midnight, with its figures
{
  const d = await device({ midnight: JHB, start: -10 * MIN });
  d.lead(20 * MIN); await d.advance(100); d.lead(0); await d.advance(2 * MIN);
  eq('a clock moved and put back: yesterday, with its figures', [d.shown().day, d.shown().pv], [d.days.before, 30]);
}
// signed out: the last plant's day goes
{
  let out = null;
  const d = await device({ midnight: JHB, onAuth: (f) => { const p = out; out = (e) => { p?.(e); f(e); }; } });
  out('SIGNED_OUT');
  eq('signed out: no day kept', d.app.plantNow.day, null);
}
// yesterday's holes do not draw on the new day's empty graph
{
  const d = await device({ midnight: JHB });
  await d.to(600);
  eq('yesterday\'s holes stay with their day', d.app.plantNow.gaps.length > 0 && d.app.plantNow.gapDay !== d.shown().day, true);
}
globalThis.Date = RealDate; globalThis.setTimeout = realSetTimeout; globalThis.clearTimeout = realClear;
await closeApp();
console.log(`${n} midnight checks, ${failed} failed`);
process.exit(failed ? 1 : 0);
