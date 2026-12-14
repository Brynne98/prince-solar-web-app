// SOLAR-1006: the Live power-flow sentence names what is measured, with no thresholds (non-zero
// power is real, SOLAR-628), on the cases at each edge. Runs on the app's modules (app-modules.mjs).
//   node scripts/flow-sentence-test.mjs        exit 1 on any failure
import { browser, closeApp, loadApp } from './app-modules.mjs';

browser();
const { PowerFlow } = await loadApp();
const say = (agg, more = {}) => {
  globalThis.reactStub = { useState: (v) => [typeof v === 'function' ? v() : v, () => {}], useEffect() {}, useLayoutEffect() {},
    useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f };
  const text = (el) => el == null || el === false ? '' : typeof el !== 'object' ? String(el)
    : Array.isArray(el) ? el.map(text).join('') : text(el.props?.children);
  const find = (el) => {
    if (Array.isArray(el)) { for (const e of el) { const f = find(e); if (f) return f; } return null; }
    if (!el?.props) return null;
    return el.props.className === 'flow-narrative' ? el : find(el.props.children);
  };
  try {
    const n = find(PowerFlow({ agg, features: {}, inverters: 1, total: 1, reserve: 20, ...more }));
    return n ? text(n.props.children).replace(/\s+/g, ' ').trim() : null;
  } finally { delete globalThis.reactStub; }
};
const A = (pv, load, batt, battState, grid, gridPresent = true) => ({ pvNow: pv, loadNow: load, battPower: batt, battState, gridPower: grid, gridPresent, soc: 60 });

const cases = [
  ['480 W solar, 500 W home, 20 W import', A(480, 500, 0, 'idle', 20), 'Solar and the grid are powering the home.'],
  ['49 W discharge', A(0, 49, 49, 'discharging', 0), 'Your battery is powering the home.'],
  ['1 W solar, the rest from the grid', A(1, 500, 0, 'idle', 499), 'Solar and the grid are powering the home.'],
  ['30 W import only', A(0, 30, 0, 'idle', 30), 'Using power from the grid.'],
  ['solar covers the home exactly', A(500, 500, 0, 'idle', 0), 'Solar is covering the home.'],
  ['solar charges and exports', A(3000, 500, 1000, 'charging', -1500), 'Solar is covering the home, charging the battery and sending power to the grid.'],
  ['solar charges', A(2000, 500, 1500, 'charging', 0), 'Solar is covering the home and charging the battery.'],
  ['10 W export', A(510, 500, 0, 'idle', -10), 'Solar is covering the home and sending power to the grid.'],
  ['solar, battery and grid', A(200, 800, 300, 'discharging', 300), 'Solar, your battery and the grid are powering the home.'],
  ['solar and battery', A(300, 600, 300, 'discharging', 0), 'Solar and your battery are powering the home.'],
  ['battery and grid at night', A(0, 800, 300, 'discharging', 500), 'Your battery and the grid are powering the home.'],
  ['battery exports at night', A(0, 300, 1200, 'discharging', -900), 'Your battery is powering the home and sending power to the grid.'],
  ['nothing moving', A(0, 0, 0, 'idle', 0), null],
  ['grid off, battery', A(0, 400, 400, 'discharging', 0, false), 'Your battery is powering the home.'],
  // Neon's review: charging with nothing feeding the home, a home at 0 W, a battery whose direction isn't known
  ['charging from an unmeasured source', A(0, 300, 1000, 'charging', 0), 'Charging the battery.'],
  ['home at 0 W, solar charges', A(1500, 0, 1500, 'charging', 0), 'Solar is charging the battery.'],
  ['home at 0 W, grid charges', A(0, 0, 1500, 'charging', 1500), 'The grid is charging the battery.'],
  ['home at 0 W, solar and grid charge', A(500, 0, 1500, 'charging', 1000), 'Solar and the grid are charging the battery.'],
  ['home at 0 W, solar and battery export', A(500, 0, 500, 'discharging', -1000), 'Solar and your battery are sending power to the grid.'],
  ['home at 0 W, solar charges and exports', A(2000, 0, 1500, 'charging', -500), 'Solar is charging the battery and sending power to the grid.'],
  ['home at 0 W, battery exports', A(0, 0, 500, 'discharging', -500), 'Your battery is sending power to the grid.'],
  ['home at 0 W, nothing else', A(800, 0, 0, 'idle', 0), null],
  ['solar under the home, battery unknown', A(200, 800, 600, 'unknown', 0), 'Solar is powering the home.'],
];
let failed = 0;
for (const [name, agg, want] of cases) {
  const got = say(agg);
  if (got !== want) { failed++; console.log(`FAIL ${name}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`); }
}
const wall = say(A(0, 400, 400, 'discharging', 0, false), { wall: true, battInfo: '3h 40m to empty' });
if (wall !== 'The grid is off. Your battery is powering the home, with about 3h 40m to reserve.') { failed++; console.log('FAIL wall, grid off: got ' + JSON.stringify(wall)); }
const noBatt = say(A(300, 800, 0, null, 500), { features: { hasBattery: false } });
if (noBatt !== 'Solar and the grid are powering the home.') { failed++; console.log('FAIL no battery: got ' + JSON.stringify(noBatt)); }
// no grid on this plant: its meter's reading is never named
const noGrid = [say(A(500, 500, 0, 'idle', 20, false), { features: { hasGrid: false } }), say(A(500, 500, 0, 'idle', -20, false), { features: { hasGrid: false } })];
if (noGrid.some((s) => s !== 'Solar is covering the home.')) { failed++; console.log('FAIL no grid: got ' + JSON.stringify(noGrid)); }
// grid off: the time to reserve stays when solar helps the battery
const wallBoth = say(A(400, 1200, 800, 'discharging', 0, false), { wall: true, battInfo: '3h 40m to empty' });
if (wallBoth !== 'The grid is off. Solar and your battery are powering the home, with about 3h 40m to reserve.') { failed++; console.log('FAIL wall, solar and battery: got ' + JSON.stringify(wallBoth)); }
await closeApp();
console.log(failed ? `flow sentence: ${failed} failed` : `flow sentence: ${cases.length + 4} cases passed`);
process.exit(failed ? 1 : 0);
