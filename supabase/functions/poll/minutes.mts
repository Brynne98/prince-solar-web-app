// Each login's refresh minutes (SOLAR-650). The reader asks the inverter list itself only on its
// list minute of each ten, and only when it has none cached. The plant-sync side job re-reads the
// inverter and plant lists once a day, on the login's own minute of the day (SOLAR-790 item 14):
// when every login did both on the same minute, that minute carried all the extra the brand calls
// and detection writes. The minute comes from the login's uuid: its last 12 hex digits, away from
// the first 8 the shard hash uses (0246), so the logins of one shard still spread.
// Plain TypeScript with no imports: the test runs it under Node. Also the reader call's
// minute (SOLAR-711), at the end.

export const REFRESH_EVERY_MIN = 10;
export const SYNC_EVERY_MIN = 1440;

const idNumber = (id: string) => parseInt(id.replace(/-/g, "").slice(-12), 16) || 0;

/** 0-9: the minute of each ten the login re-reads its inverter list. */
export const listMinute = (id: string) => idNumber(id) % REFRESH_EVERY_MIN;

/** 0-1439: the minute of each UTC day the plant sync re-reads the login's inverter and plant lists. */
export const syncMinute = (id: string) => Math.floor(idNumber(id) / REFRESH_EVERY_MIN) % SYNC_EVERY_MIN;

/** Is `ts` (epoch seconds, on the minute) this login's list / daily sync minute? */
export const isListMinute = (id: string, ts: number) => (ts / 60) % REFRESH_EVERY_MIN === listMinute(id);
export const isSyncMinute = (id: string, ts: number) => (ts / 60) % SYNC_EVERY_MIN === syncMinute(id);

// ---------------------------------------------------------------------------
// The call (SOLAR-711). The reader job sends each group {shard, shards, delay_ms, ts} 10 s before
// minute ts (0305). An account belongs to exactly one shard, chosen by a stable hash of its uuid,
// so no two isolates ever work the same account (or refresh the same token) in the same minute.
// account: poll only this account, now. Linking a plant sends it (plant_bootstrap_kick, 0094) so the
// first live reading lands at once instead of at the next minute.
// recall: reader_watch called the group again; "early" when that was before the minute.
export type ShardSpec = { shard: number; shards: number; delayMs: number; account?: string; ts?: number; recall: boolean };

const MAX_DELAY_MS = 30_000; // never eat more of the minute than the cron job planned for

export function shardSpec(body: Record<string, unknown>): ShardSpec {
  const shards = Math.max(1, Math.floor(Number(body.shards) || 1));
  const shard = Math.min(shards - 1, Math.max(0, Math.floor(Number(body.shard) || 0)));
  const delayMs = Math.min(MAX_DELAY_MS, Math.max(0, Math.floor(Number(body.delay_ms) || 0)));
  const account = typeof body.account === "string" ? body.account : undefined;
  const ts = body.ts == null ? NaN : Number(body.ts);
  return { shard, shards, delayMs, account, ts: Number.isSafeInteger(ts) && ts % 60 === 0 ? ts : undefined,
           recall: body.recall === true || body.recall === "early" };
}

// A call naming a minute more than 50 s past, or more than 70 s ahead, reads nothing: that minute
// has had its run, or the call is not for this time at all. A call naming none is never too late.
export const LATE_S = 50, EARLY_S = 70;

/** The minute a call logs: the one it names, never the clock at arrival; a call without one (a
 *  one-login run, local dev) logs the minute it arrives in. ahead: it came before its minute.
 *  skip: why it reads nothing. */
export function callMinute(spec: ShardSpec, nowMs: number): { ts: number; ahead: boolean; skip?: string } {
  const ts = spec.ts ?? Math.floor(nowMs / 60_000) * 60;
  const ahead = ts - nowMs / 1000;
  const skip = spec.ts == null ? null : -ahead > LATE_S ? "call too late for its minute" : ahead > EARLY_S ? "call too early for its minute" : null;
  return { ts, ahead: ahead > 0, ...(skip ? { skip } : {}) };
}
