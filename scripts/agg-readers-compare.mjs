#!/usr/bin/env node
// SOLAR-790 plan 3a: the readers moved off public.agg_minute, old against new on production data.
// Production is only read (supabase db query --remote --read-only). Each plant's last 8 days of
// agg_minute, blocks (plants.inverter_5m, plants.plant_5m) and battery sign setting are copied into
// the local database STATE_DB_URL under the same plant id, both versions of each reader run there,
// and the copies are removed. Old: the function as BASE had it (git show), as a pg_temp copy.
//   node scripts/agg-readers-compare.mjs [plant ...]   (default: every plant with minutes)
// Prints per plant and reader the largest difference. Exit 0: within the tolerance; 1: not.
import { spawnSync } from 'node:child_process';
import { REPO, psql } from './local-db.mjs';

const BASE = process.env.AGG_READERS_BASE || '5b04a7fc';
// q_by_hour moves from minutes to 5-minute slots. The app shows only its charge (Live's "typical at
// this hour"): that must stay within 1 point. The watt figures are printed for information only (a
// 5-minute average smooths the minutes: least(solar, home) and "home under 1.5 kW" are not linear).
const SOC_TOL = 1;
const remote = (q) => {
  const r = spawnSync('supabase', ['db', 'query', '--remote', '--read-only', '-o', 'json', q], { cwd: REPO, encoding: 'utf8', maxBuffer: 1 << 28 });
  if (r.status !== 0) { console.error('prod read failed:', r.stderr.split('\n').filter((l) => /ERROR|status/.test(l)).join(' ')); process.exit(1); }
  const out = r.stdout.slice(r.stdout.indexOf('['));
  return JSON.parse(out.slice(0, out.lastIndexOf(']') + 1));
};
const local = (q) => {
  const r = psql(q, ['-At', '-v', 'ON_ERROR_STOP=1']);
  if (r.status !== 0) { console.error('local failed:', r.stderr); process.exit(1); }
  return r.stdout.trim();
};
const old = (file, name) => {
  const r = spawnSync('git', ['show', `${BASE}:supabase/schemas/functions/${file}.sql`], { cwd: REPO, encoding: 'utf8' });
  if (r.status !== 0) { console.error(`git show ${file}: ${r.stderr}`); process.exit(1); }
  return r.stdout.replace(`${name}(`, `pg_temp.old_${name.split('.')[1]}(`);
};
const lit = (v) => v == null ? 'null' : typeof v === 'number' || typeof v === 'boolean' ? String(v) : `'${String(v).replaceAll("'", "''")}'`;
const copy = (table, rows) => rows.length ? `insert into ${table} (${Object.keys(rows[0]).join(', ')}) values ${rows.map((r) => `(${Object.values(r).map(lit).join(', ')})`).join(', ')};` : '';

const since = Math.floor(Date.now() / 1000) - 8 * 86400;
const plants = process.argv.slice(2).length ? process.argv.slice(2).map(Number)
  : remote(`select distinct plant_id from public.agg_minute order by 1`).map((r) => Number(r.plant_id));
const clean = (p) => local(`set session_replication_role = replica;
  delete from public.agg_minute where plant_id = ${p}; delete from plants.inverter_5m where plant_id = ${p};
  delete from plants.plant_5m where plant_id = ${p}; delete from plants.settings where plant_id = ${p};`);
let bad = 0;
for (const p of plants) {
  clean(p);
  const ag = remote(`select plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source from public.agg_minute where plant_id = ${p} and ts >= ${since}`);
  const iv = remote(`select * from plants.inverter_5m where plant_id = ${p} and ts >= ${since - 300}`).map(({ built_at, ...r }) => r);
  const pl = remote(`select * from plants.plant_5m where plant_id = ${p} and ts >= ${since - 300}`);
  const st = remote(`select plant_id, batt_positive_means from plants.settings where plant_id = ${p}`);
  local(`set session_replication_role = replica; ${copy('public.agg_minute', ag)} ${copy('plants.inverter_5m', iv)} ${copy('plants.plant_5m', pl)} ${copy('plants.settings', st)}`);
  const out = JSON.parse(local(`${old('public/q_by_hour', 'public.q_by_hour')};
    select coalesce(json_agg(json_build_object('h', coalesce(o.hour, n.hour), 'o', to_jsonb(o), 'n', to_jsonb(n))), '[]')
      from pg_temp.old_q_by_hour(${p}, 7) o full join public.q_by_hour(${p}, 7) n on n.hour = o.hour;`).split('\n').at(-1));
  let worst = { d: 0 }, socWorst = 0, miss = 0;
  for (const { h, o, n } of out) {
    if (!o || !n) { miss++; continue; }
    socWorst = Math.max(socWorst, Math.abs(Number(o.soc ?? 0) - Number(n.soc ?? 0)));
    for (const k of ['pv_w', 'load_w', 'grid_w', 'solar_w', 'batt_load_w', 'grid_load_w', 'baseline_load_w']) {
      const a = Number(o[k] ?? 0), b = Number(n[k] ?? 0), d = (b - a) / Math.max(Math.abs(a), 100);
      if (Math.abs(d) > Math.abs(worst.d)) worst = { d, h, k, a, b };
    }
  }
  const ok = !miss && socWorst <= SOC_TOL;
  if (!ok) bad++;
  console.log(`${ok ? 'ok  ' : 'DIFF'}  plant ${p} q_by_hour: ${out.length} hours, ${miss} only on one side, charge off by at most ${socWorst}; `
    + `watts (shown nowhere) worst ${worst.k ?? '-'} at ${worst.h ?? '-'}h ${worst.a ?? ''} -> ${worst.b ?? ''} (${ag.length} minutes, ${iv.length} inverter blocks)`);
  clean(p);
}
process.exit(bad ? 1 : 0);
