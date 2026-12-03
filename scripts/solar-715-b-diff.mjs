#!/usr/bin/env node
// SOLAR-715 (b) proof, read only: every plant's figures from the one server function
// (plants.now answer.figures and answer.trends) against what the screens and emails work out
// before the switch, at the precision they are shown.
//   old screens: week and month from the day rows of api_energy, year and lifetime from the brand's
//     month rows with this month rebuilt from its days (tabs.jsx periodTotals), independence and
//     saved from those totals, the 30 days' bars from api_trends_daily, trends from now_trends
//   old emails: span_figures over _plant_day_energy for the last finished week and month
// The functions are repeated here as plain SQL (the read-only role may not call them).
//
//   node scripts/solar-715-b-diff.mjs [project-ref]
//
// Prints each figure that would show differently, and a count. Exit 1 on any.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const REF = process.argv[2] || 'pmakzojwhouamawgszrc';

function q(sql) {
  const r = spawnSync('supabase', ['db', 'query', `--remote=${REF}`, '--read-only', '--output-format', 'json', sql], { cwd: REPO, encoding: 'utf8', maxBuffer: 1 << 28 });
  const t = r.stdout || '';
  const j = JSON.parse(t.slice(t.indexOf('{'), t.lastIndexOf('}') + 1));
  if (!j.rows) throw new Error(JSON.stringify(j.error || j).slice(0, 500));
  return j.rows;
}
// plants.slice_coverage's own body, run as plain SQL with its arguments put in (SOLAR-715 c)
const COVER = (() => {
  const f = fs.readFileSync(path.join(REPO, 'supabase/schemas/functions/plants/slice_coverage.sql'), 'utf8');
  return f.slice(f.indexOf('return query') + 12, f.lastIndexOf(';\nend $function$'));
})();
const coverage = (plant, lo, cut) => 'select * from (' + COVER.replace(/\bp_plant\b/g, String(plant)).replace(/\bp_lo\b/g, String(lo)).replace(/\bp_cut\b/g, String(cut)) + ') x(sn, n)';
const J = (v) => (typeof v === 'string' ? JSON.parse(v) : v);
const addDays = (d, n) => new Date(Date.parse(d + 'T00:00:00Z') + n * 86400e3).toISOString().slice(0, 10);
const weekStart = (d) => addDays(d, -((new Date(d + 'T00:00:00Z').getUTCDay() + 6) % 7));
const sameDay = (d, months) => { // d less `months` months, null when that month has no such day
  const [y, m, dd] = d.split('-').map(Number);
  const t = new Date(Date.UTC(y, m - 1 - months, dd));
  return t.getUTCDate() === dd ? t.toISOString().slice(0, 10) : null;
};
const monthsBack = (d, months) => { const [y, m] = d.split('-').map(Number); return new Date(Date.UTC(y, m - 1 - months, 1)).toISOString().slice(0, 10); };

// as shown: kWh to 0.1, MWh to 0.01 from 1,000 kWh (fmtEnergyParts); % whole; money whole rand
const kwh = (k) => { if (k == null || Number.isNaN(k)) return '—'; k = Math.round(k * 10) / 10; return Math.abs(k) >= 1000 ? (Math.round(k / 10) / 100).toFixed(2) + ' MWh' : k.toFixed(1); };
const pctTxt = (v) => (v == null || Number.isNaN(v) ? '—' : String(Math.round(v)));
const money = (v) => (v == null || Number.isNaN(v) ? '—' : Math.abs(v) >= 10000 ? (v / 1000).toFixed(1) + 'k' : String(Math.round(v)));
const indep = (load, imp) => (load > 0 ? Math.max(0, Math.min(100, 100 * (1 - imp / load))) : null);
const badge = (t) => (!t || t.none ? 'none' : ['pv', 'load', 'imp'].map((k) => {
  const x = t[k]; if (!x) return k + ':-';
  const v = x.as === 'delta' ? x.delta : x.pct;
  return k + ':' + x.as + (Math.abs(v) < 0.05 && x.as === 'pct' ? '0' : Math.abs(v) < (x.as === 'delta' ? 10 : 1) ? (Math.sign(v) * Math.abs(v)).toFixed(1) : Math.round(v));
}).join(' '));

