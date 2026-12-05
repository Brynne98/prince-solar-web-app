// A trend badge with no change shows flat: "0", no arrow, no colour. The server sends 0 when the
// shown figures match (SOLAR-729). Any other change keeps its arrow, however small.
//   node scripts/trend-badge-test.mjs        exit 1 on any failure
import { browser, loadApp } from './app-modules.mjs';

browser();
const { TrendBadge, fmtRandSmart } = await loadApp();
const text = (el) => el == null ? '' : typeof el !== 'object' ? String(el) : [].concat(el.props.children).map(text).join('');
const show = (t, o = {}) => { const el = TrendBadge({ t, ...o }); return el && [el.props.className, text(el)]; };
let bad = 0, n = 0;
const eq = (name, got, want) => {
  n++;
  if (JSON.stringify(got) === JSON.stringify(want)) return;
  bad++; console.error('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};
const pct = (v) => ({ as: 'pct', pct: v }), delta = (v) => ({ as: 'delta', delta: v });

eq('pct 0.03 flat', show(pct(0.03)), ['trend-badge flat', '0%']);
eq('pct -0.1 still shows', show(pct(-0.1)), ['trend-badge bad', '▼ 0.1%']);
eq('pct -0.1 inverted', show(pct(-0.1), { invert: true }), ['trend-badge good', '▼ 0.1%']);
eq('pct 12', show(pct(12)), ['trend-badge good', '▲ 12%']);
// 1 Dec, plant 538820: 0.0 kWh imported both days. The server compares the shown figures
// (SOLAR-729), so it sends 0 and the badge is flat
eq('0.0 against 0.0 kWh flat', show({ as: 'pct', pct: 0, delta: 0, prev: 0 }, { invert: true }), ['trend-badge flat', '0%']);
eq('kWh from nothing shows', show({ as: 'delta', pct: null, delta: 0.1, prev: 0 }, { invert: true }), ['trend-badge bad', '▲ 0.1 kWh']);
eq('money 3 shows', show(delta(3), { deltaFmt: fmtRandSmart }), ['trend-badge good', '▲ ' + fmtRandSmart(3)]);
// Saved's % is the shown kWh's (SOLAR-754): R 5 both times with Home up 1.9% shows Home's %; over
// 200% with R 0 both times the amount is R 0, flat
eq('same rand, a % of its own', show({ as: 'pct', pct: 1.9, delta: 0, prev: 5 }, { deltaFmt: fmtRandSmart }), ['trend-badge good', '▲ 2%']);
eq('same rand, an amount: flat', show({ as: 'delta', pct: 300, delta: 0, prev: 0 }, { deltaFmt: fmtRandSmart }), ['trend-badge flat', fmtRandSmart(0)]);
eq('none', show({ none: true }), null);
// one formatter for the app and the emails (figures.ts, SOLAR-794); until the owner picks one form
// (ONE_FORM) the app prints what it did: the currency's locale, thousands from R10,000, kWh never MWh
const zar = (dp, v) => new Intl.NumberFormat('en-ZA', { style: 'currency', currency: 'ZAR', minimumFractionDigits: dp, maximumFractionDigits: dp }).format(v).replace(/^R\s+/, 'R');
eq('kWh change from 1,000 stays kWh, as before', show(delta(1250)), ['trend-badge good', '▲ 1250 kWh']);
eq('money as before', [fmtRandSmart(9950), fmtRandSmart(57.4), fmtRandSmart(12300)], [zar(0, 9950), zar(0, 57.4), zar(1, 12.3) + 'k']);

console.log(`${n} badge checks, ${bad} failed`);
process.exit(bad ? 1 : 0);
