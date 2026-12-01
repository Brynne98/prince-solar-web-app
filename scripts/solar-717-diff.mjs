#!/usr/bin/env node
// SOLAR-717 proof, read only: the day graph's old reply (api_history, dropped in 0309) against the
// new (api_day), both repeated here as plain SQL (the read-only role may not call functions).
//
//   node scripts/solar-717-diff.mjs diff [days=40] [part=i/n] [project-ref]
//     every plant, today and the last N days, plus 3 days older than the minute table keeps:
//     the same points, est slots and peaks, and a past day's figures equal to its
//     plants.day_energy row. Exit 1 on any difference.
//   node scripts/solar-717-diff.mjs time <plant> <day|today>... [project-ref]
//     each reply's database time (explain analyze, median of 5) and size (raw, gzip).
import { spawnSync } from 'node:child_process';
import zlib from 'node:zlib';

const [mode, ...args] = process.argv.slice(2);
const REF = args.find(a => /^[a-z]{20}$/.test(a)) || 'pmakzojwhouamawgszrc';

function q(sql) {
  const r = spawnSync('supabase', ['db', 'query', `--remote=${REF}`, '--read-only', '--output-format', 'json', sql], { encoding: 'utf8', maxBuffer: 1 << 28 });
  const t = r.stdout || '';
  const j = JSON.parse(t.slice(t.indexOf('{'), t.lastIndexOf('}') + 1));
  if (!j.rows) throw new Error(JSON.stringify(j.error || j).slice(0, 500));
  return j.rows;
}

// the day's constants, as the functions work them out
const head = (p, day, tz, today) => `c as (select ${p}::bigint as plant, '${day}'::date as day, '${tz}'::text as tz, '${today}'::date as today,
  extract(epoch from ('${day}'::date::timestamp at time zone '${tz}'))::bigint as lo)`;
const dayRow = `(select jsonb_build_object('pv', round(e.pv::numeric, 4), 'load', round(e.load::numeric, 4), 'imp', round(e.imp::numeric, 4),
           'exp', round(e.exp::numeric, 4), 'chg', round(e.chg::numeric, 4), 'dischg', round(e.dischg::numeric, 4),
           'flows', jsonb_build_object(
             'pvHome', round(e.pv_home::numeric, 4), 'pvBatt', round(e.pv_batt::numeric, 4), 'pvGrid', round(e.pv_grid::numeric, 4),
             'battHome', round(e.batt_home::numeric, 4), 'battGrid', round(e.batt_grid::numeric, 4),
             'gridHome', round(e.grid_home::numeric, 4), 'gridBatt', round(e.grid_batt::numeric, 4)),
           'measured', e.measured)
    from plants.day_energy e, c where e.plant_id = c.plant and e.day = c.day and c.day < c.today)`;
const hm = (ts) => `to_char(to_timestamp(${ts}) at time zone (select tz from c), 'HH24:MI')`;

