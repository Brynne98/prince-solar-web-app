#!/usr/bin/env node
// SOLAR-794 A: one fixture (scripts/sql/figures-across.sql) gives the same figure in the app, the
// emails, the export and admin. LOCAL database only, at the newest migration (STATE_DB_URL), rolled back.
// Each figure is printed as each place prints it (figures.ts energyParts, moneyText and pctParts, one
// set for the app and the emails since SOLAR-794), read back to a number, and compared.
//   yesterday   the app's today at 23:59:59, the app's day row after midnight, the emails' day and
//               span of one day; the export's kWh columns added up, to the app's day within their rounding
//   week, month, year   the app's period after midnight against the emails' span to yesterday
//   past day    (SOLAR-715) yesterday's Where it went totals the day row, its rows add up to them; its
//               battery in and out after midnight are today's at 23:59:59 (the inverters' counters)
//   Equipment   (SOLAR-715) each inverter's solar and home today add up to the page's; one inverter's is it
//   lifetime    the app's after midnight against the inverters' own counters, each where every
//               inverter has one, else the emails' span from the first day (the emails show no
//               lifetime; SOLAR-795)
//   screens     both answers drawn on Overview, Solar, Home and Grid, every period: each screen
//               shows the answer's figure, so a screen reading any other source fails (SOLAR-795)
// It includes a month the plant has only as the brand's month row (audit item 3, SOLAR-790): one rule
// for it, in plants.period_figures, for the app and the emails.
// Admin shows no energy or money figure today: a function of its that reads one fails here, so it
// joins the comparison when it does.
//   STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres node scripts/figures-across.mjs
// Exit 0: every figure the same everywhere. Exit 1: one differs, a case is missing, or the run failed.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { REPO, psql } from './local-db.mjs';
import { browser, closeApp, drawTab, loadApp } from './app-modules.mjs';

// figures.ts as an ES module (this package is CommonJS, so a .ts here would load as one)
const tmp = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'figures-across-')), 'figures.mts');
fs.copyFileSync(path.join(REPO, 'supabase/functions/_shared/figures.ts'), tmp);
const { energyParts, moneyText, pctParts } = await import(pathToFileURL(tmp).href);
fs.rmSync(path.dirname(tmp), { recursive: true });

const helpers = fs.readFileSync(path.join(REPO, 'scripts/sql/plant-state-journey-tests.sql'), 'utf8')
  .split('-- G1: grid now')[0].replace(/^begin;$/m, '');
const fixture = fs.readFileSync(path.join(REPO, 'scripts/sql/figures-across.sql'), 'utf8');
const r = psql(`begin;\n${helpers}\n${fixture}\nrollback;`, ['-At', '-F', '\t']);
if (r.status !== 0) { console.error(r.stderr.split('\n').filter((l) => /ERROR|CONTEXT|LINE/.test(l)).join('\n') || r.stderr); process.exit(1); }
const rows = r.stdout.split('\n').filter((l) => l.includes('\t')).map((l) => { const i = l.indexOf('\t'); return [l.slice(0, i), JSON.parse(l.slice(i + 1))]; });

// shown text back to a number
const kwh = (v) => { const [n, u] = energyParts(v); return n === '—' ? null : Number(n.replace(/,/g, '')) * (u === 'MWh' ? 1000 : 1); };
// money: "R123.40", "R9,950", "R12.3k" ("," groups, "." is the decimal)
const money = (s) => { const m = s.replace(/[^\d.k-]/g, ''); return Math.round(Number(m.replace(/k$/, '')) * (m.endsWith('k') ? 1000 : 1) * 100) / 100; };
const pct = (v) => (v == null ? null : Number(pctParts(v)[0]));
const app = (f) => f && { pv: kwh(f.pv), load: kwh(f.load), imp: kwh(f.imp), saved: f.saved == null ? null : money(moneyText(f.saved)), independence: pct(f.independence) };
const mail = (e) => e && { pv: kwh(e.made_kwh), load: kwh(e.home_kwh), imp: kwh(e.import_kwh), saved: e.saved_rand == null ? null : money(moneyText(e.saved_rand)), independence: pct(e.independence_pct) };
const kwhOnly = (o) => o && { pv: o.pv, load: o.load, imp: o.imp };

