#!/usr/bin/env node
// SOLAR-794 B: no side job calls SunSynk during the reader's burst. The reader's groups start 0, 2 or
// 4 s past the minute (private.poll_shards) and save before pages ask at 12 s, so its calls fall in
// [0, 12) s. A cron job that reaches an edge function calling SunSynk (one whose code imports the
// brand adapter, plants.ts, poller.ts or sidejobs.ts), other than the reader itself, must start at or
// after 12 s (its pg_sleep before the call, else :00), and end before the next :00: its start plus
// the call's own time limit (call_fn's timeout, the longest it is allowed to run) at most 60 s.
// Not in npm test yet: plant-sync, temps and history fire at :00 today. SOLAR-790 (audit item 14)
// moves them and adds this to npm test in the same change.
//   node scripts/side-job-timing.mjs     exit 0: none in the burst; 1: one or more
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
const BURST_END_S = 12;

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
  const fns = [...j.cmd.matchAll(/call_fn\('([^'/]+)/g)].map((m) => m[1]).filter((f) => calls.has(f));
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
