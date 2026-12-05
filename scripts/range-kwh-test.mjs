// SOLAR-801: one helper for a dragged range's kWh and one card for it, used by both day charts.
//   node scripts/range-kwh-test.mjs        exit 1 on any failure
import { browser, closeApp, loadApp } from './app-modules.mjs';

browser();
const { rangeKwh, RangeTip } = await loadApp();
let bad = 0, n = 0;
const eq = (name, got, want) => {
  n++;
  if (JSON.stringify(got) === JSON.stringify(want)) return;
  bad++; console.error('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};
const r2 = ([a, b]) => [Math.round(a * 1000) / 1000, Math.round(b * 1000) / 1000];
// 5-minute points: 1,200 W for 5 min is 0.1 kWh
const pts = [{ t: 0, w: 1200 }, { t: 5, w: -600 }, { t: 10, w: null }, { t: 15, w: 2400 }];
eq('in and out kept apart', r2(rangeKwh(pts, 0, 3, p => p.w)), [0.3, 0.05]);
eq('a point with no value counts nothing', r2(rangeKwh(pts, 2, 2, p => p.w)), [0, 0]);
eq('the last point counts 5 minutes', r2(rangeKwh(pts, 3, 3, p => p.w)), [0.2, 0]);
eq('a gap counts its length', r2(rangeKwh([{ t: 0, w: 600 }, { t: 60, w: 0 }], 0, 0, p => p.w)), [0.6, 0]);
eq('past the end stops', r2(rangeKwh(pts, 0, 9, p => p.w)), [0.3, 0.05]);
// the card's head: the shared duration words (fmtDuration), not a copy
const head = (t0, t1) => { const el = RangeTip({ t0, t1, onClear() {}, children: null }); return el.props.children[0].props.children[0].props.children.join(''); };
eq('head under an hour', head(360, 395), '06:00 – 06:35 · 35 min');
eq('head over an hour', head(360, 570), '06:00 – 09:30 · 3h 30m');
console.log(`${n} range checks, ${bad} failed`);
await closeApp();
process.exit(bad ? 1 : 0);
