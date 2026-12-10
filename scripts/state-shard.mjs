#!/usr/bin/env node
// One part of `npm run test:state`, for CI's parallel sql jobs (SOLAR-923).
//   node scripts/state-shard.mjs <k> <n>   runs part k of n (1-based)
// The files come from package.json's test:state, so a test added there always runs in some part.
// Parts are balanced by the seconds below (measured 2026-12-10; billing-lock-order at RACE_REPEAT=4); a file not listed counts 1 s.
// Every file in the part runs, each on the part's own database; exit 1 if any failed.
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const SECONDS = {
  'billing-lock-order-test': 42, 'history-lock-order-test': 39, 'plan-link-test': 21, 'plants-state-test': 20,
  'tester-cleanup-test': 15, 'history-race-test': 13, 'blocks-test': 12, 'cron-gate': 12, 'plant-let-go-test': 11,
  'billing-state-test': 11, 'msg-state-test': 10, 'offer-race-test': 5, 'given-plan-race-test': 5, 'figures-across': 4,
  'day-shares-test': 3, 'admin-test': 3, 'reading-check-test': 3,
};

const [k, n] = process.argv.slice(2).map(Number);
if (!(n >= 1 && k >= 1 && k <= n)) { console.error('usage: state-shard.mjs <k> <n>'); process.exit(2); }

const steps = JSON.parse(readFileSync(path.join(REPO, 'package.json'), 'utf8')).scripts['test:state']
  .split('&&').map((s) => s.trim());
const bad = steps.find((s) => !/^node scripts\/[\w-]+\.mjs$/.test(s));
if (bad) { console.error(`test:state step this script cannot split: "${bad}"`); process.exit(2); }
const files = steps.map((s) => s.slice('node '.length));
const secs = (f) => SECONDS[path.basename(f, '.mjs')] ?? 1;

// longest first, each to the part with the fewest seconds so far
const parts = Array.from({ length: n }, () => ({ s: 0, files: [] }));
for (const f of [...files].sort((a, b) => secs(b) - secs(a) || a.localeCompare(b))) {
  const p = parts.reduce((m, x) => (x.s < m.s ? x : m));
  p.s += secs(f); p.files.push(f);
}
const mine = parts[k - 1].files.sort((a, b) => files.indexOf(a) - files.indexOf(b));
console.log(`part ${k}/${n}: ${mine.length} of ${files.length} files, ~${parts[k - 1].s} s`);

const failed = [];
for (const f of mine) {
  const t = Date.now();
  const r = spawnSync('node', [f], { cwd: REPO, stdio: 'inherit' });
  console.log(`--- ${f}: ${r.status === 0 ? 'ok' : 'FAILED'} in ${((Date.now() - t) / 1000).toFixed(1)} s`);
  if (r.status !== 0) failed.push(f);
}
if (failed.length) { console.error(`failed: ${failed.join(', ')}`); process.exit(1); }