let bad = 0, n = 0, big = { kwh: false, money: false };

// SOLAR-795: an answer as each screen shows it. Overview's cards for each period, and the Solar, Home
// and Grid tiles, against the answer's own figure in the screens' text.
browser();
const ui = await loadApp();
const TILE = { today: 'TODAY', week: 'THIS WEEK', month: 'THIS MONTH', year: 'THIS YEAR', lifetime: 'LIFETIME' };
const word = (v) => (Array.isArray(v) ? v.join('') : v);
function screens(who, ans, rate) {
  const snap = { state: ans, aggregate: ui.aggregate(ans), config: { tariffImport: rate, timezone: ans.tz }, features: { hasBattery: true, hasGrid: true },
    updated: new Date(ans.at * 1000), lastReading: ans.lastTs ? new Date(ans.lastTs * 1000) : null, sync: null, inverters: [] };
  const tiles = Object.fromEntries([['pv', ui.SolarTab], ['load', ui.HomeTab], ['imp', ui.GridTab]].map(([k, T]) =>
    [k, Object.fromEntries(drawTab(T, snap).filter((e) => e.props.label && 'accent' in e.props).map(({ props: p }) => [p.label, p.value + p.unit]))]));
  for (const [period, label] of Object.entries(TILE)) {
    const f = ans.figures?.[period];
    const cards = Object.fromEntries(drawTab(ui.LiveTab, snap, period).filter((e) => e.type === ui.MiniStat).map(({ props: p }) => [p.label, word(p.value)]));
    // Overview's cards share the period's one unit (f.unit, plants.shown_unit); a Solar, Home or Grid
    // tile stands alone, in its own (SOLAR-794)
    const e = (v, unit) => word(ui.fmtEnergyParts(v ?? null, unit));
    const rest = { independence: pctParts(f?.independence).join(''), saved: f?.saved == null ? '—' : ui.fmtMoneySmart(f.saved) };
    same(`${who}, ${period} on Overview`, {
      answer: { pv: e(f?.pv, f?.unit), load: e(f?.load, f?.unit), imp: e(f?.imp, f?.unit), ...rest },
      Overview: { pv: cards.Made, load: cards.Home, imp: cards.Imported, independence: cards.Independence, saved: cards.Saved },
    });
    same(`${who}, ${period} on Solar, Home, Grid`, {
      answer: { pv: e(f?.pv), load: e(f?.load), imp: e(f?.imp), ...rest },
      'Solar, Home, Grid': { pv: tiles.pv[label], load: tiles.load[label], imp: tiles.imp[label], independence: cards.Independence, saved: cards.Saved },
    });
  }
}
const same = (what, places) => {
  n++;
  const [first, ...rest] = Object.entries(places);
  for (const [k, v] of rest) {
    if (JSON.stringify(v) === JSON.stringify(first[1])) continue;
    bad++; console.error(`DIFFERENT  ${what}: ${first[0]} ${JSON.stringify(first[1])}, ${k} ${JSON.stringify(v)}`);
  }
};