// api_history before SOLAR-717: q_day_agg, q_day_peak, q_day_gap_minutes, q_recovered_minutes, day_row
const OLD = (p, day, tz, today) => `with ${head(p, day, tz, today)},
  m as (select (a.ts - c.lo) / 300 as k, min(a.ts) as t, round(avg(a.pv_w)::numeric) as pv_w, round(avg(a.load_w)::numeric) as load_w,
               round(avg(a.batt_w)::numeric) as batt_w, round(avg(a.grid_w)::numeric) as grid_w, round(avg(a.soc)::numeric) as soc,
               sum(case when coalesce(a.source, 'poller') <> 'poller' then 1 else 0 end) as feed_n, count(*) as row_n
          from public.agg_minute a, c where a.plant_id = c.plant and a.ts >= c.lo and a.ts < c.lo + 86400 group by 1),
  f as (select (f.ts - c.lo) / 300 as k, f.ts as t, round(f.pv_w_avg::numeric), round(f.load_w_avg::numeric), round(f.batt_w_avg::numeric),
               round(f.grid_w_avg::numeric), round(f.soc_avg::numeric), (f.n - f.n_poller)::bigint, f.n::bigint
          from public.agg_5m f, c where f.plant_id = c.plant and f.ts >= c.lo and f.ts < c.lo + 86400
           and not exists (select 1 from m where m.k = (f.ts - c.lo) / 300)),
  qa as (select ${hm('x.t')} as hm, x.* from (select * from m union all select * from f) x),
  agg as (select split_part(hm, ':', 1)::int * 12 + split_part(hm, ':', 2)::int / 5 as bkt, qa.* from qa),
  n as (select count(*) as c, coalesce(max(bkt), 0) as mx from agg),
  lastb as (select case when (select day = today from c) then (select mx from n) else 287 end as lb),
  buckets as (select g.i as bkt, a.pv_w, a.batt_w, a.grid_w, a.load_w, a.soc, a.feed_n, a.row_n
                from lastb, generate_series(0, (select lb from lastb)) as g(i) left join agg a on a.bkt = g.i),
  defs as (select * from (values ('PV','W','pv',1), ('Battery','W','battflip',2), ('Grid','W','grid',3), ('Load','W','load',4), ('SOC','%','soc',5)) as t(label, unit, field, ord)),
  pm as (select a.ts, a.pv_w::real as pv, a.load_w::real as ld, a.grid_w::real as gr from public.agg_minute a, c
          where a.plant_id = c.plant and a.ts >= c.lo and a.ts < c.lo + 86400),
  pf as (select f.ts, f.pv_w_max as pv, f.load_w_max as ld, f.grid_w_max as gr from public.agg_5m f, c
          where f.plant_id = c.plant and f.ts >= c.lo and f.ts < c.lo + 86400
            and not exists (select 1 from pm where (pm.ts - c.lo) / 300 = (f.ts - c.lo) / 300)),
  px as (select * from pm union all select * from pf),
  pk as (select 'pv' as k, (select jsonb_build_array(round(pv), ts) from px where pv is not null order by pv desc, ts limit 1) as v
         union all select 'load', (select jsonb_build_array(round(ld), ts) from px where ld is not null order by ld desc, ts limit 1)
         union all select 'grid', (select jsonb_build_array(round(gr), ts) from px where gr is not null order by gr desc, ts limit 1)),
  gb as (select least((select min(ts) from public.agg_minute, c where plant_id = c.plant), (select min(ts) from public.agg_5m, c where plant_id = c.plant)) as first_ts,
                (select lo from c) as day_start, extract(epoch from now())::bigint as now_ts),
  gw as (select greatest(day_start, first_ts) as lo, least(day_start + 86400, now_ts) as hi from gb where first_ts is not null)
  select (case when (select c from n) = 0
    then jsonb_build_object('date', (select day from c)::text, 'series', '[]'::jsonb, 'approx', true, 'figures', ${dayRow})
    else jsonb_build_object('date', (select day from c)::text, 'figures', ${dayRow},
      'gapMinutes', (select case when gw.hi <= gw.lo then null else greatest(0, round((gw.hi - gw.lo) / 60.0)::bigint
                       - (select count(*) from public.agg_minute, c where plant_id = c.plant and ts >= gw.lo and ts < gw.hi)
                       - (select coalesce(sum(n), 0) from public.agg_5m, c where plant_id = c.plant and ts >= gw.lo and ts < gw.hi)) end from gw),
      'recoveredMinutes', (select count(*) from public.agg_minute a, c where a.plant_id = c.plant and coalesce(a.source, 'poller') <> 'poller' and a.ts >= c.lo and a.ts < c.lo + 86400)
                        + (select coalesce(sum(f.n - f.n_poller), 0) from public.agg_5m f, c where f.plant_id = c.plant and f.ts >= c.lo and f.ts < c.lo + 86400),
      'peak', (select coalesce(jsonb_object_agg(pk.k, jsonb_build_object('w', pk.v -> 0, 'time', ${hm("(pk.v ->> 1)::bigint")})), '{}'::jsonb) from pk where pk.v is not null),
      'series', (select jsonb_agg(ser order by ord) from (
          select f.ord, jsonb_build_object('label', f.label, 'unit', f.unit, 'points', (
            select jsonb_agg(jsonb_build_object('time', lpad((b.bkt / 12)::text, 2, '0') || ':' || lpad(((b.bkt % 12) * 5)::text, 2, '0'), 'value',
                case when b.row_n is null then null when f.field = 'pv' then coalesce(b.pv_w, 0) when f.field = 'battflip' then -coalesce(b.batt_w, 0)
                     when f.field = 'grid' then coalesce(b.grid_w, 0) when f.field = 'load' then coalesce(b.load_w, 0) else b.soc end)
              || case when b.row_n is not null and b.feed_n > 0 and b.feed_n >= b.row_n then jsonb_build_object('est', true) else '{}'::jsonb end
              order by b.bkt) from buckets b)) as ser from defs f) x))
    end) as r`;

