// SOLAR-690 live check (local stack): pg_cron's calls, as call_fn now makes them (x-run-background),
// every minute for 3 minutes: the history queue on 150 plants' full day of minutes, and all 20
// reader groups. Each call must be answered within 5 s; the reader's groups must still start on time.
import { execFileSync } from 'node:child_process';
const [api, key, db] = process.argv.slice(2);
const psql = (sql) => execFileSync('/opt/homebrew/opt/libpq/bin/psql', [db, '-X', '-A', '-t', '-c', sql], { encoding: 'utf8' }).trim();
const shards = psql(`select json_agg(json_build_object('shard', shard, 'shards', shards, 'delay_ms', delay_ms)) from private.poll_shards()`);
const hist = psql(`select json_agg(json_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards)) from history.shards() s`);
const call = async (path, body) => {
  const t0 = Date.now();
  const r = await fetch(`${api}/functions/v1/${path}`, { method: 'POST', body: JSON.stringify(body),
    headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json', 'x-run-background': '1' } });
  await r.text();
  return { path, shard: body.shard, status: r.status, ms: Date.now() - t0 };
};
const sleep = (ms) => new Promise((r) => setTimeout(r, Math.max(0, ms)));
const first = Math.ceil(Date.now() / 60000) * 60000;
const done0 = psql(`select count(*) from history.days where plant between 980000001 and 980000150 and status = 'done'`);
let worst = 0, over = 0, n = 0;
for (let i = 0; i < 3; i++) {
  await sleep(first + i * 60000 + 200 - Date.now());
  const res = await Promise.all([...JSON.parse(hist).map((b) => call('history', b)), ...JSON.parse(shards).map((b) => call('poll', b))]);
  for (const r of res) { n++; worst = Math.max(worst, r.ms); if (r.ms > 5000 || r.status !== 202) over++; }
  console.log(`minute ${i + 1}: ${res.length} calls, slowest answer ${Math.max(...res.map((r) => r.ms))} ms, statuses ${[...new Set(res.map((r) => r.status))]}`);
}
await sleep(first + 3 * 60000 + 30000 - Date.now());
const from = new Date(first).toISOString();
const starts = psql(`select count(started_at) from private.reader_starts where minute >= '${from}' and started_at < minute + interval '8 seconds'`);
const groups = JSON.parse(shards).length;
if (Number(starts) < groups * 3) { console.log(`only ${starts} of ${groups * 3} reader group starts inside 8 s`); over++; }
console.log('reader starts (s past the minute):', psql(`select json_agg(x order by x.m) from (select to_char(minute, 'HH24:MI') m, round(extract(epoch from max(started_at) - minute)::numeric, 1) latest, count(started_at) groups, count(recalled_at) recalls from private.reader_starts where minute >= '${from}' group by minute) x`));
const daysDone = Number(psql(`select count(*) from history.days where plant between 980000001 and 980000150 and status = 'done'`)) - Number(done0);
console.log('history days done in the 3 minutes:', daysDone);
if (daysDone < 1) { console.log('the history queue did no work'); over++; }
console.log(`${n} calls, slowest answer ${worst} ms, ${over} over 5 s or not 202`);
process.exit(over ? 1 : 0);