const plants = q(`select n.plant, n.answer->>'tz' as tz, n.answer->>'day' as today, n.answer->'today' as td,
                         n.answer->'figures' as fig, n.answer->'trends' as trends, extract(epoch from n.trends_at)::bigint as tat,
                         c.tariff_import as rate
                    from plants.now n left join public.plant_config c on c.plant_id = n.plant
                   order by 1`);
let bad = 0, checks = 0, sliceNone = 0;
const out = [];
const cmp = (p, what, a, b) => { checks++; if (a !== b) { bad++; out.push(`${p} ${what}: before ${a} now ${b}`); } };

for (const p of plants) {
  const d = p.today, z = p.tz.replace(/'/g, "''"), id = p.plant;
  const td = J(p.td), fig = J(p.fig), trends = J(p.trends) || {};
  const from = monthsBack(d, 24);
  const r = q(`with fin as (select e.period as day, e.pv_kwh pv, e.load_kwh ld, e.imp_kwh imp, e.exp_kwh exp
                  from public.plant_energy e where e.plant_id = ${id} and e.bucket = 'day' and e.pv_kwh is not null
                   and e.period >= '${from}' and e.period < '${d}'
                   and e.synced_at >= ((e.period + 1)::timestamp at time zone '${z}')),
      dd as (select g::date as day, extract(epoch from (g::date::timestamp at time zone '${z}'))::bigint lo,
                    extract(epoch from ((g::date + 1)::timestamp at time zone '${z}'))::bigint hi
               from generate_series('${d}'::date - 31, '${d}'::date - 1, interval '1 day') g),
      live as (select dd.day, sum(a.pv_w) / 60000.0 pv, sum(a.load_w) / 60000.0 ld, sum(greatest(a.grid_w, 0)) / 60000.0 imp,
                      sum(greatest(-a.grid_w, 0)) / 60000.0 exp
                 from dd join public.agg_minute a on a.plant_id = ${id} and a.ts >= dd.lo and a.ts < dd.hi group by 1)
    select (select json_agg(fin) from fin) as fin, (select json_agg(live) from live) as live,
           (select json_agg(json_build_object('m', to_char(e.period, 'YYYY-MM'), 'pv', e.pv_kwh, 'ld', e.load_kwh, 'imp', e.imp_kwh, 'exp', e.exp_kwh) order by e.period)
              from public.plant_energy e where e.plant_id = ${id} and e.bucket = 'month') as mon`)[0];
  const fin = new Map((J(r.fin) || []).map((x) => [x.day, x]));
  const live = new Map((J(r.live) || []).map((x) => [x.day, x]));
  const mon = J(r.mon) || [];
  // _plant_day_energy(from, to) as it was: the brand's finished row, else the minutes within 14 days of `to`
  const day = (x, to) => fin.get(x) || (x >= addDays(to, -14) ? live.get(x) : undefined);
  const span = (a, b, to = b) => { const s = { pv: 0, ld: 0, imp: 0, exp: 0, n: 0 }; for (let x = a; x <= b; x = addDays(x, 1)) { const v = day(x, to); if (v) { s.pv += +v.pv || 0; s.ld += +v.ld || 0; s.imp += +v.imp || 0; s.exp += +v.exp || 0; s.n++; } } return s; };
  const now = { pv: td ? +td.pv : 0, ld: td ? +td.load : 0, imp: td ? +td.imp : 0, exp: td ? +td.exp : 0 };
  const add = (a, b) => ({ pv: a.pv + b.pv, ld: a.ld + b.ld, imp: a.imp + b.imp, exp: a.exp + b.exp });

  // periodTotals
  const wk = add(span(weekStart(d), addDays(d, -1), d), now);
  const monthDays = span(d.slice(0, 8) + '01', addDays(d, -1), d);
  const thisMon = mon.length && mon[mon.length - 1].m === d.slice(0, 7) ? mon[mon.length - 1] : null;
  const mo = !monthDays.n && thisMon ? Object.fromEntries(['pv', 'ld', 'imp', 'exp'].map((k) => [k, Math.max(+thisMon[k] || 0, now[k])])) : add(monthDays, now);
  const sumMon = (rows) => rows.filter((x) => x !== thisMon).reduce((s, x) => ({ pv: s.pv + (x.pv == null ? NaN : +x.pv), ld: s.ld + (x.ld == null ? NaN : +x.ld), imp: s.imp + (x.imp == null ? NaN : +x.imp), exp: s.exp + (x.exp == null ? NaN : +x.exp) }), { pv: 0, ld: 0, imp: 0, exp: 0 });
  const yr = add(sumMon(mon.filter((x) => x.m.startsWith(d.slice(0, 4)))), mo);
  const lf = add(sumMon(mon), mo);
  // before the release only the emails have their new figures
  if (fig) for (const [k, o] of [['week', wk], ['month', mo], ['year', yr], ['lifetime', lf]]) {
    const n = fig[k];
    cmp(id, k + ' made', kwh(o.pv), kwh(+n.pv)); cmp(id, k + ' home', kwh(o.ld), kwh(+n.load));
    cmp(id, k + ' imported', kwh(o.imp), kwh(+n.imp)); cmp(id, k + ' exported', kwh(o.exp), kwh(+n.exp));
    cmp(id, k + ' independence', pctTxt(indep(o.ld, o.imp)), pctTxt(n.independence));
    if (p.rate > 0) cmp(id, k + ' saved', money(Math.max(0, o.ld - o.imp) * p.rate), money(n.saved));
  }
  // the 30 days' bars: the 29 before today, today the live figure
  const bars = new Map(((fig && fig.days) || []).map((x) => [x[0], x]));
  if (fig) for (let x = addDays(d, -29); x < d; x = addDays(x, 1)) {
    const o = day(x, d), n = bars.get(x);
    if (!o && !n) continue;
    cmp(id, x + ' bar made', o ? kwh(+o.pv) : 'none', n ? kwh(+n[1]) : 'none');
    cmp(id, x + ' bar home', o ? kwh(+o.ld) : 'none', n ? kwh(+n[2]) : 'none');
    cmp(id, x + ' bar imported', o ? kwh(+o.imp) : 'none', n ? kwh(+n[3]) : 'none');
  }
  if (fig) cmp(id, 'today bar', kwh(now.pv), kwh(+(bars.get(d) || [])[1]));
  // emails: the last finished week and month, made / home / imported / independence
  for (const [a, b] of [[addDays(weekStart(d), -7), addDays(weekStart(d), -1)], [monthsBack(d, 1), addDays(d.slice(0, 8) + '01', -1)]]) {
    const o = span(a, b, b);
    const n = q(`select coalesce(sum(pv), 0) pv, coalesce(sum(load), 0) ld, coalesce(sum(imp), 0) imp from plants.day_energy
                  where plant_id = ${id} and day between '${a}' and '${b}'`)[0];
    cmp(id, `email ${a}..${b} made`, kwh(o.pv), kwh(+n.pv)); cmp(id, `email ${a}..${b} home`, kwh(o.ld), kwh(+n.ld));
    cmp(id, `email ${a}..${b} imported`, kwh(o.imp), kwh(+n.imp));
    cmp(id, `email ${a}..${b} independence`, pctTxt(indep(o.ld, o.imp) ?? 0), pctTxt(indep(+n.ld, +n.imp) ?? 0));
  }
  // trends, at the moment they were worked out: finished days as _plant_day_energy had them, today and
  // the matching slice from the minute rows (plants.slice_energy as plain SQL)
  if (fig && p.tat) {
    const lo = Number(q(`select extract(epoch from ('${d}'::date::timestamp at time zone '${z}'))::bigint as lo`)[0].lo);
    for (const k of ['today', 'week', 'month', 'year']) {
      const nt = trends[k];
      if (!nt) continue;
      const cs = k === 'today' ? d : k === 'week' ? weekStart(d) : k === 'month' ? d.slice(0, 8) + '01' : d.slice(0, 5) + '01-01';
      if (nt.why === 'no-day') { checks++; continue; }
      const pa = k === 'today' ? addDays(d, -1) : k === 'week' ? addDays(d, -7) : sameDay(d, k === 'month' ? 1 : 12);
      const ps = k === 'today' ? addDays(d, -1) : k === 'week' ? addDays(cs, -7) : k === 'month' ? monthsBack(d, 1) : (Number(d.slice(0, 4)) - 1) + '-01-01';
      const sl = q(`with w as (select extract(epoch from ('${pa}'::date::timestamp at time zone '${z}'))::bigint lo,
                                      extract(epoch from (('${pa}'::date + 1)::timestamp at time zone '${z}'))::bigint - 1 hi),
          c as (select w.lo, least(w.lo + (${p.tat} - ${lo}), w.hi) cut from w),
          m as (select a.ts - a.ts % 300 b, count(*)::float8 n, sum(a.pv_w)::float8 pv, sum(a.load_w)::float8 ld, sum(greatest(a.grid_w, 0))::float8 imp
                  from public.agg_minute a, c where a.plant_id = ${id} and a.ts >= c.lo and a.ts <= c.cut group by 1),
          f as (select f.ts b, f.n * k k_n, f.pv_w_avg * f.n * k pv, f.load_w_avg * f.n * k ld, f.grid_in_w_avg * f.n * k imp
                  from public.agg_5m f, c cross join lateral (select least(1.0, (c.cut - c.cut % 60 - f.ts + 60) / 300.0) k) kk
                 where f.plant_id = ${id} and f.ts >= c.lo and f.ts <= c.cut)
        select coalesce(sum(case when coalesce(f.k_n, 0) > coalesce(m.n, 0) then f.pv else m.pv end), 0) / 60000.0 pv,
               coalesce(sum(case when coalesce(f.k_n, 0) > coalesce(m.n, 0) then f.ld else m.ld end), 0) / 60000.0 ld,
               coalesce(sum(case when coalesce(f.k_n, 0) > coalesce(m.n, 0) then f.imp else m.imp end), 0) / 60000.0 imp
          from m full join f on f.b = m.b`)[0];
      const curF = cs < d ? span(cs, addDays(d, -1)) : { pv: 0, ld: 0, imp: 0, n: 0 };
      const prvF = ps < pa ? span(ps, addDays(pa, -1)) : { pv: 0, ld: 0, imp: 0, n: 0 };
      if (prvF.n < (Date.parse(pa) - Date.parse(ps)) / 86400e3) { cmp(id, k + ' trend', 'none', badge(nt)); continue; }
      // none with the finished days complete: the old code's answer from the matching slice's
      // coverage (90% of its minutes from every inverter), plants.slice_coverage's own SQL
      if (nt.none) {
        const cv = q(`with w as (select extract(epoch from ('${pa}'::date::timestamp at time zone '${z}'))::bigint lo,
                                        extract(epoch from (('${pa}'::date + 1)::timestamp at time zone '${z}'))::bigint - 1 hi),
            c as (select w.lo, least(w.lo + (${p.tat} - ${lo}), w.hi) cut from w)
          select c.lo, c.cut from c`)[0];
        const w = Math.floor((cv.cut - cv.lo) / 60) + 1;
        const rows = q(coverage(id, cv.lo, cv.cut));
        const ok = rows.length > 0 && rows.every((x) => Number(x.n) >= 0.9 * w);
        sliceNone++;
        cmp(id, k + ' trend (none by coverage)', ok ? 'a figure' : 'none', 'none');
        continue;
      }
      // today at the moment the trend was worked out, as its slice of the minute rows
      const tq = q(`select coalesce(sum(pv_w), 0) / 60000.0 pv, coalesce(sum(load_w), 0) / 60000.0 ld, coalesce(sum(greatest(grid_w, 0)), 0) / 60000.0 imp
                      from public.agg_minute where plant_id = ${id} and ts >= ${lo} and ts <= ${p.tat}`)[0];
      const ch = (c, v) => (v === 0 && c === 0 ? { as: 'pct', pct: 0, delta: 0 } : v === 0 || Math.abs((c - v) / v) >= 2 ? { as: 'delta', pct: v ? 100 * (c - v) / v : null, delta: c - v } : { as: 'pct', pct: 100 * (c - v) / v, delta: c - v });
      const cur = { pv: curF.pv + +tq.pv, ld: curF.ld + +tq.ld, imp: curF.imp + +tq.imp };
      const prv = { pv: prvF.pv + +sl.pv, ld: prvF.ld + +sl.ld, imp: prvF.imp + +sl.imp };
      cmp(id, k + ' trend', badge({ pv: ch(cur.pv, prv.pv), load: ch(cur.ld, prv.ld), imp: ch(cur.imp, prv.imp) }), badge(nt));
    }
  }
}
console.log(out.join('\n'));
console.log(`${plants.length} plants, ${checks} figures checked, ${bad} shown differently; ${sliceNone} trends hidden by matching-slice coverage, each compared with the old code`);
process.exit(bad ? 1 : 0);