// api_day (SOLAR-717): q_day_agg's one pass with each slot's top minute
const NEW = (p, day, tz, today) => `with ${head(p, day, tz, today)},
  m as (select (a.ts - c.lo) / 300 as k, min(a.ts) as t, round(avg(a.pv_w)::numeric) as pv_w, round(avg(a.load_w)::numeric) as load_w,
               round(avg(a.batt_w)::numeric) as batt_w, round(avg(a.grid_w)::numeric) as grid_w, round(avg(a.soc)::numeric) as soc,
               sum(case when coalesce(a.source, 'poller') <> 'poller' then 1 else 0 end) as feed_n, count(*) as row_n,
               max(a.pv_w)::real as pv_max, (array_agg(a.ts order by a.pv_w desc nulls last, a.ts))[1] as pv_max_ts,
               max(a.load_w)::real as load_max, (array_agg(a.ts order by a.load_w desc nulls last, a.ts))[1] as load_max_ts,
               max(a.grid_w)::real as grid_max, (array_agg(a.ts order by a.grid_w desc nulls last, a.ts))[1] as grid_max_ts
          from public.agg_minute a, c where a.plant_id = c.plant and a.ts >= c.lo and a.ts < c.lo + 86400 group by 1),
  f as (select (f.ts - c.lo) / 300 as k, f.ts as t, round(f.pv_w_avg::numeric), round(f.load_w_avg::numeric), round(f.batt_w_avg::numeric),
               round(f.grid_w_avg::numeric), round(f.soc_avg::numeric), (f.n - f.n_poller)::bigint, f.n::bigint,
               f.pv_w_max, f.ts, f.load_w_max, f.ts, f.grid_w_max, f.ts
          from public.agg_5m f, c where f.plant_id = c.plant and f.ts >= c.lo and f.ts < c.lo + 86400
           and not exists (select 1 from m where m.k = (f.ts - c.lo) / 300)),
  q as (select ${hm('x.t')} as hm, x.pv_w, x.load_w, x.batt_w, x.grid_w, x.soc, x.feed_n, x.row_n,
               x.pv_max, case when x.pv_max is not null then x.pv_max_ts end as pv_max_ts,
               x.load_max, case when x.load_max is not null then x.load_max_ts end as load_max_ts,
               x.grid_max, case when x.grid_max is not null then x.grid_max_ts end as grid_max_ts
          from (select * from m union all select * from f) x),
  a as materialized (select split_part(q.hm, ':', 1)::int * 12 + split_part(q.hm, ':', 2)::int / 5 as k, q.* from q),
  n as (select count(*) as c, case when (select day = today from c) then coalesce(max(k), 0) else 287 end as lb from a),
  s as (select g.i, a.* from n, generate_series(0, n.lb) as g(i) left join a on a.k = g.i),
  pk as (select 'pv' as key, (select jsonb_build_array(round(pv_max), pv_max_ts) from a where pv_max is not null order by pv_max desc, pv_max_ts limit 1) as v
         union all select 'load', (select jsonb_build_array(round(load_max), load_max_ts) from a where load_max is not null order by load_max desc, load_max_ts limit 1)
         union all select 'grid', (select jsonb_build_array(round(grid_max), grid_max_ts) from a where grid_max is not null order by grid_max desc, grid_max_ts limit 1))
  select (jsonb_build_object('date', (select day from c)::text, 'figures', ${dayRow})
         || case when (select c from n) = 0 then jsonb_build_object('approx', true)
            else jsonb_build_object('peak', (select coalesce(jsonb_object_agg(pk.key, jsonb_build_object('w', pk.v -> 0,
                         'time', ${hm("(pk.v ->> 1)::bigint")})), '{}'::jsonb) from pk where pk.v is not null))
              || (select jsonb_build_object(
                   'pv', jsonb_agg(case when s.row_n is not null then coalesce(s.pv_w, 0) end order by s.i),
                   'load', jsonb_agg(case when s.row_n is not null then coalesce(s.load_w, 0) end order by s.i),
                   'batt', jsonb_agg(case when s.row_n is not null then -coalesce(s.batt_w, 0) end order by s.i),
                   'grid', jsonb_agg(case when s.row_n is not null then coalesce(s.grid_w, 0) end order by s.i),
                   'soc', jsonb_agg(case when s.row_n is not null then s.soc end order by s.i),
                   'est', coalesce(jsonb_agg(s.i order by s.i) filter (where s.feed_n > 0 and s.feed_n >= s.row_n), '[]'::jsonb))
                 from s)
            end) as r`;

const plantRow = (p) => q(`select n.plant, n.answer->>'tz' as tz, (n.answer->>'day')::date::text as today from plants.now n where n.plant = ${p}`)[0];

