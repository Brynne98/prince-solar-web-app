#!/usr/bin/env node
// SOLAR-800: Where it went on Solar, Home and Grid, as the server rounds it (plants.day_shares; was
// the app's dayShares, SOLAR-714). LOCAL database only, at the newest migration (STATE_DB_URL).
//   STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres node scripts/day-shares-test.mjs
// Exit 0: every rule holds. Exit 1: one fails, or the run failed.
import { psql } from './local-db.mjs';

const ALL = { batt: true, grid: true };
const KEYS = ['pvHome', 'pvBatt', 'pvGrid', 'battHome', 'battGrid', 'gridHome', 'gridBatt'];
const TOTS = ['pv', 'load', 'imp', 'exp', 'chg', 'dischg'];
// every case is asked for in one query: [raw flows, totals, has] → the server's shares
function shares(cases) {
  const lit = (o) => `'${JSON.stringify(o ?? {}).replace(/'/g, "''")}'::jsonb`;
  const rows = cases.map(([raw, tot, has = ALL], i) => `(${i}, ${lit(raw)}, ${lit(tot)}, ${has.batt}, ${has.grid})`).join(',\n');
  const r = psql(`select json_agg(plants.day_shares(f, t, b, g) order by i) from (values ${rows}) v(i, f, t, b, g)`, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr);
  return JSON.parse(r.stdout);
}

