#!/usr/bin/env node
// SOLAR-715 (a) proof, read only: the server's day figures (plants.day_energy, and today's flows
// in plants.now) against what the screens work out now, for every plant and the last N days.
// The screens' side runs the client's own dayFlows and dayShares, taken from public/tabs.jsx,
// on the same 5-minute buckets and totals the screens get (q_day_agg and _plant_day_energy,
// repeated here as plain SQL: the read-only role may not call functions).
//
//   node scripts/solar-715-diff.mjs [days=60] [project-ref]
//
// Prints each day off by more than 0.1 kWh on any card row or total, and a count. Exit 1 on any.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DAYS = Number(process.argv[2] || 60);
const REF = process.argv[3] || 'pmakzojwhouamawgszrc';

// the client's functions, as shipped
const src = fs.readFileSync(path.join(REPO, 'public/tabs.jsx'), 'utf8');
const cut = (start, end) => { const i = src.indexOf(start); if (i < 0) throw new Error('not found: ' + start); return src.slice(i, src.indexOf(end, i) + end.length); };
const code = [cut('function dayFlows(', '\n}\n'), cut('const SHARE_SETS = {', '\n};\n'), cut('function dayShares(', '\n}\n'), "const NOT_MEASURED = 'Not measured';"].join('\n');
const { dayFlows, dayShares } = new Function('CC', code + '\nreturn { dayFlows, dayShares };')(new Proxy({}, { get: () => '' }));

function q(sql) {
  const r = spawnSync('supabase', ['db', 'query', `--remote=${REF}`, '--read-only', '--output-format', 'json', sql], { cwd: REPO, encoding: 'utf8', maxBuffer: 1 << 28 });
  const t = r.stdout || '';
  const j = JSON.parse(t.slice(t.indexOf('{'), t.lastIndexOf('}') + 1));
  if (!j.rows) throw new Error(JSON.stringify(j.error || j).slice(0, 500));
  return j.rows;
}

const plants = q(`select n.plant, n.answer->>'tz' as tz, (n.answer->>'day')::date as today, n.answer->'grid'->>'kind' as kind,
                         c.has_battery, n.answer->'today' as td
                    from plants.now n left join public.plant_config c on c.plant_id = n.plant order by 1`);