if (mode === 'time') {
  const [plant, ...days] = args.filter(a => a !== REF);
  const p = plantRow(Number(plant));
  for (const d of days) {
    const day = d === 'today' ? p.today : d;
    const row = {};
    for (const [name, sql] of [['old', OLD], ['new', NEW]]) {
      const text = sql(p.plant, day, p.tz, p.today);
      const ms = [];
      // planning counts: a SQL function's statements are planned on every call
      for (let i = 0; i < 5; i++) { const e = q(`explain (analyze, format json) ${text}`)[0]['QUERY PLAN'][0]; ms.push(e['Execution Time'] + e['Planning Time']); }
      ms.sort((x, y) => x - y);
      const body = q(`select (${text.replace(/\) as r$/, ')')})::text as t from (select 1) z`);
      row[name] = { ms: ms[2].toFixed(1), raw: Buffer.byteLength(body[0].t), gzip: zlib.gzipSync(body[0].t).length };
    }
    console.log(`${p.plant} ${day}: old ${row.old.ms} ms ${row.old.raw} B ${row.old.gzip} gz | new ${row.new.ms} ms ${row.new.raw} B ${row.new.gzip} gz`);
  }
} else if (mode === 'diff') {
  const DAYS = Number(args.find(a => /^\d+$/.test(a)) || 40);
  // part=i/n: the i-th of n equal parts of the plants, for runs that must stay short
  const [pi, pn] = (args.find(a => /^part=\d+\/\d+$/.test(a)) || 'part=1/1').slice(5).split('/').map(Number);
  const plants = q(`select n.plant, n.answer->>'tz' as tz, (n.answer->>'day')::date::text as today from plants.now n order by 1`)
    .filter((_, i) => i % pn === pi - 1);
  let bad = 0, n = 0;
  const same = (x, y) => JSON.stringify(x ?? null) === JSON.stringify(y ?? null);
  for (const p of plants) {
    // the last N days and today, and 3 days past the minute table (40, 60, 90 days back)
    const days = q(`select g::date::text as d from generate_series('${p.today}'::date - ${DAYS}, '${p.today}'::date, interval '1 day') g
                    union select ('${p.today}'::date - x)::text from unnest(array[40, 60, 90]) x order by 1`).map(r => r.d);
    for (const day of days) {
      const [r] = q(`select (${OLD(p.plant, day, p.tz, p.today).replace(/\) as r$/, ')')}) as o,
                            (${NEW(p.plant, day, p.tz, p.today).replace(/\) as r$/, ')')}) as n,
                            (select to_jsonb(e) from plants.day_energy e where e.plant_id = ${p.plant} and e.day = '${day}' and '${day}'::date < '${p.today}'::date) as e`);
      const o = r.o, nw = r.n, e = r.e;
      n += 1;
      const why = [];
      const ser = Object.fromEntries((o.series || []).map(s => [s.label, s.points]));
      const want = { pv: 'PV', batt: 'Battery', grid: 'Grid', load: 'Load', soc: 'SOC' };
      for (const [k, label] of Object.entries(want)) {
        const old = (ser[label] || []).map(pt => pt.value ?? null);
        if (!same(old, o.approx ? [] : nw[k])) why.push(k);
      }
      const est = (ser.PV || []).flatMap((pt, i) => (pt.est ? [i] : []));
      if (!o.approx && !same(est, nw.est)) why.push('est');
      if (!same(o.peak, nw.peak)) why.push('peak ' + JSON.stringify(o.peak) + ' vs ' + JSON.stringify(nw.peak));
      if (!same(o.figures, nw.figures)) why.push('figures');
      if (!!o.approx !== !!nw.approx) why.push('approx');
      // a past day's figures are its day row as stored
      if (e && nw.figures && ['pv', 'load', 'imp', 'exp', 'chg', 'dischg'].some(k => (e[k] == null) !== (nw.figures[k] == null)
          || (e[k] != null && Math.abs(Number(e[k]) - Number(nw.figures[k])) > 0.00005))) why.push('day row');
      if (e && !nw.figures) why.push('no figures');
      if (why.length) { bad += 1; console.log(`${p.plant} ${day}: ${why.join(', ')}`); }
    }
  }
  console.log(`${plants.length} plants, ${n} plant-days, ${bad} different`);
  process.exit(bad ? 1 : 0);
} else {
  console.error('usage: solar-717-diff.mjs diff [days] | time <plant> <day|today>...');
  process.exit(2);
}
