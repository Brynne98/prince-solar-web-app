#!/usr/bin/env node
// In scope: plant-sync (plant-jobs sync), history (task queue) and temps (history task temps), the jobs that call SunSynk.
// SOLAR-794 B: no side job calls SunSynk during the reader's burst. The reader's groups start 0, 2 or
// 4 s past the minute (private.poll_shards) and save before pages ask at 12 s, so its calls fall in
// [0, 12) s. Each task that calls SunSynk takes the seconds it calls in from the one side-job window,
// supabase/functions/_shared/side_window.ts (`export const SIDE_FROM_S = a, SIDE_UNTIL_S = b`; the
// adapter starts no call after b), by importing it in the file named below. A task whose file does
// not calls from its cron start (its pg_sleep, else :00) with no end.
// It passes when it starts at or after 12 s and a call started at b, given the adapter's call timeout,
// ends by the next :00. call_fn's own timeout says nothing here: it waits at most 5 s and the function
// runs on in the background.
// Which tasks call SunSynk is TASKS below. A task of an edge function that imports the brand adapter
// (or plants.ts, poller.ts, sidejobs.ts) and is not on it fails, so a new one is sorted. history check
// and trim work in our database only (history_jobs('check'), q_prune_inverter_history).
// In npm test since SOLAR-790 (audit item 14).
//   node scripts/side-job-timing.mjs     exit 0: none in the burst; 1: one or more
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
const BURST_END_S = 12;
// function -> task -> the file that declares its call seconds, or null: our database only
const TASKS = { 'plant-jobs': { sync: 'supabase/functions/plant-jobs/index.ts' },
  history: { queue: 'supabase/functions/history/index.ts', temps: 'supabase/functions/history/index.ts', check: null, trim: null } };
// the longest a call may run: the official API's or the web host's timeout
const api = read('supabase/functions/_shared/brands/sunsynk/api.ts');
const timeouts = ['API_TIMEOUT_MS', 'WEB_TIMEOUT_MS'].map((k) => Number(api.match(new RegExp(`${k} = ([\\d_]+)`))?.[1].replace(/_/g, '')) / 1000);
if (!timeouts.every((t) => t > 0)) { console.error('api.ts: API_TIMEOUT_MS or WEB_TIMEOUT_MS not found'); process.exit(1); }
const TIMEOUT_S = Math.max(...timeouts);
const WINDOW = 'supabase/functions/_shared/side_window.ts';
const windowOf = (file) => {
  if (!/from "[./]*_shared\/side_window\.ts"/.test(read(file))) return null;
  const m = read(WINDOW).match(/export const SIDE_FROM_S = (\d+), SIDE_UNTIL_S = (\d+)/);
  if (!m) { console.error(`${WINDOW}: SIDE_FROM_S / SIDE_UNTIL_S not found`); process.exit(1); }
  return { from: Number(m[1]), until: Number(m[2]) };
};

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
    if (from < BURST_END_S) bad.push(`${j.name} (${fn} ${task}): calls SunSynk from ${from} s past the minute, in the reader's burst [0, ${BURST_END_S}) s${w ? '' : `; take its seconds from ${WINDOW} in ${file}`}`);
    else if (last > 60) bad.push(`${j.name} (${fn} ${task}): a call may run to ${last} s, into the next minute's burst${w ? '' : `; take its seconds from ${WINDOW} in ${file}`}`);
  }
}
for (const b of bad) console.log('FAIL  ' + b);
console.log(`side jobs calling SunSynk (${[...calls].join(', ')}): ${bad.length ? bad.length + ' in the reader burst' : 'none in the reader burst'}`);
process.exit(bad.length ? 1 : 0);