const live = q(`select to_regclass('plants.day_energy') is not null as ok`)[0].ok;   // before the release: the screens' side only
let bad = 0, days = 0;
const out = [];
for (const p of plants) {
  const has = { batt: p.has_battery !== false, grid: p.kind !== 'off_grid' };
  const z = p.tz.replace(/'/g, "''");
  // the day's 5-minute buckets as q_day_agg has them, and its totals as _plant_day_energy does
  const rows = q(`with d as (select g::date as day, extract(epoch from (g::date::timestamp at time zone '${z}'))::bigint as lo,
                                    extract(epoch from ((g::date + 1)::timestamp at time zone '${z}'))::bigint as hi
                               from generate_series('${p.today}'::date - ${DAYS}, '${p.today}'::date, interval '1 day') g),
    m as (select d.day, (a.ts - d.lo) / 300 as k, round(avg(a.pv_w)::numeric) pv, round(avg(a.load_w)::numeric) ld,
                 round(avg(a.batt_w)::numeric) bt, round(avg(a.grid_w)::numeric) gr
            from d join public.agg_minute a on a.plant_id = ${p.plant} and a.ts >= d.lo and a.ts < d.lo + 86400 group by 1, 2),
    f as (select d.day, (f.ts - d.lo) / 300 as k, round(f.pv_w_avg::numeric) pv, round(f.load_w_avg::numeric) ld,
                 round(f.batt_w_avg::numeric) bt, round(f.grid_w_avg::numeric) gr
            from d join public.agg_5m f on f.plant_id = ${p.plant} and f.ts >= d.lo and f.ts < d.lo + 86400
           where not exists (select 1 from m where m.day = d.day and m.k = (f.ts - d.lo) / 300)),
    pts as (select day, json_agg(json_build_array(pv, ld, bt, gr)) as pts from (select * from m union all select * from f) x group by day),
    fin as (select e.period as day, e.pv_kwh pv, e.load_kwh ld, e.imp_kwh imp, e.exp_kwh exp, e.chg_kwh chg, e.dischg_kwh dis
              from public.plant_energy e join d on d.day = e.period
             where e.plant_id = ${p.plant} and e.bucket = 'day' and e.pv_kwh is not null and e.synced_at >= to_timestamp(d.hi)),
    live as (select d.day, sum(a.pv_w) / 60000.0 pv, sum(a.load_w) / 60000.0 ld, sum(greatest(a.grid_w, 0)) / 60000.0 imp,
                    sum(greatest(-a.grid_w, 0)) / 60000.0 exp, sum(greatest(a.batt_w, 0)) / 60000.0 chg, sum(greatest(-a.batt_w, 0)) / 60000.0 dis
               from d join public.agg_minute a on a.plant_id = ${p.plant} and a.ts >= d.lo and a.ts < d.hi
              where d.day >= '${p.today}'::date - 14 and not exists (select 1 from fin where fin.day = d.day) group by 1),
    tot as (select * from fin union all select * from live)
    select d.day, pts.pts, to_json(tot) as tot, ${live ? 'to_json(e)' : 'null'} as srv
      from d left join pts on pts.day = d.day left join tot on tot.day = d.day
      ${live ? `left join plants.day_energy e on e.plant_id = ${p.plant} and e.day = d.day` : ''}
     order by 1`);
  for (const r of rows) {
    const today = r.day === p.today;
    const pts = (r.pts || []).map(([pv, ld, bt, gr]) => ({ pv: Number(pv ?? 0), load: Number(ld ?? 0), batt: -Number(bt ?? 0), grid: Number(gr ?? 0) }));
    let totals, srv;
    if (today) {
      const t = p.td || {};
      totals = { pv: t.pv, load: t.load, imp: t.imp, exp: t.exp, chg: t.chg, dischg: t.dischg };
      srv = t.flows;
    } else {
      const t = r.tot || {};
      totals = { pv: t.pv, load: t.ld, imp: t.imp, exp: t.exp, chg: t.chg, dischg: t.dis };
      const e = r.srv;
      srv = e && { pvHome: e.pv_home, pvBatt: e.pv_batt, pvGrid: e.pv_grid, battHome: e.batt_home, battGrid: e.batt_grid, gridHome: e.grid_home, gridBatt: e.grid_batt };
      if (e) for (const [k, v] of [['pv', e.pv], ['load', e.load], ['imp', e.imp], ['exp', e.exp], ['chg', e.chg], ['dischg', e.dischg]]) {
        if (Math.abs((v ?? 0) - (totals[k] ?? 0)) > 0.1) { out.push(`${p.plant} ${r.day} total ${k}: screen ${totals[k]} server ${v}`); bad++; }
      }
    }
    if (!pts.length && !srv) continue;
    days++;
    if (!srv) { if (live) { out.push(`${p.plant} ${r.day}: no server row`); bad++; } else dayShares(dayFlows(pts), totals, has); continue; }
    const client = dayShares(dayFlows(pts), totals, has);
    const server = dayShares(srv, totals, has);    // the server's flows, rounded the screens' way
    for (const card of ['solar', 'home', 'grid', 'out']) {
      for (const [i, row] of (client[card] || []).entries()) {
        const s = (server[card] || [])[i];
        if (!s || Math.abs(s[1] - row[1]) > 0.1 + 1e-9) { out.push(`${p.plant} ${r.day} ${card} ${row[0]}: screen ${row[1]} server ${s && s[1]}`); bad++; }
      }
    }
  }
}
console.log(out.join('\n'));
console.log(`${plants.length} plants, ${days} plant-days checked, ${bad} off by more than 0.1 kWh`);
process.exit(bad ? 1 : 0);
