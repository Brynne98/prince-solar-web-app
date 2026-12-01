// A trend badge whose change prints as zero shows flat: "0", no arrow, no colour (SOLAR-728).
// Any change that prints as more than zero keeps its arrow, however small.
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
// 1 Dec, plant 538820: yesterday's import 0, today's 0.03 kWh
eq('kWh 0.03 flat', show(delta(0.03), { invert: true }), ['trend-badge flat', '0 kWh']);
eq('kWh -0.04 flat', show(delta(-0.04)), ['trend-badge flat', '0 kWh']);
eq('kWh 0.05 shows', show(delta(0.05), { invert: true }), ['trend-badge bad', '▲ 0.1 kWh']);
eq('kWh 0 flat', show(delta(0)), ['trend-badge flat', '0 kWh']);
eq('money 0.4 flat', show(delta(0.4), { deltaFmt: fmtRandSmart }), ['trend-badge flat', fmtRandSmart(0)]);
eq('money 3 shows', show(delta(3), { deltaFmt: fmtRandSmart }), ['trend-badge good', '▲ ' + fmtRandSmart(3)]);
// 538820's week Imported: 0.02 -> 0.04 kWh reads +105%, a change that prints as 0.0 kWh
eq('week pct 105 on 0.02 kWh flat', show({ as: 'pct', pct: 105.5, delta: 0.02, prev: 0.02 }, { invert: true }), ['trend-badge flat', '0 kWh']);
eq('week pct 105 on 2 kWh shows', show({ as: 'pct', pct: 105.5, delta: 2.1, prev: 2 }, { invert: true }), ['trend-badge bad', '▲ 106%']);
eq('money pct on R0.40 flat', show({ as: 'pct', pct: 40, delta: 0.4 }, { deltaFmt: fmtRandSmart }), ['trend-badge flat', fmtRandSmart(0)]);
eq('none', show({ none: true }), null);

console.log(`${n} badge checks, ${bad} failed`);
process.exit(bad ? 1 : 0);