let failed = 0;
const eq = (name, got, want) => {
  if (JSON.stringify(got) === JSON.stringify(want)) return;
  failed += 1; console.log('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};
const rowsOf = (sh, card) => sh[card].filter(d => d[1] >= 0.05).map(d => [d[0], d[1]]);
const rowOf = (sh, card, name) => (sh[card].find(d => d[0] === name) || [])[1] || 0;
// a total as shown, in tenths, in energyParts' steps (SOLAR-794): 0.1 kWh, whole from 1,000, 0.1 MWh from 10,000
const shownT = (v) => { let t = Math.round(v * 10); if (t >= 10000) t = Math.round(t / 10) * 10; if (t >= 100000) t = Math.round(t / 1000) * 1000; return t; };
const t10 = (v) => Math.round(v * 10);
// every rule at once: rows add up to the total shown, no set of flows above the day's figure,
// a shared flow the same on every card
function valid(name, [, tot], sh) {
  for (const [card, key] of [['solar', 'pv'], ['home', 'load'], ['grid', 'imp'], ['out', 'exp']]) {
    if (sh[card].some(d => d[1] < 0)) eq(name + ' ' + card + ' has no row below 0', false, true);
    if (tot[key] != null && tot[key] >= 0) eq(name + ' ' + card + ' adds up', sh[card].reduce((t, d) => t + t10(d[1]), 0), shownT(tot[key]));
  }
  for (const [key, rows] of [['chg', [['solar', 'Battery'], ['grid', 'Battery']]], ['dischg', [['home', 'Battery'], ['out', 'Battery']]]])
    if (tot[key] != null && tot[key] >= 0) eq(name + ' ' + key + ' not passed', rows.reduce((t, [c, n]) => t + t10(rowOf(sh, c, n)), 0) <= shownT(tot[key]), true);
  eq(name + ' one flow, one figure', [rowOf(sh, 'solar', 'Home'), rowOf(sh, 'solar', 'Grid'), rowOf(sh, 'home', 'Grid')],
    [rowOf(sh, 'home', 'Solar'), rowOf(sh, 'out', 'Solar'), rowOf(sh, 'grid', 'Home')]);
}

const named = [
  // 538820 on 30 Nov: solar into the battery read 14.8 against 14.7 charged, solar to the home 20.3 on Solar against 20.1 on Home
  ['538820 30 Nov', [{ pvHome: 20.107, pvBatt: 14.709, pvGrid: 1.131, battHome: 8.904, battGrid: 1.585, gridHome: 0, gridBatt: 0 },
    { pv: 36.06, load: 29.04, chg: 14.72, dischg: 10.58, imp: 0, exp: 2.71 }]],
  ['today, Power flow\'s figures', [{ pvHome: 20.4, pvBatt: 12.9, pvGrid: 2.1, battHome: 8.2, battGrid: 0.5, gridHome: 0.3, gridBatt: 0 },
    { pv: 36.06, load: 28.91, imp: 0, exp: 2.69, chg: 14.7, dischg: 10.4 }]],
  ['a rounding tie', [{ pvHome: 0.1, pvBatt: 0.1 }, { pv: 0.15 }]],
  ['a past day with no counter', [{ pvHome: 4 }, {}]],
  ['hidden rows', [{ pvHome: 1, pvBatt: 1, pvGrid: 1 }, { pv: 3 }, { batt: false, grid: true }]],
  ['a cap leaves solar with no flow', [{ pvHome: 3 }, { pv: 3, load: 2 }]],
  ['every cap at 0', [{ pvHome: 0.5, pvBatt: 0.5 }, { pv: 1, load: 0, chg: 0 }]],
  ['sent out', [{ pvGrid: 1, battGrid: 2 }, { exp: 3, dischg: 1 }]],
  ['1004.96 kWh', [{ pvHome: 1004.96 }, { pv: 1004.96, load: 1004.96 }]],
  ['no readings', [{}, { pv: 3 }]],
  ['no readings, bigger load', [{}, { pv: 3, load: 5 }]],
  ['no readings, sent out', [{}, { exp: 3, dischg: 4 }]],
  ['2,010 kWh', [{ pvHome: 1005, pvBatt: 1005 }, { pv: 2010 }]],
  // Sol: a near tie goes as the app's doubles had it (0.06 * 10 and 0.36 * 10 both off by 1e-16)
  ['a near tie', [{ pvHome: 0.06, pvBatt: 0.36 }, { pv: 0.42 }]],
  // Sol: a negative counter is no total, as the app had it: the measured flow stays
  ['a negative total', [{ pvHome: 2 }, { pv: 2, load: -0.1 }]],
];
let seed = 7;
const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
const maybe = (v) => (rnd() < 0.15 ? undefined : rnd() < 0.1 ? 0 : v);
const random = Array.from({ length: 3000 }, () => {
  const big = rnd() < 0.1 ? 200 : 1;
  return [Object.fromEntries(KEYS.map(k => [k, rnd() < 0.1 ? 0 : rnd() * 10 * big])),
    Object.fromEntries(TOTS.map(k => [k, maybe(rnd() * 25 * big)])), { batt: rnd() > 0.1, grid: rnd() > 0.1 }];
});
const all = [...named.map(n => n[1]), ...random];
const got = shares(all);
const by = Object.fromEntries(named.map(([n], i) => [n, got[i]]));
all.forEach((c, i) => valid(i < named.length ? named[i][0] : 'random ' + i, c, got[i]));

eq('538820 solar', rowsOf(by['538820 30 Nov'], 'solar'), [['Home', 20.1], ['Battery', 14.7], ['Grid', 1.1], ['Not measured', 0.2]]);
eq('538820 home', rowsOf(by['538820 30 Nov'], 'home'), [['Solar', 20.1], ['Battery', 8.9]]);
eq('538820 out', rowsOf(by['538820 30 Nov'], 'out'), [['Solar', 1.1], ['Battery', 1.6]]);
const t = by['today, Power flow\'s figures'].total;
eq('today: the totals Power flow prints', [t.solar, t.home, t.grid, t.out], [36.1, 28.9, 0, 2.7]);
eq('a total on a rounding tie: the rows add to the figure printed', by['a rounding tie'].total.solar, 0.2);
eq('a past day with no counter keeps its measured split', rowsOf(by['a past day with no counter'], 'solar'), [['Home', 4]]);
eq('hidden rows take nothing and count for nothing', rowsOf(by['hidden rows'], 'solar'), [['Home', 1], ['Grid', 1], ['Not measured', 1]]);
eq('a cap leaves 1.0 of solar with no flow: a row of its own', rowsOf(by['a cap leaves solar with no flow'], 'solar'), [['Home', 2], ['Not measured', 1]]);
eq('every cap at 0: still 1.0 of rows', rowsOf(by['every cap at 0'], 'solar'), [['Not measured', 1]]);
eq('sent out 3.0: the rows add up', rowsOf(by['sent out'], 'out'), [['Solar', 1], ['Battery', 1], ['Not measured', 1]]);
eq('1004.96 kWh: the row is the total', rowOf(by['1004.96 kWh'], 'solar', 'Home'), by['1004.96 kWh'].total.solar);
eq('no readings: all Not measured', rowsOf(by['no readings'], 'solar'), [['Not measured', 3]]);
eq('... with a bigger load', rowsOf(by['no readings, bigger load'], 'solar'), [['Not measured', 3]]);
eq('... and for Sent out', rowsOf(by['no readings, sent out'], 'out'), [['Not measured', 3]]);
eq('2,010 kWh as two rows, no Not measured', rowsOf(by['2,010 kWh'], 'solar').map(r => r[0]), ['Home', 'Battery']);
eq('a negative total keeps the measured flow', rowsOf(by['a negative total'], 'home'), [['Solar', 2]]);
eq('a near tie: Home 0.1, Battery 0.3, as the app had it', rowsOf(by['a near tie'], 'solar'), [['Home', 0.1], ['Battery', 0.3]]);

console.log(`${all.length} Where it went cases, ${failed} failed`);
process.exit(failed ? 1 : 0);
