// The plant's midnight on every device (SOLAR-769): the page's own store, loaders and charts against
// a stand-in server with its own clock, on devices whose clock, zone, sleep and replies differ. The
// same checks for each: the day, today's figures, and the graph (graph: 'empty' or 'line'; 'skeleton'
// is never right past midnight).
//   node scripts/midnight-test.mjs     exit 1 on any failure
import fs from 'node:fs';
import vm from 'node:vm';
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
async function device({ midnight, tz = 'Africa/Johannesburg', lead = 0, start = -5 * MIN, standalone = false, zone = null, firstRead = 20000, buildLag = 3000, slowDay = false, onAuth = null, quiet = false, histTo = 288, gridRuns = [[100, 100]] }) {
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
    // a sending plant's today before its first reading, and what it reads from midnight: the server's 0 (SOLAR-799)
    const wait = { pv: 0, load: 0, imp: 0, exp: 0, chg: null, dischg: null, saved: 0, independence: 100, flows: null, trend: null, waiting: true };
    const today = newDay ? (read >= at ? { pv: 0, load: 0.1, imp: 0, exp: 0, chg: 0, dischg: 0, saved: 0, independence: 100 } : wait) : { pv: 30, load: 15, imp: 1, exp: 0, chg: 2, dischg: 2, saved: 9, independence: 90 };
    return { generatedAt: new RealDate(t).toISOString(), lastTs: read / 1000, plant: { id: 900001, name: 'Test' }, config: { currency: 'ZAR', timezone: tz }, sync: net.sync || null,
      state: { at: built / 1000, day: newDay ? after : before, dayStart: (newDay ? at : at - DAY) / 1000, nextMidnight: (newDay ? at + DAY : at) / 1000, tz, status: net.status || 'live', total: 1, notReporting: 0,
        live: {}, grid: { now: 'on', kind: 'grid' }, gaps: newDay ? [] : [{ from: (at - 4 * 3600000) / 1000, to: (at - 3 * 3600000) / 1000, state: 'lost' }],
        figures: { days: net.days || [], today, turn: wait }, lastTs: read / 1000 } };
  };
  const series = () => {
    const day = ymd(t), k = day === before ? 288 : t >= at + firstRead ? Math.floor((t - at) / (5 * MIN)) + 2 : 0;
    return { date: day, ...(k ? { pv: Array(k).fill(1), load: Array(k).fill(1), peak: {} } : { approx: true }) };
  };
  globalThis.sbStub = { auth: { getSession: async () => ({ data: { session: null } }), onAuthStateChange(f) { onAuth?.(f); return { data: { subscription: { unsubscribe() {} } } }; } },
    rpc: (fn, p) => Object.assign(new Promise((res) => {
      env.asks.push(fn); (env.calls ||= []).push([fn, p]);
      const count = fn === 'api_plant_days', covered = net.covered ?? 2;
      if (count && net.stallCount) return; // never resolves, even if the transport ignores abort
      const go = () => { const b = count && net.countFail ? { data: null, error: { message: 'down', code: 'XX000' }, status: 500 } : env.net.fail ? { data: null, error: { message: 'down' }, status: 0 } : { data: fn === 'api_inverter_history' ? { inverters: (p.p_date || ymd(t)) === before ? [{ sn: 'S1', alias: 'S1', hot: { ac: 60, dc: 75 }, temp: { ac: 41, dc: null, at: 1435, hot: null }, points: Array.from({ length: 288 }, (_, i) => i < histTo ? { ac: 41, dc: null, v: 230, vmin: 229, vmax: 231, gmin: 50, gmax: 50 } : {}) }] : [] }
          : fn === 'api_grid_today' ? ((p.p_date || ymd(t)) === before ? { buckets: [{ i: 100, v: null, off: true }], offRuns: gridRuns, offMinutes: 25, asOf: t / 1000 } : { buckets: [], offRuns: [], offMinutes: 0, asOf: t / 1000 })
          : fn === 'api_me' ? { plants: [{ id: 900001, config: { currency: 'ZAR', timezone: tz } }], prefs: {} }
          : count ? { days: covered } : fn === 'api_overview' ? overview() : fn === 'api_day' ? series() : fn === 'api_notifications' ? { pinned: [] } : fn === 'api_alerts' ? { items: [] } : [], error: null };
        add(() => res(b), env.net.back ?? 20); };
      if (env.net.wait !== Infinity && !(slowDay && fn === 'api_day')) add(go, count ? net.countDelay ?? env.net.wait : env.net.wait);
    }), { url: new URL('/rest/v1/rpc/' + fn, 'https://example.test'), abortSignal(signal) {
      if (fn !== 'api_plant_days') throw new Error('unexpected abort signal on ' + fn);
      signal.addEventListener('abort', () => { net.aborts = (net.aborts || 0) + 1; }, { once: true });
      return this;
    } }) };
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
    const pv = !snap ? null : app.periodFigs(snap).today?.pv ?? null;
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
  store.setPlant(900001); store.start(); if (quiet) return Object.assign(env, { store, app }); store.request('first');
  env.store = store; env.app = app;
  await env.advance(500);
  env.graphs.clear();
  return env;
}
// A component drawn with React's hooks kept between draws: draw() returns its element, with the first
// frame after a change (before its effects) in first().
function mount(Comp, props, useLayoutEffect = () => {}) {
  const slots = []; let i = 0, dirty = false, queue = [], asked = false;
  const same = (a, b) => a && b && a.length === b.length && a.every((x, k) => Object.is(x, b[k]));
  const slot = (init) => { if (i >= slots.length) slots.push(init()); return slots[i++]; };
  const hooks = { useState: (v) => { const s = slot(() => { const o = { v: typeof v === 'function' ? v() : v }; o.set = (x) => { const n = typeof x === 'function' ? x(o.v) : x; if (!Object.is(n, o.v)) { o.v = n; dirty = true; asked = true; } }; return o; }); return [s.v, s.set]; },
    useRef: (v) => slot(() => ({ current: v })), useId: () => 'id', useCallback: (f) => f, useLayoutEffect, useSyncExternalStore: (a, get) => get(),
    useMemo: (f, d) => { const s = slot(() => ({})); if (!same(s.d, d)) Object.assign(s, { d, v: f() }); return s.v; },
    useEffect: (f, d) => { const s = slot(() => ({})); if (!same(s.d, d)) queue.push(() => { s.d = d; s.off?.(); s.off = f(); }); } };
  const pass = () => { globalThis.reactStub = hooks; try { let el; do { dirty = false; i = 0; queue = []; el = Comp(props()); } while (dirty); return el; } finally { delete globalThis.reactStub; } };
  return { asked: () => { const a = asked; asked = false; return a; }, first: pass, unmount() { slots.forEach(s => s.off?.()); }, draw() { let el, q; do { el = pass(); q = queue; queue = []; dirty = false; q.forEach(f => f()); } while (dirty); return el; } };
}
const find = (el, ok) => { if (Array.isArray(el)) { for (const x of el) { const r = find(x, ok); if (r) return r; } return null; } return !el?.props ? null : ok(el) ? el : find(el.props.children, ok); };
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
  d.lead(20 * MIN); await d.advance(15000); d.lead(0); await d.advance(2 * MIN);
  eq('a clock moved and put back: yesterday, with its figures', [d.shown().day, d.shown().pv], [d.days.before, 30]);
}
// signed out: the last plant's day goes
{
  let out = null;
  const d = await device({ midnight: JHB, onAuth: (f) => { const p = out; out = (e) => { p?.(e); f(e); }; } });
  out('SIGNED_OUT');
  eq('signed out: no day kept', d.app.plantNow.day, null);
  // the last plant gone with the account still signed in (App's cleanup): the same
  d.app.setCurrentPlant(900001, 'ZAR', 'Africa/Johannesburg'); d.app.setCurrentPlant(null);
  eq('no plant on screen: no day and no zone kept', [d.app.plantNow.day, d.app.plantNow.tz], [null, null]);
  // a grid answer asked just before midnight and worked out after it stays the day's it was asked for
  const g = await device({ midnight: JHB });
  await g.to(-10);
  const r = g.app.fetchGridToday(0); await g.advance(500);
  eq('grid-off minutes asked just before midnight are that day\'s', [(await r).day, (await r).offMinutes], ['2026-12-02', 25]);
}
// Equipment: its tiles and its two charts, at midnight, from the first frame
{
  const d = await device({ midnight: JHB }), si = globalThis.setInterval;
  globalThis.setInterval = () => 0;
  await d.to(-60000);
  const { InvertersTab, InverterHistoryChart, GridTab } = d.app;
  const tab = mount(InvertersTab, () => ({ snap: d.store.get().snap, today: d.store.get().today, refreshKey: 0 }));
  const charts = ['temp', 'ac'].map(kind => mount(InverterHistoryChart, () => ({ kind, refreshKey: 0 })));
  const eq1 = (el) => { const p = find(el, e => e.props.hist !== undefined)?.props; return p && [p.hist?.length || 0, p.gridDay?.offMinutes ?? null]; };
  const ch = (el) => [el.props.loading ? 'skeleton' : el.props.plot ? 'lines' : el.props.empty, el.props.today];
  const all = (f) => [eq1(tab[f]()), ...charts.map(c => ch(c[f]()))];
  all('draw'); await d.advance(300); all('draw'); await d.advance(300);
  eq('Equipment 1 min before: yesterday\'s', all('draw'), [[1, 25], ['lines', true], ['lines', true]]);
  await d.to(60);
  const note = 'Today’s readings arrive every 10 minutes.';
  // the tiles drawn from the props the page hands them (no hooks inside)
  const gridSub = (el) => { const e = find(el, x => x.props.hist !== undefined); return find(e.type(e.props), x => x.props.label === 'Grid')?.props.sub; };
  eq('Equipment at midnight, first frame: nothing of yesterday\'s, no skeleton', all('first'), [[0, null], [note, true], [note, true]]);
  eq('... the grid tile claims nothing before today\'s grid answers (SOLAR-973)', gridSub(tab.first()), null);
  const n0 = d.asks.length; all('draw');
  eq('... the new day is asked', ['api_inverter_history', 'api_grid_today'].map(f => d.asks.slice(n0).includes(f)), [true, true]);
  await d.advance(300);
  eq('... and answered', all('draw'), [[0, 0], [note, true], [note, true]]);
  eq('... the grid tile still says no outage while the grid is on (SOLAR-973)', gridSub(tab.draw()), 'No outage today');
  // a reading of today came (a cut may have started since), the kept answer still empty: claims nothing
  const keptDay = d.app.plantNow.lastReadDay; d.app.plantNow.lastReadDay = d.app.plantToday();
  eq('... not once today has a reading and the answer is still the empty one (SOLAR-973)', gridSub(tab.draw()), null);
  d.app.plantNow.lastReadDay = keptDay;
  // the same replies failing: still nothing of yesterday's
  const f = await device({ midnight: JHB }), t2 = mount(f.app.InvertersTab, () => ({ snap: f.store.get().snap, today: f.store.get().today, refreshKey: 0 }));
  await f.to(-60000); t2.draw(); await f.advance(300); t2.draw(); await f.advance(300);
  f.net.fail = true; await f.to(60); t2.draw(); await f.advance(5000);
  eq('Equipment, replies fail at midnight: nothing of yesterday\'s', eq1(t2.draw()), [0, null]);
  globalThis.setInterval = si;
}
// SOLAR-822: today's grid chart draws an outage after the inverters' last history slot in full,
// and the pointer reaches it; between and after the runs it stays on the last reading (history to
// 08:15, the grid off 10:00-11:45 and 12:30-12:35, the last slot 23:55-24:00)
{
  const d = await device({ midnight: JHB, histTo: 100, gridRuns: [[120, 140], [150, 150], [287, 287]] }), si = globalThis.setInterval;
  globalThis.setInterval = () => 0;
  await d.to(-60000);
  const c = mount(d.app.InverterHistoryChart, () => ({ kind: 'ac', refreshKey: 0 }));
  c.draw(); await d.advance(300); c.draw(); await d.advance(300);
  const el = c.draw(), bands = [0, 1, 2].map(k => find(el.props.plot, e => e.key === 'o' + k)?.props), svg = find(el.props.plot, e => e.props.onTouchMove);
  const u = (bands[1].x - bands[0].x) / 30, x0 = bands[0].x - 119.5 * u;   // one slot's width; slot 0's centre (a band is at least 2 px wide)
  const near = (a, b) => Math.abs(a - b) < 0.01;
  eq('grid chart: an outage after the last history slot is drawn whole, to its slot\'s end',
    [near(bands[0].width, 21 * u), near(bands[1].width, Math.max(2, u)), near(bands[2].x, x0 + 286.5 * u)], [true, true, true]);
  const span = (i) => { svg.props.onTouchMove({ touches: [{ clientX: x0 + i * u }], currentTarget: { getBoundingClientRect: () => ({ left: 0 }) } });
    const t = find(c.draw(), e => e.props.what === 'Grid' && 'span' in e.props); return t && t.props.span; };
  eq('... the pointer reaches each run; between and after them, the last reading', [span(130), span(145), span(150), span(200), span(90)],
    ['10:00–11:45', null, '12:30–12:35', null, null]);
  globalThis.setInterval = si;
}
// A centred SVG can move without a resize while the pointer is still over it.
{
  const d = await device({ midnight: JHB }), si = globalThis.setInterval;
  globalThis.setInterval = () => 0;
  for (const Chart of [d.app.InverterHistoryChart, d.app.HistoryView]) {
    const chart = mount(Chart, () => ({ kind: 'ac', refreshKey: 0, today: d.store.get().today }));
    chart.draw(); await d.advance(300); chart.draw(); await d.advance(300);
    const svg = find(chart.draw().props.plot, e => e.props.onMouseMove);
    let left = 120;
    const currentTarget = { getBoundingClientRect: () => ({ left, width: 360 }) };
    const hover = x => {
      svg.props.onMouseMove({ clientX: left + x, currentTarget });
      return find(chart.draw(), e => e.props.className === 'tip-time')?.props.children;
    };
    const initial = hover(150);
    left = 60;
    eq(Chart.name + ' keeps the same time after a same-width layout shift', [!!initial, hover(150)], [true, initial]);
    chart.unmount();
  }
  globalThis.setInterval = si;
}
// History selection must leave the power and charge colours untinted.
{
  const d = await device({ midnight: JHB });
  const layout = [], oldObserver = globalThis.ResizeObserver;
  globalThis.ResizeObserver = class { observe() {} disconnect() {} };
  const day = d.store.get().today;
  const today = { ...day, points: day.points.map(p => ({ ...p, soc: 65 })) };
  const chart = mount(d.app.HistoryView, () => ({ today, refreshKey: 0 }), f => layout.push(f));
  const first = chart.draw();
  first.props.plotRef.current = { clientWidth: 900 };
  const cleanups = layout.splice(0).map(f => f());
  const plot = () => chart.draw().props.plot;
  const event = clientX => ({ clientX, currentTarget: { getBoundingClientRect: () => ({ left: 0 }) } });
  const layers = () => {
    const order = [];
    find(plot(), ({ type, props }) => {
      if (type === 'text' && props.children === 'kW') order.push('axis');
      if (type === 'rect' && props.strokeDasharray) order.push('band');
      if (type === 'g' && props.clipPath) order.push('power');
      if (type === 'path' && props.d && props.strokeOpacity) order.push('SOC');
      if (type === 'circle' && !order.includes('hover')) order.push('hover');
      return false;
    });
    return order;
  };
  plot().props.onMouseDown(event(150));
  plot().props.onMouseMove(event(450));
  eq('History paint order during drag', layers(), ['axis', 'band', 'power', 'SOC']);
  plot().props.onMouseUp();
  plot().props.onMouseMove(event(300));
  eq('History paint order with selection and hover', layers(), ['axis', 'band', 'power', 'SOC', 'hover']);
  cleanups.forEach(f => f?.());
  globalThis.ResizeObserver = oldObserver;
  chart.unmount();
}
// loading, before the plant's zone or the server's time: a blank date, never the device's
{
  const shown = (app) => { const el = mount(app.DateBar, () => ({ pick: app.useDayPicker ? { date: '2026-12-02', todayStr: '2026-12-02', setDate() {} } : null, earliest: null, locked: true })).first(); return find(el, e => e.props.className === 'hv-dateface').props.style?.visibility !== 'hidden'; };
  const d = await device({ midnight: JHB, zone: 'Pacific/Auckland', start: -10 * MIN });
  eq('the plant\'s day known: its date shows', shown(d.app), true);
  d.app.setCurrentPlant(null);
  eq('no zone yet: blank', shown(d.app), false);
  eq('... and not the device\'s date underneath', d.app.plantToday?.(), '2026-12-02');
  d.app.setCurrentPlant(900002, 'ZAR', 'Africa/Johannesburg');
  eq('its zone and the server\'s time known: shows', shown(d.app), true);
}
// When a reading was: the server's time and the plant's zone on every screen, whatever the device says
{
  const HOUR = 3600000, si = globalThis.setInterval; globalThis.setInterval = () => 0;
  const strings = (el) => (el == null || typeof el === 'boolean' ? '' : Array.isArray(el) ? el.map(strings).join('') : typeof el === 'object' ? strings(el.props?.children) : String(el));
  // [what, device's lead, hours since the reading, as it reads]: the server's time is 23:55 on 2 Dec at the plant,
  // so 23.5 h ago is 00:25 that day; a device 1 h late (already 3 Dec) must not call it yesterday (SOLAR-874)
  for (const [name, lead, ago, want] of [['a clock 1 h late, read 23.5 h ago', -HOUR, 23.5, '00:25'],
    ['a clock 1 h early, read 24.5 h ago', HOUR, 24.5, 'yesterday 23:25'], ['a clock 1 h late, read 48 h ago', -HOUR, 48, '30 Nov, 23:55']]) {
    const d = await device({ midnight: JHB, lead, zone: 'Pacific/Auckland', start: -5 * MIN });
    const last = new RealDate(JHB - 5 * MIN - ago * HOUR), base = d.store.get().snap;
    const snap = { ...base, lastReading: last, inverters: [], state: { ...base.state, status: 'offline', inverters: {}, battery: {}, figures: { days: [], since: '2026-09-01' } } };
    const tile = (T, label) => strings(find(mount(T, () => ({ snap, today: null, refreshKey: 0 })).first(), e => e.props.label === label).props.sub);
    const body = (T, label) => { const el = mount(T, () => ({ snap, today: null, refreshKey: 0 })).first(); return el.type?.name === 'GridBody' ? tile(el.type, label) : tile(T, label); };
    eq(name + ': Solar, Home and Grid', [body(d.app.SolarTab, 'SOLAR NOW'), body(d.app.HomeTab, 'HOME NOW'), body(d.app.GridTab, 'GRID NOW')], Array(3).fill('Last reading ' + want));
    const flow = find(mount(d.app.LiveTab, () => ({ snap, today: null, refreshKey: 0, onOpenSettings() {} })).first(), e => 'silentSince' in e.props);
    eq(name + ': Live', flow.props.silentSince, want);
  }
  {
    const d = await device({ midnight: JHB, lead: 5 * MIN, zone: 'America/Los_Angeles', start: -5 * MIN }), { app } = d;
    const now = mount(() => app.useNow(15000), () => ({})).first();
    eq('the age of a reading, a clock 5 min early', app.fmtAgo(new RealDate(JHB - 6 * MIN), now), '1 min ago');
    eq('... the header\'s', app.plantStatus(d.store.get().snap, now).detail, 'Updated ' + app.fmtAgo(d.store.get().snap.lastReading, now));
    // the plant list came without a zone: the answer's own
    app.setCurrentPlant(900003); app.setCurrentPlant(900001, 'ZAR', null);
    const p = app.fetchSnapshot(); await d.advance(200); await p;
    eq('a plant list without a zone: the answer\'s', app.fmtTime(new RealDate(JHB)), '00:00');
    app.setCurrentPlant(900001, 'ZAR', null);
    eq('... kept when the list is read again', app.plantNow.tz, 'Africa/Johannesburg');
    eq('a login\'s reading, its zone not known: a dash', app.fmtAgo(new RealDate(JHB - 40 * HOUR), JHB, null), '—');
    app.setCurrentPlant(900002, 'ZAR', null);
    eq('no zone at all: a dash, not the device\'s time', [app.fmtTime(new RealDate(JHB)), app.readAgo(JHB - 40 * HOUR, JHB), app.fmtPlantTime(new RealDate(JHB), 'Not/AZone')], ['—', '—', '—']);
    eq('... and no hour', String(app.plantHour(undefined, new RealDate(JHB))), 'NaN');
    eq('a zone the browser can\'t read: a dash, not "yesterday —" (SOLAR-874)', app.readAgo(JHB - 30 * HOUR, JHB, 'Not/AZone'), '—');
    // another plant's reading in the plant menu, at that plant
    app.setCurrentPlant(900001, 'ZAR', 'Africa/Johannesburg');
    d.store.edit({ states: { at: JHB, 7: { id: 7, state: { status: 'delayed', tz: 'Australia/Perth', lastTs: (JHB - 20 * MIN) / 1000, total: 1 } } } });
    eq('another plant in the menu: its own zone', strings(mount(() => app.StatusPill({ id: 7 }), () => ({})).first()).endsWith('05:40'), true);
    // the header is up before the server's time is known: its first answer, not its next tick, puts the age right
    const g = await device({ midnight: JHB, lead: HOUR, start: -5 * MIN, quiet: true }), clock = mount(() => g.app.useNow(15000), () => ({}));
    const early = clock.first(); g.app.serverClock?.heard(JHB - 5 * MIN, JHB - 5 * MIN + HOUR, JHB - 5 * MIN + HOUR);
    eq('an age on screen before the server\'s time', [(early - JHB) / MIN, (clock.first() - JHB) / MIN], [55, -5]);
  }
  // the page shown with no network
  for (const [name, kept, want] of [['a clock 1 h early', { t: JHB - 35.5 * HOUR, tz: 'Africa/Johannesburg', lead: -HOUR }, 'Last reading 12:30'], ['a clock 1 h late', { t: JHB - 36.5 * HOUR, tz: 'Africa/Johannesburg', lead: HOUR }, 'Last reading 1 Dec, 11:30'], ['no zone kept', { t: JHB - HOUR, tz: null, lead: 0 }, ''], ['kept before the server\'s time was', { t: JHB - HOUR, tz: 'Africa/Johannesburg' }, ''], ['a bad zone', { t: JHB - HOUR, tz: 'X/Y', lead: 0 }, '']]) {
    const el = { textContent: '', addEventListener() {} };
    class D extends RealDate { static now() { return JHB - (kept.lead || 0); } }
    vm.runInNewContext(fs.readFileSync(new URL('../public/offline.js', import.meta.url), 'utf8'), { Date: D, JSON, localStorage: { getItem: () => JSON.stringify(kept) }, document: { getElementById: () => el }, addEventListener() {}, location: {} });
    eq('offline page, ' + name, el.textContent, want);
  }
  // Your data: the picked plant's last week, blank until its day is known
  {
    const d = await device({ midnight: JHB, zone: 'America/Los_Angeles', lead: 5 * MIN, start: -5 * MIN }), { app } = d;
    const plants = [{ id: 900001, name: 'A', tz: 'Africa/Johannesburg' }, { id: 7, name: 'B', tz: 'Australia/Perth' }];
    let ready = false;
    const ui = mount(app.DownloadSection, () => ({ plants, plantId: 900001, ready }));
    // Custom shows From and To (SOLAR-950); a field is { label, DayField } in its own box
    find(ui.first(), e => e.props.id === 'dl-range' && e.props.onPick).props.onPick('custom');
    const read = (el) => ['dl-from', 'dl-to'].map(id => { const f = find(el, e => e.props.id === id && 'todayStr' in e.props).props; return f.blank ? 'blank' : f.value; });
    eq('Your data while loading: blank', read(ui.first()), ['blank', 'blank']);
    ready = true;
    eq('Your data: the last week at the plant on screen', read(ui.first()), ['2026-11-26', '2026-12-02']);
    find(ui.first(), e => e.props.id === 'dl-plant' && e.props.onPick).props.onPick(7);
    eq('... at the picked plant, already tomorrow there', read(ui.first()), ['2026-11-27', '2026-12-03']);
    find(ui.first(), e => e.props.busyText).props.onClick(); await d.advance(200);
    eq('... and that is what is asked', d.calls.find(c => c[0] === 'api_export')?.[1], { p_from: '2026-11-27', p_to: '2026-12-03', p_plant: 7 });
  }
  // ... its week moves on at its own midnight, on the page's own timer
  {
    const ticks = []; globalThis.setInterval = (f) => ticks.push(f);
    const PERTH = JHB - 6 * HOUR, d = await device({ midnight: JHB, lead: -20 * MIN, start: -6 * HOUR - 2 * MIN });
    const ui = mount(d.app.DownloadSection, () => ({ plants: [{ id: 900001, name: 'A', tz: 'Africa/Johannesburg' }, { id: 7, name: 'B', tz: 'Australia/Perth' }], plantId: 900001, ready: true }));
    const to = (el) => find(el, e => e.props.id === 'dl-to' && 'todayStr' in e.props).props.value;
    ui.draw(); find(ui.first(), e => e.props.id === 'dl-range' && e.props.onPick).props.onPick('custom');
    find(ui.first(), e => e.props.id === 'dl-plant' && e.props.onPick).props.onPick(7);
    const a = to(ui.draw()); await d.advance(3 * MIN); ticks.forEach(f => f());
    eq('Your data over the picked plant\'s midnight', [a, to(ui.draw())], ['2026-12-02', '2026-12-03']);
    globalThis.setInterval = () => 0;
  }
  // the app closing for Setup: no plant's day is left
  {
    const d = await device({ midnight: JHB });
    const app = mount(d.app.App, () => ({ links: { accounts: [{ status: 'ok', plants: [{ plant_id: 900001 }] }], refresh() {} } }));
    app.first(); const before = d.app.plantNow.day;
    app.draw(); d.store.request('first'); await d.advance(1); app.unmount(); await d.advance(1000); // with its answers on the way
    eq('the app closed for Setup: the plant\'s day goes', [before, d.app.plantNow.day, d.app.plantNow.tz, globalThis.CURRENT_PLANT], ['2026-12-02', null, null, null]);
  }
  globalThis.setInterval = si;
}
// refreshes failing the same way past midnight: the App's cards drop the turn's 0 once its 7 minutes are up (SOLAR-854)
{
  const d = await device({ midnight: JHB });
  const ui = mount(d.app.App, () => ({ links: { accounts: [{ status: 'ok', plants: [{ plant_id: 900001 }] }], refresh() {} } }));
  const pv = () => { const el = ui.draw(), s = find([el, el?.props?.head], e => e.props.snap?.state)?.props.snap; return s ? d.app.periodFigs(s).today?.pv ?? null : 'none'; };
  ui.draw(); await d.to(-1000); Object.assign(d.net, { fail: true, wait: 40 });
  await d.to(600); const at = pv();
  await d.to(6 * MIN); const six = pv();
  await d.to(9 * MIN);
  eq('refreshes failing past midnight: the App shows 0, still at 6 min, none past 7', [at, six, pv()], [0, 0, null]);
  ui.unmount();
}
// ... and with the device clock put back 2 min at 6 min: none once its own clock is past the 7 min
{
  const d = await device({ midnight: JHB });
  const ui = mount(d.app.App, () => ({ links: { accounts: [{ status: 'ok', plants: [{ plant_id: 900001 }] }], refresh() {} } }));
  const pv = () => { const el = ui.draw(), s = find([el, el?.props?.head], e => e.props.snap?.state)?.props.snap; return s ? d.app.periodFigs(s).today?.pv ?? null : 'none'; };
  ui.draw(); await d.to(-1000); Object.assign(d.net, { fail: true, wait: 40 });
  await d.to(600); pv(); await d.to(6 * MIN); d.lead(-2 * MIN);
  await d.to(8.5 * MIN); const early = pv();
  await d.to(10 * MIN);
  eq('a clock put back 2 min past midnight: 0 until its own 7 min, then none', [early, pv()], [0, null]);
  // put back again over midnight after the end: the same turn, its 0 and its end once more
  d.lead(-10.5 * MIN); await d.to(10.5 * MIN); const back = pv();
  await d.to(12 * MIN); const again = pv(); await d.to(20 * MIN);
  eq('... put back over midnight after the end: yesterday, 0, then none again', [back, again, pv()], [30, 0, null]);
  ui.unmount();
}
// yesterday's holes do not draw on the new day's empty graph
{
  const d = await device({ midnight: JHB });
  await d.to(600);
  eq('yesterday\'s holes stay with their day', d.app.plantNow.gaps.length > 0 && d.app.plantNow.gapDay !== d.shown().day, true);
}
// SOLAR-971: back from another app with the answer slow, the header draws at once (held at going away) and again
// when the hold ends, not only when the answer lands
{
  const si = globalThis.setInterval; let every = null; globalThis.setInterval = (f) => { every = f; return 0; };
  const d = await device({ midnight: JHB, start: -30 * MIN }), { app } = d;
  const ui = mount(() => app.useNow(15000), () => ({}));
  ui.draw(); ui.asked();
  d.hide(); await d.advance(4 * MIN);
  d.net.wait = 10000; d.show(); await d.advance(400);
  eq('back with a slow answer: the header draws at once', ui.asked(), true);
  eq('... held at going away', Date.now() - ui.draw() > 3 * MIN, true);
  await d.advance(3000);
  eq('... and again when the hold ends, the answer still on its way', ui.asked(), true);
  eq('... the time moved on', Date.now() - ui.draw() < MIN, true);
  // the 15 s tick lands 2.5 s into the hold: the hold still ends on time, not 3 s after that tick
  d.hide(); await d.advance(4 * MIN); d.show(); await d.advance(400); ui.draw(); ui.asked();
  await d.advance(2100); every(); ui.draw(); ui.asked();
  await d.advance(600);
  eq('a tick during the hold: it still ends on time', [ui.asked(), Date.now() - ui.draw() < MIN], [true, true]);
  d.net.wait = 40; ui.unmount(); globalThis.setInterval = si;
}
// SOLAR-1008: the first answer may be quiet. Counts on overview include a placeholder for today.
{
  const d = await device({ midnight: JHB, quiet: true });
  let refreshes = 0;
  const ui = mount(d.app.App, () => ({ links: { accounts: [{ status: 'ok', plants: [{ plant_id: 900001 }] }], refresh() { refreshes++; } } }));
  const days = () => d.asks.filter(name => name === 'api_plant_days').length;
  ui.draw();
  d.net.status = 'offline';
  d.net.days = [['2026-11-29'], ['2026-11-30'], ['2026-12-01'], ['2026-12-02']];
  d.net.covered = 1;
  d.net.sync = { fetching: false, days: 2 };
  const update = async () => { d.store.request('first'); await d.advance(500); ui.draw(); await d.advance(100); ui.draw(); };
  const count = () => [days(), d.app.plantNow.days];
  await update();
  eq('quiet first answer skips redundant login refresh', refreshes, 0);
  eq('three vendor totals and today can mean one covered day', count(), [1, 1]);
  d.net.status = 'live';
  d.net.covered = 2;
  await update();
  eq('first recovery refreshes logins once', refreshes, 1);
  eq('thin snapshots cannot storm the count RPC', count(), [1, 1]);
  await d.advance(MIN); await update();
  eq('coverage grows outside imports with unchanged sync.days', count(), [2, 2]);
  d.net.covered = 3;
  await d.advance(MIN); await update();
  eq('third covered day ends thin-count refresh', count(), [3, 3]);
  await d.advance(MIN); await update();
  eq('established plant stays quiet', count(), [3, 3]);

  d.net.sync = { fetching: true, days: 2 };
  d.net.covered = 4;
  await update();
  eq('import starts at the same day count: fetch immediately', count(), [4, 4]);
  await update();
  eq('unchanged import and live status stay quiet', [days(), refreshes], [4, 1]);
  d.net.sync = { fetching: true, days: 3 };
  d.net.covered = 5;
  d.net.countDelay = 3000;
  await update(); await update();
  eq('one in-flight count per import step', days(), 5);
  d.net.sync = { fetching: false, days: 3 };
  d.net.countDelay = 40;
  d.net.covered = 6;
  await update(); await d.advance(3500); ui.draw();
  eq('a late import reply cannot overwrite the finished count', count(), [6, 6]);
  d.net.sync = { fetching: true, days: 3 };
  d.net.countFail = true;
  await update(); await update();
  eq('failed request cannot start a retry storm', days(), 7);
  d.net.countFail = false;
  d.net.covered = 7;
  await d.advance(MIN); await update();
  eq('failed count recovers on a later snapshot', count(), [8, 7]);
  d.net.sync = { fetching: true, days: 4 };
  d.net.countDelay = 3000;
  d.net.covered = 8;
  await update();
  d.app.setCurrentPlant(900002, 'ZAR', 'Africa/Johannesburg');
  d.store.setPlant(900002);
  ui.draw();
  d.net.countDelay = 40;
  d.net.covered = 1;
  await update(); await d.advance(3500); ui.draw();
  eq('late count cannot overwrite another plant at the same import step', count(), [10, 1]);
  ui.unmount();
}
// Exercise the RPC builder, error reporting and signed-in session check together.
{
  const d = await device({ midnight: JHB, quiet: true, onAuth: f => f('SIGNED_IN', {}) });
  const reports = [];
  let checks = 0;
  globalThis.reportServerError = (name, error, status) => reports.push([name, error.code, status]);
  globalThis.sbStub.auth.getSession = async () => { checks++; return { data: { session: {} } }; };
  globalThis.sbStub.auth.getUser = async () => ({ error: null });
  d.net.countFail = true;
  const read = controller => d.app.fetchPlantDays(controller.signal).catch(e => e.name);
  const failure = read(new AbortController());
  await d.advance(100);
  eq('coverage failure retains the builder fingerprint and checks session', [await failure, reports, checks],
    ['Error', [['rpc/api_plant_days', 'XX000', 500]], 1]);
  reports.length = checks = 0;
  const controller = new AbortController();
  const aborted = read(controller);
  controller.abort();
  await d.advance(100);
  eq('intentional coverage abort skips reporting and session checks', [await aborted, reports, checks], ['AbortError', [], 0]);
}
// SOLAR-1008: only the coverage fetch hangs. Healthy snapshots must eventually recover the count.
{
  const d = await device({ midnight: JHB, quiet: true });
  const ui = mount(d.app.App, () => ({ links: { accounts: [{ status: 'ok', plants: [{ plant_id: 900001 }] }], refresh() {} } }));
  const calls = name => d.asks.filter(fn => fn === name).length;
  const update = async () => { d.store.request('first'); await d.advance(500); ui.draw(); await d.advance(100); ui.draw(); };
  d.net.stallCount = true;
  ui.draw(); await update();
  const first = calls('api_overview');
  await d.advance(14000); await update();
  eq('coverage deadline has not fired early', [calls('api_plant_days'), d.net.aborts || 0], [1, 0]);
  await d.advance(1000); await update();
  eq('stalled count aborted while fresh overviews continue', [d.net.aborts, calls('api_overview') > first, !!d.store.get().snap], [1, true, true]);
  d.net.stallCount = false;
  d.net.covered = 4;
  await d.advance(40000); await update();
  eq('no retry before the original minute ends', calls('api_plant_days'), 1);
  await d.advance(4000); await update();
  eq('next healthy snapshot recovers the count', [calls('api_plant_days'), d.app.plantNow.days], [2, 4]);
  await d.advance(20000);
  eq('successful count clears its deadline', d.net.aborts, 1);
  d.net.sync = { fetching: true, days: 0 };
  d.net.stallCount = true;
  await update(); ui.unmount();
  eq('unmount aborts the outstanding count immediately', d.net.aborts, 2);
}
// A running animation must snap on the media change without waiting for another reading.
{
  const { app } = await device({ midnight: JHB });
  const old = [globalThis.matchMedia, globalThis.getComputedStyle, globalThis.requestAnimationFrame, globalThis.cancelAnimationFrame];
  const listeners = new Set(), frames = new Set();
  const media = { matches: false, addEventListener: (_, f) => listeners.add(f), removeEventListener: (_, f) => listeners.delete(f) };
  globalThis.matchMedia = () => media;
  globalThis.getComputedStyle = () => ({ getPropertyValue: () => media.matches ? '0ms' : '300ms' });
  globalThis.requestAnimationFrame = f => { frames.add(f); return f; };
  globalThis.cancelAnimationFrame = f => frames.delete(f);
  let target = [1];
  const ui = mount(() => app.useGlide(target, 'day'), () => ({}));
  ui.draw(); target = [9]; ui.draw(); ui.asked();
  eq('glide started', frames.size, 1);
  media.matches = true;
  for (const f of [...listeners]) f(media);
  eq('reduce motion cancels the active frame and requests a snap', [frames.size, ui.asked(), ui.draw()], [0, true, [9]]);
  media.matches = false;
  for (const f of [...listeners]) f(media);
  eq('motion restored without reverting to a stale value', ui.draw(), [9]);
  ui.unmount();
  [globalThis.matchMedia, globalThis.getComputedStyle, globalThis.requestAnimationFrame, globalThis.cancelAnimationFrame] = old;
}
globalThis.Date = RealDate; globalThis.setTimeout = realSetTimeout; globalThis.clearTimeout = realClear;
await closeApp();
console.log(`${n} midnight checks, ${failed} failed`);
process.exit(failed ? 1 : 0);
