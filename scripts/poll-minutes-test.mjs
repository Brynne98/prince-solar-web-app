#!/usr/bin/env node
// Each login's refresh minutes (SOLAR-650): stable, spread over all ten and all sixty
// minutes, apart within one shard, and the hourly minute never on a list minute.
// Run by `npm test`; exit 1 on a failure.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { isListMinute, isPlantsMinute, listMinute, plantsMinute } from '../supabase/functions/poll/minutes.mts';

// Fixed uuid-shaped ids (a hash of the index), so the spread checks give the same answer every run.
const ids = Array.from({ length: 6000 }, (_, i) => {
  const h = createHash('sha256').update(String(i)).digest('hex');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20, 32)}`;
});
const shardOf = (id, shards) => parseInt(id.slice(0, 8), 16) % shards; // 0246

// stable
for (const id of ids.slice(0, 50)) {
  assert.equal(listMinute(id), listMinute(id));
  assert.equal(plantsMinute(id), plantsMinute(id));
}

// in range, never both on one minute
for (const id of ids) {
  const l = listMinute(id), p = plantsMinute(id);
  assert.ok(l >= 0 && l < 10 && p >= 0 && p < 60);
  assert.notEqual(p % 10, l);
}

// spread: each bucket within 30% of even, for the fleet and within one shard of two
const spread = (list, f, n) => {
  const c = new Array(n).fill(0);
  for (const id of list) c[f(id)]++;
  const even = list.length / n;
  for (const k of c) assert.ok(Math.abs(k - even) < even * 0.3, `bucket ${k} vs ${even}`);
};
spread(ids, listMinute, 10);
spread(ids, plantsMinute, 60);
spread(ids.filter((id) => shardOf(id, 2) === 0), listMinute, 10);
spread(ids.filter((id) => shardOf(id, 5) === 0), listMinute, 10);

// the checks the poller makes, over one hour of minutes
const id = ids[0];
const hour = 1764000000 - (1764000000 % 3600);
const mins = Array.from({ length: 60 }, (_, i) => hour + i * 60);
assert.equal(mins.filter((ts) => isListMinute(id, ts)).length, 6);
assert.equal(mins.filter((ts) => isPlantsMinute(id, ts)).length, 1);
assert.equal(mins.filter((ts) => isListMinute(id, ts) && isPlantsMinute(id, ts)).length, 0);

console.log('poll-minutes-test: ok');

// The reader call's minute (SOLAR-711): the one the call names, never the clock at arrival.
{
  const { callMinute, shardSpec } = await import('../supabase/functions/poll/minutes.mts');
  const m = 1_764_547_200; // a minute, epoch seconds
  const spec = (b) => shardSpec({ shard: 0, shards: 1, delay_ms: 2000, ...b });
  // early: 10 s ahead, logs its own minute
  assert.deepEqual(callMinute(spec({ ts: m }), (m - 10) * 1000), { ts: m, ahead: true });
  // a little late (the round-minute crowd): still its minute
  assert.deepEqual(callMinute(spec({ ts: m }), (m + 7) * 1000), { ts: m, ahead: false });
  // over 60 s late: reads nothing, never the minute it arrived in
  const late = callMinute(spec({ ts: m }), (m + 65) * 1000);
  assert.equal(late.ts, m); assert.ok(late.skip);
  assert.ok(callMinute(spec({ ts: m }), (m + 51) * 1000).skip);
  // far ahead: reads nothing
  assert.ok(callMinute(spec({ ts: m }), (m - 71) * 1000).skip);
  // no ts (a one-login run, the old schedule): the minute it arrives in
  assert.deepEqual(callMinute(spec({}), (m + 3) * 1000 + 400), { ts: m, ahead: false });
  // ... and is never too late (a one-login run at 55 s)
  assert.deepEqual(callMinute(spec({}), (m + 55) * 1000), { ts: m, ahead: false });
  // a ts off the minute, or null, is no ts
  assert.equal(spec({ ts: m + 5 }).ts, undefined);
  assert.equal(spec({ ts: null }).ts, undefined);
  // recall: true or "early"; anything else is a plain call
  assert.equal(spec({ recall: true }).recall, true);
  assert.equal(spec({ recall: 'early' }).recall, true);
  assert.equal(spec({ recall: 'yes' }).recall, false);
  assert.equal(spec({}).delayMs, 2000);
}
