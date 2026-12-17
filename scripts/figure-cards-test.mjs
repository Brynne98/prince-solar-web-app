// SOLAR-715 card walk: every card that shows an energy figure reads it from the one server answer,
// so the same figure reads the same on every card, today and a past day, and the kWh text the screens
// and emails share. Where it went's rounding is the server's (plants.day_shares, SOLAR-800): its own
// test is scripts/day-shares-test.mjs; here the cards show its rows as sent.
//   node scripts/figure-cards-test.mjs        exit 1 on any failure
import { browser, drawTab, loadApp } from './app-modules.mjs';

browser();
const { dayTurned, withInverters, PowerFlow, solarWord, homeWord, EqPanelsCard, EqBatteryCard, equipmentState, fmtGridPower, fmtGridPowerParts, gridWord, fmtKwh, fmtEnergyParts, fmtMoneySmart, GridTab, HistoryView, HomeTab, InfoDot, LiveTab, MiniStat, plantNow, SolarTab, TabSkeleton } = await loadApp();
let bad = 0, n = 0;
const eq = (name, got, want) => {
  n++;
  if (JSON.stringify(got) === JSON.stringify(want)) return;
  bad++; console.error('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};

// kWh as shown: the screens' text is figures.ts energyParts, the emails' too (its own Deno test)
for (const [v, want] of [[0, ['0.0', 'kWh']], [0.04, ['0.0', 'kWh']], [0.05, ['0.1', 'kWh']], [123.45, ['123.5', 'kWh']],
                         [999.94, ['999.9', 'kWh']], [999.96, ['1,000', 'kWh']], [4970.4, ['4,970', 'kWh']], [12345.6, ['12.3', 'MWh']], [null, ['—', '']]]) {
  eq('kWh text ' + v, fmtEnergyParts(v), want);
}
// SOLAR-753: today reads 0 while a sending plant waits for its new day's first reading (no badge,
// independence a dash), and the week to lifetime keep last night's figures until the new answer.
// The 0 is the server's: today, and figures.turn from the plant's midnight (SOLAR-799).
// The tabs drawn with their hooks stubbed; each card's props are what it shows.
{
  const MID = 1796248800 * 1000, real = Date.now;   // the plant's midnight, 3 Dec 00:00 SAST
  let now = MID + 5000;
  Date.now = () => now;
  const draw = drawTab;
  const text = (v) => (Array.isArray(v) ? v.join('') : v);
  const cards = (snap, period) => Object.fromEntries(draw(LiveTab, snap, period).filter(e => e.type === MiniStat)
    .map(({ props: p }) => [p.label, (p.loading ? 'bar' : text(p.value)) + (p.trend ? ' badge' : '')]));
  const tiles = (Tab, snap) => Object.fromEntries(draw(Tab, snap).filter(e => e.props.label && 'accent' in e.props)
    .map(({ props: p }) => [p.label, (p.loading ? 'bar' : p.value + p.unit) + (p.sub === 'No readings today' ? ' none' : '') + (p.info ? ' info' : '')]));
  const day = { pv: 37.7, load: 15.5, imp: 3.6, exp: 1, saved: 38, independence: 77 };
  const up = { as: 'pct', pct: 5, delta: 1, prev: 2 }, tr = { pv: up, load: up, imp: up, saved: up, independence: up, cut: 1 };
  const snapOf = (o = {}) => ({ updated: new Date(now), lastReading: new Date(o.last ?? MID - 60000), config: { tariffImport: o.rate ?? 3, timezone: 'Africa/Johannesburg' },
    features: { hasBattery: true, hasGrid: o.grid ?? true }, sync: null, inverters: [], fetchFailed: !!o.failed, loginCut: o.cut,
    aggregate: { pvNow: 1, loadNow: 1, gridPower: 1 },
    state: { status: o.status || 'live', day: o.day || '2026-12-03', nextMidnight: (o.mid ?? MID + 86400000) / 1000, total: 1, notReporting: 0,
      grid: { now: 'on', kind: 'grid' }, battery: {}, inverters: {},
      figures: { today: o.today ? (o.today.waiting ? o.today : { ...o.today, trend: tr }) : null, turn: o.turn ?? null, since: '2026-09-01', days: [],
        ...Object.fromEntries(['week', 'month', 'year', 'lifetime'].map(k => [k, { ...day, pv: 101.7, load: 52.5, imp: 8.6, saved: o.rate === 0 ? null : day.saved, trend: k === 'lifetime' ? null : tr, ...(k === 'lifetime' && { counted: [] }) }])) } } });
  // what the server sends while a sending plant has no reading today (plants.now_build)
  const wait = (rate = 3) => ({ pv: 0, load: 0, imp: 0, exp: 0, chg: null, dischg: null, saved: rate ? 0 : null, independence: 100, flows: null, trend: null, waiting: true });
  // the moment the plant's day turns, before the new answer: today is the server's figures.turn, sent
  // only while the plant sends
  const turned = (o = {}) => dayTurned(snapOf({ today: day, day: '2026-12-02', mid: MID, turn: ['offline', 'paused'].includes(o.status) || o.cut ? null : wait(o.rate), ...o }));
  const zero = { Made: '0.0kWh', Home: '0.0kWh', Imported: '0.0kWh', Saved: fmtMoneySmart(0), Independence: '100.0%' };
  const dash = { Made: '—', Home: '—', Imported: '—', Saved: '—', Independence: '—' };
  eq('midnight passed, the answer still yesterday\'s: 0 at once, no badge', cards(turned()), zero);
  eq('... the week keeps last night\'s', cards(turned(), 'week').Made, '101.7kWh');
  eq('... Delayed too', cards(turned({ status: 'delayed' })), zero);
  // no rate: the server sends no Saved (plants.day_ratios); the card has no figure, only its
  // "Add your rate" line, so it stays short (SOLAR-807, SOLAR-911)
  eq('... no rate: Saved has no figure', cards(turned({ rate: 0 })).Saved, 'null');
  {
    // drawn: label and the "Add your rate" link only, no figure or trend row, not even while a period loads
    const saved = (s, period) => draw(LiveTab, s, period).find(e => e.type === MiniStat && e.props.label === 'Saved');
    const rows = (el) => [].concat(MiniStat(el.props).props.children).filter(Boolean).map(c => c.props.className);
    const cut = saved(turned({ rate: 0 }));
    eq('... drawn as label and link only', [rows(cut), cut.props.sub.props.children], [['mini-label', 'mini-sub'], 'Add your electricity rate']);
    const wk = snapOf({ rate: 0, today: day }); wk.state.figures.week = null;
    eq('... no shimmer while the week loads', saved(wk, 'week').props.loading, false);
    // no trend words in its (?) either: there is no figure to compare (Neon)
    const tip = (el) => MiniStat(el.props).props.children[0].props.children.props.text;
    const nt = snapOf({ rate: 0, today: day }); nt.state.figures.week.trend = { none: true, why: 'first-day' };
    eq('... its (?) without trend words', tip(saved(nt, 'week')), saved(nt, 'week').props.info);
  }
  for (const [w, o] of [['a quiet plant', { status: 'offline' }], ['a paused plant', { status: 'paused' }], ['a refused login', { cut: true }]]) {
    eq(w + ': dashes, not 0', cards(turned(o)), dash);
  }
  eq('a refresh that fails keeps the server\'s 0', cards(turned({ failed: true })), zero);
  eq('an answer with no turn (an older server): dashes', cards(turned({ turn: null })), dash);
  // the 30 days move on a day at the turn: the new day's bar 0, the oldest gone (Sol, Neon)
  const moved = dayTurned(snapOf({ today: day, day: '2026-12-02', mid: MID, turn: wait() })).state.figures;
  eq('... the 30 days move on with the day', moved.days, []);
  {
    const s0 = snapOf({ today: day, day: '2026-12-02', mid: MID, turn: wait() });
    s0.state.figures.days = [['2026-12-01', 5, ...Array(13).fill(1)], ['2026-12-02', 6, ...Array(13).fill(1)]];
    eq('... the new day\'s bar 0, the oldest gone', dayTurned(s0).state.figures.days.map(r => [r[0], r[1], r[14]]), [['2026-12-02', 6, 1], ['2026-12-03', 0, 0]]);
  }
  // each plant turns its day at its own second of the first 5 minutes (SOLAR-742): the 0 holds
  // 4 min 59 s on; a server still answering with yesterday 7 minutes past midnight: no real 0
  now = MID + 299000;
  eq('yesterday\'s answer at the plant\'s last turn second: still 0', cards(turned()), zero);
  now = MID + 421000;
  eq('yesterday\'s answer past 7 min: a dash', cards(turned()), dash);
  now = MID + 5000;
  for (const [T, name, wk] of [[SolarTab, 'Solar', '101.7kWh'], [HomeTab, 'Home', '52.5kWh'], [GridTab, 'Grid', '8.6kWh']]) {
    const t = tiles(T, turned());
    eq(name + ': TODAY 0.0, the rest last night\'s, LIFETIME with its (?)', [t.TODAY, t['THIS WEEK'], t['THIS MONTH'], t['THIS YEAR'], t.LIFETIME],
      ['0.0kWh info', wk + ' info', wk + ' info', wk + ' info', wk + ' info']);
    eq(name + ': a quiet plant has no readings today', tiles(T, turned({ status: 'offline' })).TODAY, '— none info');
  }
  eq('Grid off: used today 0.0', tiles(GridTab, turned({ grid: false }))['USED TODAY'], '0.0 kWh info');
  // THIS YEAR carries the server's year trend for its own figure, as THIS MONTH does; Home and
  // Grid read a rise as bad; none when the server has none (SOLAR-910)
  for (const [T, name, pct, inv] of [[SolarTab, 'Solar', 11, false], [HomeTab, 'Home', 22, true], [GridTab, 'Grid', 33, true]]) {
    const sub = (s) => draw(T, s).find(e => e.props?.label === 'THIS YEAR')?.props.sub;
    const yr = snapOf({ today: day });
    yr.state.figures.year.trend = { pv: { ...up, pct: 11 }, load: { ...up, pct: 22 }, imp: { ...up, pct: 33 } };
    const [badge, words] = sub(yr)?.props?.children || [];
    eq(name + ': THIS YEAR has its own year trend', [badge?.props.t.pct, !!badge?.props.invert, words], [pct, inv, ' vs last year']);
    const none = snapOf({ today: day }); none.state.figures.year.trend = { none: true };
    eq(name + ': ... none when nothing to compare', typeof sub(none), 'string');
  }
  // SOLAR-800: Where it went and the best days are the server's, drawn as sent
  {
    const split = { solar: [['Home', 20.1], ['Battery', 14.7], ['Not measured', 0.2]], home: [['Solar', 20.1], ['Battery', 8.9]],
      grid: [['Home', 1.2]], out: [['Solar', 1.1], ['Not measured', 0.5]], total: { solar: 35, home: 29, grid: 1.2, out: 1.6 } };
    const s = snapOf({ today: { ...day, split } });
    s.state.figures.days = [['2026-12-02', 30, 20, 2, ...Array(11).fill(0)], ['2026-12-03', 35, 29, 1.2, ...Array(11).fill(0)]];
    s.state.figures.best = { pv: '2026-12-03', load: '2026-12-02', imp: '2026-12-02' };
    for (const [T, word, card, field, best] of [[SolarTab, 'Made', 'solar', 'pv', '2026-12-03'], [HomeTab, 'Used', 'home', 'load', '2026-12-02'], [GridTab, 'Imported', 'grid', 'imp', '2026-12-02']]) {
      Object.assign(plantNow, { day: '2026-12-03', tz: 'Africa/Johannesburg' });
      const els = draw((p) => T({ ...p, today: { date: '2026-12-03', approx: false, peak: null, points: [] } }), s);
      // the card's usual rows first, 0.0 where the server sent none (SOLAR-844)
      const want = { solar: split.solar, home: [...split.home, ['Grid', 0]], grid: [...split.grid, ['Battery', 0]] }[card];
      eq(word + ': the server\'s rows', els.find(e => e.props?.word === word)?.props.parts.map(r => [r[0], r[1]]), want);
      eq(word + ': the server\'s best day', els.find(e => e.props?.field === field && 'best' in e.props)?.props.best, best);
    }
  }
  // SOLAR-715 card walk: today's figures as every card shows them, from the one answer. Made on Overview,
  // Power flow, Solar's TODAY, Where it went and Equipment; Used, Imported, Exported, Charged and
  // Discharged likewise. Each Where it went shows the server's total, not a sum of its rows (rows here
  // that add up to less than it). A past day: scripts/figures-across.mjs (its Where it went, the day
  // row, the emails and the export).
  {
    const render = (fn, props, gridView) => {
      globalThis.reactStub = { useState: (v) => [gridView && v === 'imp' ? gridView : typeof v === 'function' ? v() : v, () => {}], useEffect() {}, useLayoutEffect() {},
        useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f };
      const out = [];
      const walk = (el) => { if (Array.isArray(el)) el.forEach(walk); else if (el?.props) { out.push(el); walk(el.props.children); } };
      try { walk(fn(props)); } finally { delete globalThis.reactStub; }
      return out;
    };
    const flat = (el) => (el == null || el === false ? '' : Array.isArray(el) ? el.map(flat).join('') : typeof el === 'object' ? flat(el.props?.children) : String(el));
    const today = { pv: 36.14, load: 29.06, imp: 1.24, exp: 1.55, chg: 14.73, dischg: 8.94, saved: 38, independence: 95.7,
      split: { solar: [['Home', 20], ['Battery', 14], ['Grid', 1.5]], home: [['Solar', 20], ['Battery', 8]], grid: [['Home', 1.2]], out: [['Solar', 1.5]],
               total: { solar: 36.1, home: 29.1, grid: 1.2, out: 1.6 } } };
    const s = snapOf({ today });
    Object.assign(s.aggregate, { pvNow: 1200, loadNow: 800, gridPower: 0, battPower: 400, battSoc: 60, battState: 'charging',
      shares: { sun: [['home', 67], ['battery', 33]], home: [['solar', 100]] } });
    s.inverters = [{ sn: 'A', pvToday: 36.1, loadToday: 29.1, strings: [], readAt: now / 1000 }];
    s.state.inverters = { A: { state: 'on_time' } };
    Object.assign(plantNow, { day: '2026-12-03', tz: 'Africa/Johannesburg' });
    const kw = (v) => text(fmtEnergyParts(v));
    const tab = (T) => draw((p) => T({ ...p, today: { date: '2026-12-03', approx: false, peak: null, points: [] } }), s);
    // SOLAR-700: the Grid chart has no help dot, but its neighbouring breakdown still does.
    const loading = TabSkeleton({ tab: 'grid', cfg: {}, plant: 700 });
    for (const [phase, els] of [['loading', render(loading.type, loading.props)], ['ready', tab(GridTab)]]) {
      const dots = cls => {
        const heading = els.find(e => e.props.className === cls).props.children[0];
        return render(heading.type, heading.props).filter(e => e.type === InfoDot).length;
      };
      eq('Grid ' + phase + ': help only on the breakdown', [dots('grid-day'), dots('wiw')], [0, 1]);
    }
    // The same switch drives the tiles and the breakdown, but not the import history.
    {
      const split = { grid: [['Home', 2], ['Battery', 1], ['Not measured', 1]],
        out: [['Solar', 3], ['Battery', 1], ['Not measured', 1]], total: { grid: 4, out: 5 } };
      const snap = snapOf({ today: { ...today, imp: 4, exp: 5, split } });
      snap.features.hasBattery = false; // removed since the measured flows
      const body = render(GridTab, { snap, today: { date: '2026-12-03', points: [{ grid: 0 }] }, refreshKey: 0 })[0];
      for (const [card, label] of [['grid', 'Home'], ['out', 'Solar']]) {
        const saved = split[card];
        split[card] = [[label, split.total[card]]];
        const views = ['imp', 'exp'].map(view => render(body.type, body.props, view).find(e => e.props.parts).props);
        eq('Battery absent from ' + card + ' only keeps equal space without a zero row',
          views.map(p => [p.slots, p.parts.some(([name]) => name === 'Battery')]), [[3, card !== 'grid'], [3, card !== 'out']]);
        split[card] = saved;
      }
      for (const [view, word, card] of [['imp', 'Imported', 'grid'], ['exp', 'Exported', 'out']]) {
        const drawGrid = () => render(body.type, body.props, view);
        const pie = () => drawGrid().find(e => e.props.word === word && e.props.parts)?.props;
        const { whole, parts, slots } = pie();
        eq(word + ' includes past battery and all sources or destinations', [whole[0], parts.map(r => r.slice(0, 2)), slots],
          [split.total[card], split[card], 3]);
        eq(word + ' parts match total', parts.reduce((n, row) => n + row[1], 0), whole[0]);
        eq(word + ' leaves import history alone', drawGrid().find(e => e.props.field === 'imp')?.props.word, 'Imported');
        split[card] = [[split[card][0][0], 0], ['Battery', 0]];
        split.total[card] = 0;
        eq(word + ' known zero without battery', [pie().parts.length, pie().empty], [1, 'Nothing ' + word.toLowerCase() + ' yet today.']);
        delete split.total[card];
        const note = () => drawGrid().find(e => e.props.className === 'solar-note')?.props.children;
        eq(word + ' missing total with measured zero watts', [!!pie(), note()], [false, 'Breakdown unavailable.']);
        body.props.today.points[0].grid = null;
        eq(word + ' missing total without measurements', note(), 'No grid readings for this day.');
        body.props.today.points[0].grid = 0;
      }
    }
    // A missing day and the placeholder before today's first reading are not measured zeroes.
    const daily = (date, v, measured) => [date, v, v, v, ...Array(10).fill(0), measured];
    s.state.figures.days = [daily('2026-11-27', 0, 1), daily('2026-11-28', null, 1),
      daily('2026-11-29', 0, undefined), daily('2026-11-30', 0.01, 1), daily('2026-12-01', 0.2, 1), daily('2026-12-02', 10, 0), daily('2026-12-03', 0, 0)];
    for (const T of [SolarTab, HomeTab, GridTab]) {
      const panel = tab(T).find(e => e.props.daily);
      const bars = panel.type(panel.props);
      const { rows, field, color } = bars.props;
      eq(field + ': measured, missing, legacy, small, counter-only, waiting', rows.map(r => r[field]), [0, null, null, 0.01, 0.2, 10, null]);
      const rects = render(bars.type, bars.props).filter(e => e.type === 'rect').map(e => e.props);
      const [zero, tiny, small, counter] = rects;
      eq(field + ': only measured zero gets a slim baseline mark', [rects.length, zero?.height, zero?.fill], [4, 1, color]);
      eq(field + ': 0.2 kWh clears the zero mark and stays below 10 kWh', tiny.height > zero.height + 1 && small?.height >= tiny.height && small.height < counter?.height, true);
      const selected = render(bars.type, { ...bars.props, selected: rows[0].date }).find(e => e.type === 'rect');
      eq(field + ': picking the measured zero keeps its outline', selected?.props.stroke, 'var(--text)');
    }
    s.state.figures.days = [];
    const live = draw(LiveTab, s), mini = Object.fromEntries(live.filter(e => e.type === MiniStat).map(({ props: p }) => [p.label, text(p.value)]));
    const flow = Object.fromEntries(render(PowerFlow, live.find(e => e.type === PowerFlow).props)
      .filter(e => e.type === 'div' && e.props.className === 'fbox-today').flatMap(e => e.props.children[1].map(r => [flat(r.props.children[0]), flat(r.props.children[1])])));
    const flowEls = render(PowerFlow, live.find(e => e.type === PowerFlow).props);
    // SOLAR-904: every Solar and Home line, by case
    eq('Solar lines', [solarWord(null, []), solarWord(0, [], true), solarWord(3, [], false), solarWord(800, null),
      solarWord(800, [['home', 100]]), solarWord(800, [['battery', 96], ['home', 4]]), solarWord(800, [['grid', 97], ['home', 3]]),
      solarWord(800, [['home', 60], ['battery', 40]]), solarWord(800, [['battery', 50], ['home', 30], ['grid', 20]]), solarWord(12, [['home', 100]], true)],
      [null, 'Sun is down', 'Not making power', 'Making power', 'Powering the house', 'Charging the battery', 'Sending to the grid',
        'Mostly powering the house', 'Mostly charging the battery', 'Powering the house']);
    eq('Home lines', [homeWord(null, []), homeWord(2, []), homeWord(900, null), homeWord(900, [['battery', 100]]), homeWord(900, [['grid', 96], ['solar', 4]]),
      homeWord(900, [['solar', 70], ['grid', 30]]), homeWord(900, [['solar', 50], ['battery', 50]]), homeWord(900, [['grid', 40], ['solar', 35], ['battery', 25]]),
      homeWord(900, [['solar', 48], ['battery', 48], ['grid', 4]]), homeWord(900, [['solar', 5]])],
      [null, 'Not using power', null, 'All from the battery', 'All from the grid', 'Mostly from solar', 'From solar and the battery',
        'From the grid, solar and the battery', 'From solar and the battery', 'From solar']);
    // SOLAR-906: a 10 W home, its parts as the server now shares them (no 5 W cut)
    eq('Tiny home lines', [homeWord(10, [['solar', 50], ['grid', 50]]), homeWord(10, [['solar', 40], ['grid', 60]])],
      ['From solar and the grid', 'Mostly from the grid']);
    // SOLAR-904: Solar and Home's line from the biggest share; the battery's under its %, then the grid's
    eq('Power flow state lines', flowEls.filter(e => e.props.className === 'fbox-state').map(flat), ['Mostly powering the house', 'Add battery size for time left', 'Not known yet', 'All from solar']);
    const tile = (T, label) => { const p = tab(T).find(e => e.props.label === label).props; return p.value + p.unit; };
    const pie = (T, word) => { const e = tab(T).find(x => x.props?.word === word && 'parts' in x.props); return flat(render(e.type, e.props).find(x => x.props.className === 'pie-num')); };
    const st = equipmentState(s, null, now);
    const eqEls = render(EqPanelsCard, { st, snap: s, health: null, now });
    const eqRows = Object.fromEntries(eqEls.find(e => e.props.rows).props.rows.map(([l, cells]) => [l, cells.map(c => c && c.v)]));
    const batt = render(EqBatteryCard, { st, snap: s, now });
    // SOLAR-700 Equipment 9: a string the check doesn't list (no power in 15 days) is not a row; with no check, every one is
    {
      // String 1 wired to nothing (4 V, 0 A), String 2 making power, on each inverter
      const s2 = { ...s, inverters: s.inverters.map(i => ({ ...i, strings: [{ no: 1, v: 4, i: 0, today: 0 }, { no: 2, v: 237, i: 16.2, today: 8.9 }] })) };
      const st2 = equipmentState(s2, null, now);
      const labels = (h) => render(EqPanelsCard, { st: st2, snap: s2, health: h, now }).find(e => e.props.rows).props.rows.map(r => r[0]).filter(l => /^String/.test(l));
      const h = { state: 'normal', inverters: s2.inverters.map(i => ({ sn: i.sn, strings: [{ no: 2, todayKwh: 8.9 }] })) };
      eq('Unused string hidden', [labels(null), labels(h)], [['String 1', 'String 2'], ['String 2']]);
    }
    // a row each since SOLAR-700 Equipment 6
    const battRow = (l) => { const row = batt.find(e => Array.isArray(e.props.children) && flat(e.props.children[0]) === l); return row && flat(row.props.children.slice(1)); };
    const inOut = { chg: battRow('Charged today'), dis: battRow('Used today') };
    eq('Made, every card', { overview: mini.Made, flow: flow.Made, solarToday: tile(SolarTab, 'TODAY'), whereItWent: pie(SolarTab, 'Made'),
      equipment: st.pvParts.join(''), equipmentRow: eqRows.Today[0] }, { overview: kw(36.14), flow: kw(36.14), solarToday: kw(36.14), whereItWent: kw(36.1),
      equipment: kw(36.14), equipmentRow: fmtKwh(36.1) });
    eq('Used, every card', { overview: mini.Home, flow: flow.Used, homeToday: tile(HomeTab, 'TODAY'), whereItCameFrom: pie(HomeTab, 'Used') },
      { overview: kw(29.06), flow: kw(29.06), homeToday: kw(29.06), whereItCameFrom: kw(29.1) });
    eq('Imported, every card', { overview: mini.Imported, flow: flow.Imported, gridToday: tile(GridTab, 'TODAY'), whereItWent: pie(GridTab, 'Imported') },
      { overview: kw(1.24), flow: kw(1.24), gridToday: kw(1.24), whereItWent: kw(1.2) });
    // SOLAR-844: Where it went keeps its rows across midnight, so the card keeps its height: an empty
    // day shows the card's usual rows at 0.0 with the note in the ring; Home's battery-only night the
    // same three rows as its day.
    {
      const at = (T, word, sn) => {
        const e = draw((p) => T({ ...p, today: { date: '2026-12-03', approx: false, peak: null, points: [] } }), sn).find(x => x.props?.word === word && 'parts' in x.props);
        const els = render(e.type, e.props);
        return { rows: (els.find(x => x.props.className === 'pie-figs')?.props.children || []).map(r => r.props.children[0].props.children), note: flat(els.find(x => x.props.className === 'pie-note')) };
      };
      const eve = snapOf({ today: { ...day, split: { solar: [['Home', 4.8], ['Battery', 8.1]], home: [['Solar', 4.8], ['Battery', 11.6], ['Grid', 4.5]], grid: [['Home', 4.5]],
        out: [], total: { solar: 12.9, home: 20.9, grid: 4.5, out: 0 } } } });
      const night = snapOf({ today: { pv: 0, load: 0.1, imp: 0, exp: 0, saved: 0, independence: 100, split: { solar: [], home: [['Battery', 0.1]], grid: [], out: [], total: { solar: 0, home: 0.1, grid: 0, out: 0 } } } });
      for (const [T, word, rows, note] of [[SolarTab, 'Made', ['Home', 'Battery'], true], [HomeTab, 'Used', ['Solar', 'Battery', 'Grid'], false], [GridTab, 'Imported', ['Home', 'Battery'], true]]) {
        const before = at(T, word, eve), after = at(T, word, night);
        eq(word + ': the same rows at 23:59 and 00:00', [before.rows, after.rows], [rows, rows]);
        eq(word + ': the note in the ring only on an empty day', [!!before.note, !!after.note], [false, note]);
      }
    }
    eq('Exported, Charged, Discharged', { flowExp: flow.Exported, flowChg: flow.Charged, flowDis: flow.Discharged, equipment: inOut },
      { flowExp: kw(1.55), flowChg: kw(14.73), flowDis: kw(8.94), equipment: { chg: fmtKwh(14.73), dis: fmtKwh(8.94) } });
  }
  // no grid: today's import is 0 and its independence the server's (SOLAR-799)
  const off = snapOf({ grid: false, today: { ...day, imp: 0, independence: 100 } });
  eq('Grid off: independence the server\'s', tiles(GridTab, off).INDEPENDENCE, '100.0% info');
  eq('... no Imported card', 'Imported' in cards(off), false);
  // a week that imported, grid switched off now: still no Imported card (SOLAR-909)
  eq('... nor on a week that imported', 'Imported' in cards(off, 'week'), false);
  eq('... and no Grid card in its place', Object.keys(cards(off, 'week')), ['Made', 'Home', 'Saved', 'Independence']);
  // SOLAR-913: a comparison in the (?) is when, then the figure then, each on its own line under a rule
  {
    const s = snapOf({ today: day }); s.state.figures.week.trend = { ...tr, to: '2026-11-29' };
    const made = draw(LiveTab, s, 'week').find(e => e.type === MiniStat && e.props.label === 'Made');
    const cmp = MiniStat(made.props).props.children[0].props.children.props.text.props.children[1];
    eq('(?) comparison: a rule, when, the figure then', [cmp.props.className, cmp.props.children.map(c => [c.props.className, c.props.children])],
      ['ib-cmp', [['ib-when', 'Last week up to Sun'], ['ib-val', '2.0 kWh']]]);
    // a no-trend message stays one grey line (Neon)
    const n = snapOf({ today: day }); n.state.figures.week.trend = { none: true, why: 'first-day' };
    const nm = draw(LiveTab, n, 'week').find(e => e.type === MiniStat && e.props.label === 'Made');
    const line = MiniStat(nm.props).props.children[0].props.children.props.text.props.children[1];
    eq('(?) no trend: one grey line', [line.props.className, line.props.children], ['ib-note', 'No whole day this week yet. Trend shows from tomorrow.']);
  }
  // SOLAR-912: the loading row draws the cards LiveTab last drew for the plant, Saved's link too
  {
    const store = {};
    const ls = { getItem: (k) => store[k] ?? null, setItem: (k, v) => { store[k] = String(v); } };
    const flat = (el, out = []) => { if (Array.isArray(el)) el.forEach(c => flat(c, out)); else if (el?.props) { out.push(el); flat(el.props.children, out); } return out; };
    const skel = (cfg, plant = 912) => { globalThis.localStorage = ls; const el = TabSkeleton({ tab: 'live', cfg, plant }); return flat(el.type(el.props)).filter(e => e.type === MiniStat).map(e => e.props.label + (e.props.loading ? '' : ' ask')); };
    const live = (snap) => {
      globalThis.reactStub = { useState: (v) => [typeof v === 'function' ? v() : v, () => {}], useEffect: (f) => { try { f(); } catch (e) {} }, useLayoutEffect() {},
        useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f };
      globalThis.localStorage = ls;
      try { LiveTab({ snap, today: null, refreshKey: 0, onOpenSettings() {} }); } finally { delete globalThis.reactStub; }
    };
    const cfg = { usesGrid: true, tariff_import: 3, exports: false };
    eq('loading row, plant not drawn yet: from its settings', skel(cfg), ['Made', 'Home', 'Imported', 'Saved', 'Independence']);
    // filed under the answer's own plant, whatever plant is picked when the effect runs (Sol)
    plantNow.plant = 913;
    live({ ...snapOf({ grid: false, rate: 0, today: { ...day, imp: 0 } }), plant: { id: 912 } });
    plantNow.plant = null;
    eq('... once drawn with the grid off and no rate: the same cards', skel(cfg), ['Made', 'Home', 'Saved ask', 'Independence']);
    eq('... another plant keeps its own guess', skel(cfg, 913), ['Made', 'Home', 'Imported', 'Saved', 'Independence']);
  }
  // the new day's answer, no reading in it yet: the server's 0, and no badge on it
  eq('the new answer without a reading: 0, no badge', cards(snapOf({ today: wait() })), zero);
  eq('... the week\'s badge is the new answer\'s', cards(snapOf({ today: wait() }), 'week').Made, '101.7kWh badge');
  eq('the moment after: the figures and the badge', cards(snapOf({ today: day })).Made, '37.7kWh badge');
  eq('a quiet plant\'s answer has none: a dash', cards(snapOf({ status: 'offline' })), dash);
  // a day series with a reading before the answer has one: no peak beside the 0
  now = MID + 70000;
  const series = { date: '2026-12-03', approx: false, peak: { pv: { w: 900, time: '00:01' } }, points: [{ t: 0, pv: 900 }, { t: 5, pv: 900 }] };
  Object.assign(plantNow, { day: '2026-12-03', tz: 'Africa/Johannesburg' });
  const sub = (snap) => draw((p) => SolarTab({ ...p, today: series }), snap).find(e => e.props.label === 'TODAY').props;
  eq('no peak beside a waiting 0', [sub(snapOf({ today: wait() })).value, text(sub(snapOf({ today: wait() })).sub).trim?.()], ['0.0', '']);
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
  // SOLAR-794: a period's energy cards share the server's one unit (fig.unit, plants.shown_unit)
  {
    const s = snapOf({ today: day });
    Object.assign(s.state.figures.year, { pv: 9585, load: 10700, imp: 812.4, unit: 'MWh' });
    eq('Year: one unit across the cards', [cards(s, 'year').Made, cards(s, 'year').Home, cards(s, 'year').Imported], ['9.6MWh badge', '10.7MWh badge', '0.8MWh badge']);
    s.state.figures.year.unit = 'kWh'; s.state.figures.year.load = 9000;
    eq('... kWh when none is in MWh', cards(s, 'year').Made, '9,585kWh badge');
  }
  eq('LIFETIME keeps its since line', draw(SolarTab, turned()).find(e => e.props.label === 'LIFETIME').props.sub, 'since Sep 2026');
  // SOLAR-789, SOLAR-795: with the inverters' own counters every Lifetime figure is them, with no since
  // line and their own (?), on Solar, Home, Grid and Overview alike
  {
    const own = (() => { const x = turned(); Object.assign(x.state.figures.lifetime, { pv: 27867, load: 41401.9, imp: 16647.6, exp: 99.7, chg: 22547.4, dischg: 22125.7,
      counted: ['pv', 'load', 'imp', 'exp', 'chg', 'dischg'] }); return x; })();
    for (const [T, name, want] of [[SolarTab, 'Solar', '27.9MWh'], [HomeTab, 'Home', '41.4MWh'], [GridTab, 'Grid', '16.6MWh']]) {
      const t = draw(T, own).find(e => e.props.label === 'LIFETIME').props;
      eq(name + ': LIFETIME from the counters, no since line, its own (?)', [t.value + t.unit, typeof t.sub === 'string' ? t.sub.trim() : t.sub, t.info],
        [want, '', 'Each inverter’s own total since it was installed.']);
    }
    const made = draw(LiveTab, own, 'lifetime').find(e => e.type === MiniStat && e.props.label === 'Made').props;
    eq('Overview, Lifetime: the counters and their (?)', [text(made.value), made.trendNote], ['27.9MWh', 'Each inverter’s own total since it was installed.']);
    const rows = draw(LiveTab, turned(), 'lifetime').find(e => e.type === MiniStat && e.props.label === 'Made').props;
    eq('Overview, Lifetime without counters: the day rows, and from when', [text(rows.value), rows.trendNote], ['101.7kWh', 'History here starts Sep 2026.']);
  }
  Date.now = real;
}
// SOLAR-788: Equipment's battery voltage is the mean of the inverters that read one, not halved by one
// that reads none
{
  const inv = (sn, voltage) => ({ sn, pv: { strings: [] }, output: {}, grid: {}, load: {}, battery: { voltage, current: 10 } });
  const volts = (list) => withInverters({ state: {}, aggregate: {} }, { inverters: list }).aggregate.battVoltage;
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