const plants = rows.filter(([l]) => l === 'plant').map(([, j]) => j);
if (plants.length !== 3) { console.error(`${plants.length} plants, 3 wanted`); process.exit(1); }
const of = (label, i) => rows.filter(([l]) => l === label)[i]?.[1];
plants.forEach((pl, i) => {
  const late = of('late app', i), mid = of('midnight app', i), email = of('midnight email', i), csv = of('midnight export', i);
  const y = new Date(Date.parse(pl.day + 'T00:00:00Z') - 86_400_000).toISOString().slice(0, 10);
  const who = `${pl.inverters} inverter${pl.inverters > 1 ? 's' : ''}`;
  // yesterday: five places
  const row = (mid.figures?.days ?? []).find((d) => d[0] === y);
  const eday = (email.days ?? []).find((d) => d.period === y);
  const sums = { pv: 0, load: 0, imp: 0 };
  // the file asked for is yesterday alone: every row on that day, 12 cells, the energy ones numbers
  const [head, ...lines] = csv.replace(/\n$/, '').split('\n');
  const HEAD = 'Time,Solar (W),Solar (kWh),Home (W),Home (kWh),From grid (W),From grid (kWh),Battery charging (W),Battery charging (kWh),Battery discharging (W),Battery discharging (kWh),Battery (%)';
  if (head !== HEAD) { bad++; console.error(`DIFFERENT  ${who}: export header ${head}`); }
  let last = '';   // times strictly rising: one row per block
  for (const line of lines) {
    const c = line.split(',');
    const num = (v) => v === '' || Number.isFinite(Number(v));   // a blank: that part not read in the block
    if (c.length !== 12 || !c[0].startsWith(y) || !(c[0] > last) || [1, 2, 3, 4, 5, 6].some((k) => c[k] === '') || !c.slice(1).every(num)) {
      bad++; console.error(`DIFFERENT  ${who}: export row ${line}`); continue;
    }
    last = c[0];
    sums.pv += Number(c[2]); sums.load += Number(c[4]); sums.imp += Number(c[6]);   // the kWh columns, added up as an owner would
  }
  if (late.day !== y) { bad++; console.error(`${who}: the 23:59:59 build is on ${late.day}, not ${y}`); }
  same(`${who}, yesterday`, {
    'app today at 23:59:59': app(late.figures?.today),
    'emails, the day': mail(email.yesterday),
  });
  same(`${who}, yesterday's kWh`, {
    'app today at 23:59:59': kwhOnly(app(late.figures?.today)),
    'app day row': row && { pv: kwh(row[1]), load: kwh(row[2]), imp: kwh(row[3]) },
    'emails, day bars': eday && { pv: kwh(eday.pv_kwh), load: kwh(eday.load_kwh), imp: kwh(eday.imp_kwh) },
  });
  // the export's kWh columns add up to the day's figure, within 0.0001 kWh (the rows are steps in a rounded running total) and 0.005 kWh more (the answer's two decimals before SOLAR-840):
  // rounded again to the app's tenth, a sum on a .x5 edge can land on either side
  n++;
  for (const k of ['pv', 'load', 'imp']) {
    const want = late.figures?.today?.[k], off = Math.abs(sums[k] - want);
    if (want == null || !lines.length || !(off <= 0.0051 + 1e-9)) { bad++; console.error(`DIFFERENT  ${who}, yesterday's ${k}: export adds up to ${sums[k].toFixed(3)} kWh in ${lines.length} rows, the app has ${want}`); }
  }
  for (const k of ['week', 'month', 'year', 'lifetime']) {
    const a = app(mid.figures?.[k]);
    if (k !== 'lifetime') same(`${who}, ${k}`, { 'app after midnight': a, 'emails, to yesterday': mail(email[k]) });
    if (a?.pv >= 1000 && a.pv < 10000) big.kwh = true;
    if ([a?.pv, a?.load, a?.imp].some((v) => v >= 10000)) big.mwh = true;
    if (a?.saved >= 1000 && a.saved < 10000) big.rand = true;
    if (a?.saved >= 10000) big.money = true;
  }
  const rows = mail(email.lifetime), c = email.counters || [];
  if (c.some((v) => v != null)) big.counters = true;
  if (c.some((v) => v == null) && c.some((v) => v != null)) big.mixed = true;
  same(`${who}, lifetime`, {
    'app after midnight': kwhOnly(app(mid.figures?.lifetime)),
    'counters, else the rows': { pv: c[0] != null ? kwh(c[0]) : rows.pv, load: c[1] != null ? kwh(c[1]) : rows.load, imp: c[2] != null ? kwh(c[2]) : rows.imp },
  });
  // SOLAR-715: yesterday's Where it went (Solar, Home and Grid on a past day) totals the day row
  const where = of('midnight where', i), eq = of('equipment', i)?.list, eqApp = of('equipment', i)?.app;
  same(`${who}, yesterday's Where it went`, {
    'app day row': row && { pv: kwh(row[1]), load: kwh(row[2]), imp: kwh(row[3]), exp: kwh(row[4]) },
    'Where it went': where && { pv: kwh(where.total?.solar), load: kwh(where.total?.home), imp: kwh(where.total?.grid), exp: kwh(where.total?.out) },
  });
  // ... and its rows add up to its totals as shown
  same(`${who}, yesterday's Where it went rows`, {
    totals: where && ['solar', 'home', 'grid', 'out'].map((c) => kwh(where.total?.[c])),
    rows: where && ['solar', 'home', 'grid', 'out'].map((c) => kwh((where[c] || []).reduce((t, r) => t + kwh(r[1]), 0))),
  });
  // battery in and out: today at 23:59:59 is the day row after midnight (the inverters' counters, both)
  same(`${who}, yesterday's battery`, {
    'app today at 23:59:59': { chg: kwh(late.figures?.today?.chg), dischg: kwh(late.figures?.today?.dischg) },
    'app day row': row && { chg: kwh(row[5]), dischg: kwh(row[6]) },
  });
  if (pl.inverters === 2 && late.figures?.today?.dischg === 0.2) big.battCounters = true;
  // Equipment's inverter rows add up to the page's figure; one inverter's is it
  const invs = eq?.inverters ?? [];
  if (eqApp?.day !== y || !(eqApp?.figures?.today?.pv > 0)) { bad++; console.error(`${who}: Equipment's answer is not D-1's with solar`); }
  same(`${who}, Equipment's inverter rows`, {
    'the page': { pv: kwh(eqApp?.figures?.today?.pv), load: kwh(eqApp?.figures?.today?.load), rows: pl.inverters },
    'its rows': { pv: kwh(invs.reduce((t, x) => t + kwh(x.pv?.today), 0)), load: kwh(invs.reduce((t, x) => t + kwh(x.load?.today), 0)), rows: invs.length },
  });
  for (const [when, ans] of [['23:59:59', late], ['midnight', mid]]) screens(`${who} at ${when}`, ans, email.rate);
});
if (!big.battCounters) { bad++; console.error('no plant with battery day counters: the fixture lost that case'); }
if (!big.counters) { bad++; console.error('no plant with lifetime counters: the fixture lost that case'); }
if (!big.mixed) { bad++; console.error('no lifetime with one total from the rows beside counters: the fixture lost that case'); }
// the fixture's own cases, so a change to it can't quietly drop one
if (!big.kwh) { bad++; console.error('no figure from 1,000 to 9,999 kWh: the fixture lost that case'); }
if (!big.mwh) { bad++; console.error('no figure of 10,000 kWh or more: the fixture lost that case'); }
if (!big.rand) { bad++; console.error('no figure from R1,000 to R9,999: the fixture lost that case'); }
if (!big.money) { bad++; console.error('no figure of R10,000 or more: the fixture lost that case'); }

// admin shows no figure: none of its functions reads one
const ADMIN = 'supabase/schemas/functions';
for (const s of fs.readdirSync(path.join(REPO, ADMIN))) for (const f of fs.readdirSync(path.join(REPO, ADMIN, s)).filter((x) => /^admin_/.test(x))) {
  const t = fs.readFileSync(path.join(REPO, ADMIN, s, f), 'utf8').replace(/--[^\n]*/g, '');
  if (/day_energy|period_figures|now_figures|plant_energy|shown_kwh|answer\s*->\s*'(figures|today)'/.test(t)) {
    bad++; console.error(`${s}/${f} reads a figure: add admin's view of it to scripts/figures-across.mjs`);
  }
}
console.log(`${n} figure groups on 3 plants (1, 2, 3 inverters): ${bad ? bad + ' different' : 'the same in the app, emails and export; admin shows none'}`);
await closeApp();
process.exit(bad ? 1 : 0);
