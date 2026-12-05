#!/usr/bin/env node
// In scope: plant-sync (plant-jobs sync), history (task queue) and temps (history task temps), the jobs that call SunSynk.
// SOLAR-794 B: no side job calls SunSynk during the reader's burst. The reader's groups start 0, 2 or
// 4 s past the minute (private.poll_shards) and save before pages ask at 12 s, so its calls fall in
// [0, 12) s. Each task that calls SunSynk declares the seconds it calls in, in its own code:
// `export const <X>_FROM_S = a, <X>_UNTIL_S = b` (history's STEP_FROM_S/STEP_UNTIL_S, R29), no call
// starting after b. A task with none calls from its cron start (its pg_sleep, else :00) with no end.
// It passes when it starts at or after 12 s and a call started at b, given the adapter's call timeout,
// ends by the next :00. call_fn's own timeout says nothing here: it waits at most 5 s and the function
// runs on in the background.
// Which tasks call SunSynk is TASKS below. A task of an edge function that imports the brand adapter
// (or plants.ts, poller.ts, sidejobs.ts) and is not on it fails, so a new one is sorted. history check
// and trim work in our database only (history_jobs('check'), q_prune_inverter_history).
// Not in npm test yet: plant-sync and temps call from :00 with no window today. SOLAR-790 (audit item
// 14) gives them one and adds this to npm test in the same change.
//   node scripts/side-job-timing.mjs     exit 0: none in the burst; 1: one or more
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
const BURST_END_S = 12;
// function -> task -> the file that declares its call seconds, or null: our database only
const TASKS = { 'plant-jobs': { sync: 'supabase/functions/_shared/sidejobs.ts' },
  history: { queue: 'supabase/functions/history/index.ts', temps: 'supabase/functions/history/temps.ts', check: null, trim: null } };
const TIMEOUT_S = Number(read('supabase/functions/_shared/brands/sunsynk/api.ts').match(/API_TIMEOUT_MS = ([\d_]+)/)?.[1].replace(/_/g, '')) / 1000;
if (!TIMEOUT_S) { console.error('api.ts: API_TIMEOUT_MS not found'); process.exit(1); }
const windowOf = (file) => { const m = read(file).match(/export const (\w*)FROM_S = (\d+), \1UNTIL_S = (\d+)/); return m && { from: Number(m[2]), until: Number(m[3]) }; };

// the reader's own start seconds, read from poll_shards: (i % n) * ms
const shards = read('supabase/schemas/functions/private/poll_shards.sql').match(/\(s\.i % (\d+)\) \* (\d+)/);
if (!shards) { console.error('poll_shards: start seconds not found'); process.exit(1); }
const lastStart = (Number(shards[1]) - 1) * Number(shards[2]) / 1000;
if (lastStart >= BURST_END_S) { console.error(`poll_shards: a group starts at ${lastStart} s, past the ${BURST_END_S} s burst end`); process.exit(1); }

// edge functions that call SunSynk
const FN = 'supabase/functions';
const calls = new Set(fs.readdirSync(path.join(ROOT, FN)).filter((d) => !d.startsWith('_') && d !== 'poll'
  && fs.statSync(path.join(ROOT, FN, d)).isDirectory()
  && fs.readdirSync(path.join(ROOT, FN, d)).some((f) => /\.m?ts$/.test(f) && !/_test\.ts$/.test(f)
    && /_shared\/(brands\/index|plants|poller|sidejobs)\.ts/.test(read(path.join(FN, d, f))))));

const def = read('supabase/schemas/functions/private/schedule_jobs.sql');
const jobs = [...def.matchAll(/\('([a-z0-9-]+)',\s*'([^']+)',\s*\$c\$([\s\S]*?)\$c\$\)/g)].map((m) => ({ name: m[1], sched: m[2], cmd: m[3] }));
if (jobs.length < 10) { console.error(`read ${jobs.length} jobs from schedule_jobs`); process.exit(1); }
const bad = [];
for (const j of jobs) {
  const sleep = Number(j.cmd.match(/pg_sleep\((\d+(?:\.\d+)?)\)/)?.[1] ?? 0);
  for (const m of j.cmd.matchAll(/call_fn\('([^'/?]+)[^']*',\s*(?:'\{"task":"(\w+)"[^']*'|jsonb_build_object\('task',\s*'(\w+)')?/g)) {
    const fn = m[1], task = m[2] ?? m[3] ?? null;
    if (!calls.has(fn)) continue;
    const file = TASKS[fn]?.[task];
    if (file === undefined) { bad.push(`${j.name}: ${fn} task ${task ?? '(none)'} is not sorted: add it to TASKS`); continue; }
    if (file === null) continue;
    const w = windowOf(file);
    const from = Math.max(sleep, w?.from ?? 0), last = w ? w.until + TIMEOUT_S : Infinity;
    if (from < BURST_END_S) bad.push(`${j.name} (${fn} ${task}): calls SunSynk from ${from} s past the minute, in the reader's burst [0, ${BURST_END_S}) s${w ? '' : `; declare its seconds in ${file}`}`);
    else if (last > 60) bad.push(`${j.name} (${fn} ${task}): a call may run to ${last} s, into the next minute's burst${w ? '' : `; declare its seconds in ${file}`}`);
  }
}
for (const b of bad) console.log('FAIL  ' + b);
console.log(`side jobs calling SunSynk (${[...calls].join(', ')}): ${bad.length ? bad.length + ' in the reader burst' : 'none in the reader burst'}`);
process.exit(bad.length ? 1 : 0);
