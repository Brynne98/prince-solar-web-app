#!/usr/bin/env node
// SOLAR-790 plan 2: the old 5-minute tables (and the raw days past 8) against the blocks, per plant and
// day (scripts/sql/old-tables-compare.sql). READ ONLY. Exit 0 when the blocks hold every source's day
// (90% of its slots or more), 1 when any day is short or missing, 2 when the query fails.
//   node scripts/old-tables-compare.mjs --prod        the linked project, through the Supabase CLI, read only
//   node scripts/old-tables-compare.mjs <postgres url> a local database (a restored dump)
// --all prints every row, not only the days that are not ok.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const sql = fs.readFileSync(path.join(REPO, 'scripts/sql/old-tables-compare.sql'), 'utf8');
const prod = process.argv.includes('--prod');
const all = process.argv.includes('--all');
const url = process.argv.slice(2).find((a) => !a.startsWith('--'));
let rows;
if (prod) {
  const r = spawnSync('supabase', ['db', 'query', '--linked', '--read-only', '--output-format', 'json', '-f', 'scripts/sql/old-tables-compare.sql'],
    { cwd: REPO, encoding: 'utf8', maxBuffer: 1 << 28 });
  let out = null;
  try { out = JSON.parse(r.stdout); } catch { /* not JSON */ }
  if (r.status !== 0 || !out?.rows) { console.error(`query failed: ${out?.error?.message ?? (r.stderr || r.stdout).trim()}`); process.exit(2); }
  rows = out.rows;
} else if (url) {
  const psql = fs.existsSync('/opt/homebrew/opt/libpq/bin/psql') ? '/opt/homebrew/opt/libpq/bin/psql' : 'psql';
  const r = spawnSync(psql, ['-X', '-At', '-v', 'ON_ERROR_STOP=1', url, '-c', `select coalesce(json_agg(t), '[]') from (${sql.replace(/;\s*$/, '')}) t`],
    { encoding: 'utf8', maxBuffer: 1 << 28 });
  if (r.status !== 0) { console.error(`query failed: ${r.stderr.trim()}`); process.exit(2); }
  rows = JSON.parse(r.stdout);
} else {
  console.error('usage: old-tables-compare.mjs --prod | <postgres url> [--all]');
  process.exit(2);
}
const bad = rows.filter((r) => r.verdict !== 'ok');
const by = new Map();
for (const r of rows) {
  const k = r.source;
  const s = by.get(k) ?? { source: k, days: 0, slots: 0, held: 0, ok: 0, short: 0, missing: 0, plants: new Set() };
  s.days++; s.slots += Number(r.slots); s.held += Number(r.held); s[r.verdict]++; s.plants.add(r.plant);
  by.set(k, s);
}
console.table([...by.values()].map((s) => ({ ...s, plants: s.plants.size })));
if (all) console.table(rows);
else if (bad.length) console.table(bad);
console.log(bad.length ? `${bad.length} plant-days not held by the blocks` : 'every old plant-day is held by the blocks');
process.exit(bad.length ? 1 : 0);
