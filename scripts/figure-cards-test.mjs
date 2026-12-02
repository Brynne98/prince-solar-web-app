// SOLAR-715 card walk: every card that shows an energy figure reads it from the one server answer,
// so the same figure reads the same on every card, today and a past day. Run on the client's own
// Where it went code (tabs.jsx dayShares) with flows as the server sends them (capped at the
// shown totals by plants.day_split), and the kWh text the screens and emails share.
//   node scripts/figure-cards-test.mjs        exit 1 on any failure
import { browser, loadApp } from './app-modules.mjs';

browser();
const { dayShares, dayTurned, fmtKwh, fmtEnergyParts, LiveTab, MiniStat, totalTile } = await loadApp();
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
// SOLAR-753: the cards' loading bar while a plant waits for its new day (no dash, no old figure).
// LiveTab drawn with its hooks stubbed; the Overview cards' props are what each shows.
{
  globalThis.reactStub = { useState: (v) => [typeof v === 'function' ? v() : v, () => {}], useEffect() {}, useLayoutEffect() {},
    useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f };
  globalThis.localStorage = { getItem: () => null, setItem() {} };
  const find = (el, out = []) => { if (Array.isArray(el)) el.forEach(x => find(x, out)); else if (el?.props) { out.push(el); find(el.props.children, out); } return out; };
  const draw = (snap) => find(LiveTab({ snap, today: null, refreshKey: 0, onOpenSettings() {}, tz: 'Africa/Johannesburg' }))
    .filter(e => e.type === MiniStat).map(e => [e.props.label, !!e.props.loading]);
  const fig = { pv: 10, load: 8, imp: 1, exp: 0, saved: 21, independence: 88 };
  const snapOf = (status, today, last = Date.now()) => ({ updated: new Date(), lastReading: new Date(last), config: { tariffImport: 3, timezone: 'Africa/Johannesburg' },
    features: { battery: true, grid: true }, sync: null, inverters: [],
    aggregate: { pvNow: 1, loadNow: 1, pvToday: today?.pv ?? null, savedToday: today?.saved ?? null, independenceToday: null },
    state: { status, day: '2026-12-02', nextMidnight: 1796248800, today, trends: {}, grid: { now: 'on', kind: 'grid' }, battery: {}, inverters: {},
      figures: { today, week: fig, month: fig, year: fig, lifetime: fig, days: [] } } });
  const all = (b) => ['Made', 'Home', 'Independence', 'Imported', 'Saved'].map(l => [l, b]);
  eq('a day with figures: no loading bar', draw(snapOf('live', fig)), all(false));
  eq('the day turned, its answer not here: loading bars, Saved too', draw(dayTurned(snapOf('live', fig))), all(true));
  eq('... not while the refresh fails (an offline phone)', draw({ ...dayTurned(snapOf('live', fig), true), fetchFailed: true }), all(false));
  eq('... on a quiet plant too, until its answer', draw(dayTurned(snapOf('offline', fig))), all(true));
  eq('the new day answered, its first reading on the way: loading bars', draw(snapOf('live', null)), all(true));
  eq('a quiet plant with no reading today: dashes (D2)', draw(snapOf('offline', null, Date.now() - 3600000)), all(false));
  const tile = (coming, v, label = 'TODAY') => totalTile('x', coming)(label, v, null, false).props;
  eq('the TODAY tile: the same', [tile(true, null).loading, tile(false, null).loading, tile(true, 3).loading], [true, false, false]);
  eq('... and says no readings only then', [tile(true, null).sub === 'No readings today', tile(false, null).sub], [false, 'No readings today']);
  delete globalThis.reactStub;
}
console.log(`${n} card checks, ${bad} failed`);
process.exit(bad ? 1 : 0);
