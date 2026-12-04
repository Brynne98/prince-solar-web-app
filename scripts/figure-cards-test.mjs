// SOLAR-715 card walk: every card that shows an energy figure reads it from the one server answer,
// so the same figure reads the same on every card, today and a past day. Run on the client's own
// Where it went code (tabs.jsx dayShares) with flows as the server sends them (capped at the
// shown totals by plants.day_split), and the kWh text the screens and emails share.
//   node scripts/figure-cards-test.mjs        exit 1 on any failure
import { browser, loadApp } from './app-modules.mjs';

browser();
const { dayShares, dayTurned, withInverters, fmtGridPower, fmtGridPowerParts, gridWord, fmtKwh, fmtEnergyParts, fmtRandSmart, GridTab, HistoryView, HomeTab, LiveTab, MiniStat, plantNow, SolarTab, todayZeroUntil, useRedrawAt } = await loadApp();
let bad = 0, n = 0;
const eq = (name, got, want) => {
  n++;
  if (JSON.stringify(got) === JSON.stringify(want)) return;
  bad++; console.error('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};
const row = (card, name) => (card.find(r => r[0] === name) || [])[1];

// today (answer.today) and a past day (a day row), as the server sends them
const days = {
  today: { totals: { pv: 21.3456, load: 18.2, imp: 2.04, exp: 1.1, chg: 7.25, dischg: 5.9 },
           flows: { pvHome: 11.2, pvBatt: 7.2, pvGrid: 0.9, battHome: 5.1, battGrid: 0.2, gridHome: 1.9, gridBatt: 0.05 } },
  past: { totals: { pv: 1234.5, load: 999.96, imp: 40.04, exp: 12.3, chg: 300.2, dischg: 280.4 },
          flows: { pvHome: 700.04, pvBatt: 290.1, pvGrid: 11.9, battHome: 260.3, battGrid: 0.4, gridHome: 30.1, gridBatt: 9.9 } },
};
for (const [day, { totals, flows }] of Object.entries(days)) {
  const s = dayShares(flows, totals, { batt: true, grid: true });
  // one flow, one figure, on every card that shows it
  eq(day + ' solar to the home: Solar = Home', row(s.solar, 'Home'), row(s.home, 'Solar'));
  eq(day + ' battery to the home: Home', row(s.home, 'Battery') > 0, true);
  eq(day + ' grid to the home: Home = Grid', row(s.home, 'Grid'), row(s.grid, 'Home'));
  eq(day + ' solar to the grid: Solar = Sent out', row(s.solar, 'Grid'), row(s.out, 'Solar'));
  // each card's rows add up to its total, the total as the tiles show it
  for (const [card, key] of [['solar', 'pv'], ['home', 'load'], ['grid', 'imp'], ['out', 'exp']]) {
    const sum = Math.round(s[card].reduce((a, r) => a + r[1], 0) * 100) / 100;
    eq(`${day} ${card}: rows add up to the total`, fmtKwh(sum), fmtKwh(totals[key]));
    eq(`${day} ${card}: the total as the tile`, fmtEnergyParts(s.total[card]), fmtEnergyParts(totals[key]));
  }
}
// kWh as shown: the screens' text is figures.ts energyParts, the emails' too (its own Deno test)
for (const [v, want] of [[0, ['0.0', 'kWh']], [0.04, ['0.0', 'kWh']], [0.05, ['0.1', 'kWh']], [123.45, ['123.5', 'kWh']],
                         [999.94, ['999.9', 'kWh']], [999.96, ['1.00', 'MWh']], [4970.4, ['4.97', 'MWh']], [null, ['—', '']]]) {
  eq('kWh text ' + v, fmtEnergyParts(v), want);
}
// SOLAR-753: today reads 0 while a sending plant waits for its new day's first reading (no badge,
// independence a dash), and the week to lifetime keep last night's figures until the new answer.
// The tabs drawn with their hooks stubbed; each card's props are what it shows.
{
  const MID = 1796248800 * 1000, real = Date.now;   // the plant's midnight, 3 Dec 00:00 SAST
  let now = MID + 5000;
  Date.now = () => now;
  const draw = (Tab, snap, period = 'today') => {
    globalThis.reactStub = { useState: (v) => [v === 'today' ? period : typeof v === 'function' ? v() : v, () => {}], useEffect() {}, useLayoutEffect() {},
      useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f };
    globalThis.localStorage = { getItem: () => null, setItem() {} };
    const out = [];
    const walk = (el) => { if (Array.isArray(el)) el.forEach(walk); else if (el?.props) { out.push(el); walk(el.props.children); } };
    let el = Tab({ snap, today: null, refreshKey: 0, onOpenSettings() {} });
    if (el?.type?.name === 'GridBody') el = el.type(el.props);
    walk(el);
    delete globalThis.reactStub;
    return out;
  };
  const text = (v) => (Array.isArray(v) ? v.join('') : v);
  const cards = (snap, period) => Object.fromEntries(draw(LiveTab, snap, period).filter(e => e.type === MiniStat)
    .map(({ props: p }) => [p.label, (p.loading ? 'bar' : text(p.value)) + (p.trend ? ' badge' : '')]));
  const tiles = (Tab, snap) => Object.fromEntries(draw(Tab, snap).filter(e => e.props.label && 'accent' in e.props)
    .map(({ props: p }) => [p.label, (p.loading ? 'bar' : p.value + p.unit) + (p.sub === 'No readings today' ? ' none' : '') + (p.info ? ' info' : '')]));
  const day = { pv: 37.7, load: 15.5, imp: 3.6, exp: 1, saved: 38, independence: 77 };
  const up = { as: 'pct', pct: 5, delta: 1, prev: 2 }, tr = { pv: up, load: up, imp: up, saved: up, independence: up, cut: 1 };
  const snapOf = (o = {}) => ({ updated: new Date(now), lastReading: new Date(o.last ?? MID - 60000), config: { tariffImport: o.rate ?? 3, timezone: 'Africa/Johannesburg' },
    features: { hasBattery: true, hasGrid: o.grid ?? true }, sync: null, inverters: [], fetchFailed: !!o.failed, loginCut: o.cut,
    aggregate: { pvNow: 1, loadNow: 1, gridPower: 1, pvToday: o.today?.pv ?? null, loadToday: o.today?.load ?? null, gridFromToday: o.today?.imp ?? null,
      gridToToday: o.today?.exp ?? null, savedToday: o.today?.saved ?? null, independenceToday: o.today?.independence ?? null },
    state: { status: o.status || 'live', day: o.day || '2026-12-03', nextMidnight: (o.mid ?? MID + 86400000) / 1000, today: o.today || null, total: 1, notReporting: 0,
      trends: { today: tr, week: tr, month: tr, year: tr }, grid: { now: 'on', kind: 'grid' }, battery: {}, inverters: {},
      figures: { today: o.today || null, since: '2026-09-01', days: [], ...Object.fromEntries(['week', 'month', 'year', 'lifetime'].map(k => [k, { ...day, pv: 101.7, load: 52.5, imp: 8.6 }])) } } });
  // as App hands it to the tabs
  const app = (s) => ({ ...s, todayZeroUntil: todayZeroUntil?.(s) });
  const turned = (o = {}) => app(dayTurned(snapOf({ today: day, day: '2026-12-02', mid: MID, ...o })));
  const zero = { Made: '0.0kWh', Home: '0.0kWh', Independence: '—', Imported: '0.0kWh', Saved: fmtRandSmart(0) };
  const dash = { Made: '—', Home: '—', Independence: '—', Imported: '—', Saved: '—' };
  eq('midnight passed, the answer still yesterday\'s: 0 at once, no badge', cards(turned()), zero);
  eq('... the week keeps last night\'s', cards(turned(), 'week').Made, '101.7kWh');
  eq('... Delayed too', cards(turned({ status: 'delayed' })), zero);
  eq('... no rate: Saved stays a dash', cards(turned({ rate: 0 })).Saved, '—');
  for (const [w, o] of [['a quiet plant', { status: 'offline' }], ['a paused plant', { status: 'paused' }], ['a refresh that fails', { failed: true }], ['a refused login', { cut: true }]]) {
    eq(w + ': dashes, not 0', cards(turned(o)), dash);
  }
  for (const [T, name, wk] of [[SolarTab, 'Solar', '101.7kWh'], [HomeTab, 'Home', '52.5kWh'], [GridTab, 'Grid', '8.6kWh']]) {
    const t = tiles(T, turned());
    eq(name + ': TODAY 0.0, the rest last night\'s, LIFETIME with its (?)', [t.TODAY, t['THIS WEEK'], t['THIS MONTH'], t['THIS YEAR'], t.LIFETIME],
      ['0.0kWh', wk, wk, wk, wk + ' info']);
    eq(name + ': a quiet plant has no readings today', tiles(T, turned({ status: 'offline' })).TODAY, '— none');
  }
  eq('Grid off: used today 0.0', tiles(GridTab, turned({ grid: false }))['USED TODAY'], '0.0 kWh');
  // the new day's answer, no reading in it yet: 0, and no badge on it though the server sends one
  eq('the new answer without a reading: 0, no badge', cards(app(snapOf())), zero);
  eq('... the week\'s badge is the new answer\'s', cards(app(snapOf()), 'week').Made, '101.7kWh badge');
  eq('the moment after: the figures and the badge', cards(app(snapOf({ today: day }))).Made, '37.7kWh badge');
  // how long
  let s1 = turned(), s2 = app(snapOf());
  now = MID + 119000;
  eq('yesterday\'s answer at 1 min 59 s: 0', cards(s1).Made, '0.0kWh');
  now = MID + 121000;
  eq('... past 2 min with no new answer: a dash', cards(s1), dash);
  eq('a server with nothing new for 3 min: a dash from the start', (now = MID + 180000, cards(turned()).Made), '—');
  now = MID + 839000;
  eq('a new day with no reading, last one 14 min 59 s ago: 0', cards(s2).Made, '0.0kWh');
  now = MID + 841000;
  eq('... past 15 min: a dash', cards(s2), dash);
  eq('... and No readings today', tiles(SolarTab, s2).TODAY, '— none');
  // the timer that draws the dash: at the moment, at once when it has passed, not when there is none
  const timer = (at) => {
    const set = globalThis.setTimeout, out = [];
    globalThis.reactStub = { useState: () => [0, () => out.push('drawn')], useEffect: (f) => { f(); } };
    globalThis.setTimeout = (f, ms) => { out.push(ms); f(); return 1; };
    try { useRedrawAt(at); } finally { globalThis.setTimeout = set; delete globalThis.reactStub; }
    return out;
  };
  eq('drawn again when its time is up', [timer(now + 120000), timer(now - 5), timer(0)], [[120050, 'drawn'], [50, 'drawn'], []]);
  // a day series with a reading before the answer has one: no peak beside the 0
  now = MID + 70000;
  const series = { date: '2026-12-03', approx: false, peak: { pv: { w: 900, time: '00:01' } }, points: [{ t: 0, pv: 900 }, { t: 5, pv: 900 }] };
  Object.assign(plantNow, { day: '2026-12-03', tz: 'Africa/Johannesburg' });
  const sub = (snap) => draw((p) => SolarTab({ ...p, today: series }), snap).find(e => e.props.label === 'TODAY').props;
  eq('no peak beside a waiting 0', [sub(app(snapOf())).value, text(sub(app(snapOf())).sub).trim?.()], ['0.0', '']);
  // SOLAR-769: the new day's graph is its empty axes on every page, before the grid-off answer too; a
  // quiet plant says so in words
  const none = { date: '2026-12-03', approx: false, peak: null, points: [] };
  for (const [T, name] of [[SolarTab, 'Solar'], [HomeTab, 'Home'], [GridTab, 'Grid']]) {
    const g = (o) => draw((p) => T({ ...p, today: none }), turned(o)).find(e => 'blank' in e.props)?.props;
    eq(name + ': the new day is an empty graph', [g()?.blank, g()?.points], [true, []]);
    eq(name + ': a quiet plant\'s is words', g({ status: 'offline' })?.blank, false);
  }
  // a range dragged on Live's graph before midnight does not break the new day's empty one
  {
    let i = 0;
    globalThis.reactStub = { useState: (v) => [i++ === 2 ? [100, 120] : typeof v === 'function' ? v() : v, () => {}], useEffect() {}, useLayoutEffect() {},
      useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f, createElement: () => null };
    let err = null;
    try { HistoryView({ today: none, refreshKey: 0 }); } catch (e) { err = e.message; }
    delete globalThis.reactStub;
    eq('a range held over midnight', err, null);
  }
  eq('LIFETIME keeps its since line', draw(SolarTab, turned()).find(e => e.props.label === 'LIFETIME').props.sub, 'since Sep 2026');
  // SOLAR-789: with the inverters' own counters the Lifetime tile shows them, with no since line and
  // its own (?); Where it went's Lifetime keeps the rows it splits and says from when
  {
    const own = (() => { const x = turned(); x.state.figures.lifetime.own = { pv: 27867, load: 41401.9, imp: 16647.6, exp: 99.7, chg: 22547.4, dischg: 22125.7 }; return x; })();
    for (const [T, name, want] of [[SolarTab, 'Solar', '27.87MWh'], [HomeTab, 'Home', '41.40MWh'], [GridTab, 'Grid', '16.65MWh']]) {
      const t = draw(T, own).find(e => e.props.label === 'LIFETIME').props;
      eq(name + ': LIFETIME from the counters, no since line, its own (?)', [t.value + t.unit, typeof t.sub === 'string' ? t.sub.trim() : t.sub, t.info],
        [want, '', 'Each inverter’s own total since it was installed.']);
    }
    const made = draw(LiveTab, own, 'lifetime').find(e => e.type === MiniStat && e.props.label === 'Made').props;
    eq('Where it went, Lifetime: the day rows, and from when', [text(made.value), made.trendNote], ['101.7kWh', 'History here starts Sep 2026.']);
  }
  Date.now = real;
}
// SOLAR-788: Equipment's battery voltage is the mean of the inverters that read one, not halved by one
// that reads none
{
  const inv = (sn, voltage) => ({ sn, pv: { strings: [] }, output: {}, grid: {}, load: {}, battery: { voltage, current: 10 } });
  const volts = (list) => withInverters({ state: {}, aggregate: {} }, list).aggregate.battVoltage;
  eq('battery volts, both inverters read', volts([inv('A', 52.4), inv('B', 52.0)]), 52.2);
  eq('battery volts, one inverter reads none', volts([inv('A', 52.4), inv('B', null)]), 52.4);
  eq('battery volts, one inverter reads 0', volts([inv('A', 52.4), inv('B', 0)]), 52.4);
  eq('battery volts, none read', volts([inv('A', null)]), 0);
}
// SOLAR-791: grid watts never carry a minus; the word says which way, any non-zero counts
eq('grid out: no minus', fmtGridPowerParts(-40), ['40', 'W']);
eq('grid out kW: no minus', fmtGridPowerParts(-1530), ['1.53', 'kW']);
eq('grid in', fmtGridPowerParts(820), ['820', 'W']);
eq('grid unknown', fmtGridPowerParts(null), ['—', '']);
eq('words', [gridWord(-40), gridWord(-1), gridWord(5), gridWord(0), gridWord(null)], ['Exporting', 'Exporting', 'Importing', null, null]);
eq('tooltip text', [fmtGridPower(-40), fmtGridPower(1200), fmtGridPower(0)], ['Exporting 40 W', 'Importing 1.20 kW', '0 W']);
console.log(`${n} card checks, ${bad} failed`);
process.exit(bad ? 1 : 0);
