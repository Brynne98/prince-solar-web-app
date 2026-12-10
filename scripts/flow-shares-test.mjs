#!/usr/bin/env node
// SOLAR-885: Power flow's share bars as the server works them out (plants.flow_shares; were flow.jsx's),
// against the app's own working before. LOCAL database only, at the newest migration (STATE_DB_URL).
//   STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres node scripts/flow-shares-test.mjs
// Exit 0: every rule holds. Exit 1: one fails, or the run failed.
import { psql } from './local-db.mjs';

let failed = 0;
const eq = (name, got, want) => {
  if (JSON.stringify(got) === JSON.stringify(want)) return;
  failed += 1; console.log('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};
const q = (sql) => {
  const r = psql(sql, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr);
  return r.stdout.trim();
};
const lit = (o) => `'${JSON.stringify(o ?? {}).replace(/'/g, "''")}'::jsonb`;

// the app's own working before SOLAR-885 (flow.jsx PowerFlow and splitFoot, v0.78.96), the reference;
// every part above 0 W counts since SOLAR-906
function appShares(live, { batt = true, grid = true, gridOff = false, dir = 'idle' } = {}) {
  const agg = { pvNow: live.pv ?? null, loadNow: live.load ?? null, battPower: live.batt != null ? Math.abs(live.batt) : null, gridPower: live.grid ?? null };
  const off = grid && gridOff;
  const gridImport = !off && agg.gridPower > 0 ? agg.gridPower : 0;
  const gridExport = !off && agg.gridPower < 0 ? -agg.gridPower : 0;
  const battIn = batt && dir === 'discharging' ? agg.battPower : 0;
  const gridIn = grid ? gridImport : 0;
  const solarIn = Math.max(0, Math.min(agg.pvNow, agg.loadNow - battIn - gridIn));
  const sunToHome = Math.max(0, agg.loadNow - battIn - gridIn);
  const sunToBatt = batt && dir === 'charging' ? agg.battPower : 0;
  const sunOut = sunToHome + sunToBatt + gridExport;
  const sunScale = sunOut > agg.pvNow ? agg.pvNow / sunOut : 1;
  const foot = (parts) => {
    const on = parts.filter(p => p[1] > 1e-6); // SOLAR-906: no watt cut (was > 5 W); float leftovers out
    const total = on.reduce((a, p) => a + p[1], 0);
    const exact = on.map(p => p[1] / total * 100);
    const pct = exact.map(Math.floor);
    let left = 100 - pct.reduce((a, v) => a + v, 0);
    exact.map((v, i) => i).sort((a, b) => (exact[b] - pct[b]) - (exact[a] - pct[a])).forEach(i => { if (left > 0) { pct[i]++; left--; } });
    return on.map((p, i) => [p[0], pct[i]]);
  };
  return {
    sun: foot([['home', sunToHome * sunScale], ['battery', sunToBatt * sunScale], ['grid', gridExport * sunScale]]),
    home: foot([['solar', solarIn], ['battery', battIn], ['grid', gridIn]]),
  };
}

const named = [
  ['sunny, charging, exporting', { pv: 5200, load: 900, batt: 3100, grid: -1200 }, { dir: 'charging' }],
  ['night on the battery', { pv: 0, load: 640, batt: -640, grid: 0 }, { dir: 'discharging' }],
  ['importing at dusk', { pv: 30, load: 1500, batt: 0, grid: 1470 }, {}],
  ['readings above solar shrink alike', { pv: 1000, load: 900, batt: 400, grid: -300 }, { dir: 'charging' }],
  ['a three-way tie', { pv: 300, load: 100, batt: 100, grid: -100 }, { dir: 'charging' }],
  ['grid off', { pv: 200, load: 800, batt: -300, grid: 300 }, { dir: 'discharging', gridOff: true }],
  ['no battery', { pv: 2000, load: 900, batt: 500, grid: -1100 }, { batt: false, dir: 'charging' }],
  ['off-grid', { pv: 2000, load: 900, batt: 1100, grid: 50 }, { grid: false, dir: 'charging' }],
  ['no solar reading', { load: 700, grid: 700 }, {}],
  ['nothing read', {}, {}],
  ['solar read below 0, nothing else', { pv: -1, load: 0, batt: 0, grid: 0 }, {}],
  ['solar read below 0', { pv: -3, load: 500, batt: 200, grid: -300 }, { dir: 'charging' }],
  ['parts of 5 W and less count', { pv: 1004, load: 1000, batt: 5, grid: -4 }, { dir: 'charging' }],
  ['fractions', { pv: 1234.5, load: 333.3, batt: 456.7, grid: -444.5 }, { dir: 'charging' }],
];
const rnd = (n) => Math.round(Math.random() * n * 10) / 10;
const dirs = ['charging', 'discharging', 'idle', 'unknown'];
const random = Array.from({ length: 400 }, (_, i) => [`random ${i}`,
  { pv: rnd(8000), load: rnd(6000), batt: rnd(8000) - 4000, grid: rnd(8000) - 4000 },
  { batt: Math.random() > 0.1, grid: Math.random() > 0.1, gridOff: Math.random() > 0.8, dir: dirs[i % 4] }]);
const cases = [...named, ...random];
const rows = cases.map(([, live, o], i) => `(${i}, ${lit(live)}, ${o.batt !== false}, ${o.grid !== false}, ${!!o.gridOff}, '${o.dir || 'idle'}')`).join(',\n');
const got = JSON.parse(q(`select json_agg(plants.flow_shares(l, b, g, f, d) order by i) from (values ${rows}) v(i, l, b, g, f, d)`));
// SOLAR-906: a tiny home's sources, each its share however small
const tiny = JSON.parse(q(`select json_agg(plants.flow_shares(l, true, true, false, 'idle') order by i) from (values
  (1, '{"pv": 5, "load": 10, "batt": 0, "grid": 5}'::jsonb), (2, '{"pv": 4, "load": 10, "batt": 0, "grid": 6}'::jsonb)) v(i, l)`));
const noise = JSON.parse(q(`select plants.flow_shares('{"pv": 500, "load": 10.3, "batt": -10, "grid": 0.3}'::jsonb, true, true, false, 'discharging')`));
eq('SOLAR-906 5 W solar + 5 W grid', tiny[0].home, [['solar', 50], ['grid', 50]]);
eq('SOLAR-906 4 W solar + 6 W grid', tiny[1].home, [['solar', 40], ['grid', 60]]);
eq('SOLAR-906 float leftover is no part', noise.home, [['battery', 97], ['grid', 3]]);
cases.forEach(([name, live, o], i) => {
  const want = appShares(live, o);
  eq(name, got[i], want);
  for (const bar of ['sun', 'home']) if (got[i][bar].length) eq(name + ' ' + bar + ' totals 100', got[i][bar].reduce((a, p) => a + p[1], 0), 100);
});

if (failed) { console.log(`${failed} failed`); process.exit(1); }
console.log(`ok   ${cases.length} share cases match the app's working`);
