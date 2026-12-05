#!/usr/bin/env node
// In scope: plant-sync (plant-jobs sync), history (task queue) and temps (history task temps), the jobs that call SunSynk.
// SOLAR-794 B: no side job calls SunSynk during the reader's burst. The reader's groups start 0, 2 or
// 4 s past the minute (private.poll_shards) and save before pages ask at 12 s, so its calls fall in
// [0, 12) s. A cron job whose task calls SunSynk, other than the reader itself, must start at or after
// 12 s (its pg_sleep before the call, else :00), and end before the next :00: its start plus the
// call's own time limit (call_fn's timeout, the longest it is allowed to run) at most 60 s.
// Which tasks call SunSynk is the list below. A task of an edge function that imports the brand
// adapter (or plants.ts, poller.ts, sidejobs.ts) and is not on it fails, so a new one is sorted.
// history check and trim work in our database only (history_jobs('check'), q_prune_inverter_history).
// Not in npm test yet: plant-sync, temps and history fire at :00 today. SOLAR-790 (audit item 14)
// moves them and adds this to npm test in the same change.
//   node scripts/side-job-timing.mjs     exit 0: none in the burst; 1: one or more
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
const BURST_END_S = 12;
// function -> its tasks that call SunSynk, and those that work in our database only
const TASKS = { 'plant-jobs': { sunsynk: ['sync'], ours: [] }, history: { sunsynk: ['queue', 'temps'], ours: ['check', 'trim'] } };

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
  const fns = [...j.cmd.matchAll(/call_fn\('([^'/]+)',\s*(?:'\{"task":"(\w+)"[^']*'|jsonb_build_object\('task',\s*'(\w+)')?/g)]
    .map((m) => ({ fn: m[1], task: m[2] ?? m[3] ?? null })).filter((c) => calls.has(c.fn))
    .filter((c) => {
      const k = TASKS[c.fn];
      if (k?.sunsynk.includes(c.task)) return true;
      if (k?.ours.includes(c.task)) return false;
      bad.push(`${j.name}: ${c.fn} task ${c.task ?? '(none)'} is not sorted: add it to TASKS as calling SunSynk or not`);
      return false;
    }).map((c) => `${c.fn} ${c.task}`);
  if (!fns.length) continue;
  const at = Number(j.cmd.match(/pg_sleep\((\d+(?:\.\d+)?)\)/)?.[1] ?? 0);
  if (at < BURST_END_S) bad.push(`${j.name} (${fns.join(', ')}): starts ${at} s past the minute, in the reader's burst [0, ${BURST_END_S}) s`);
  for (const m of j.cmd.matchAll(/call_fn\('[^']+',[\s\S]*?,\s*(\d+)\)/g)) {
    const end = at + Number(m[1]) / 1000;
    if (end > 60) bad.push(`${j.name}: starts ${at} s with a ${Number(m[1]) / 1000} s limit, so it may run to ${end} s, into the next minute's burst`);
  }
}
for (const b of bad) console.log('FAIL  ' + b);
console.log(`side jobs calling SunSynk (${[...calls].join(', ')}): ${bad.length ? bad.length + ' in the reader burst' : 'none in the reader burst'}`);
process.exit(bad.length ? 1 : 0);
