// The seconds past the minute in which a side job may call the brand: the history queue, today's
// temperatures and the plant sync (SOLAR-794 B, SOLAR-790). The reader's groups start 0-4 s past the
// minute and are done by about 15 s; a side job starts from 20 s and starts no call after 40 s, so
// its calls on a login never meet that login's live read (a 429 there would cost the minute,
// SOLAR-701). scripts/side-job-timing.mjs checks every side job takes its seconds from here.
// No imports: the brand adapter enforces the end (Account.callUntil) without a cycle.
export const SIDE_FROM_S = 20, SIDE_UNTIL_S = 40;

/** ms to wait before a side job may call at this moment, or null when this minute's window has passed. */
export function sideWait(nowMs: number): number | null {
  const s = (nowMs % 60_000) / 1000;
  if (s < SIDE_FROM_S) return (SIDE_FROM_S - s) * 1000;
  return s <= SIDE_UNTIL_S ? 0 : null;
}

/** Epoch ms after which no call of this minute's window starts (Account.callUntil). */
export const sideUntil = (nowMs: number) => Math.floor(nowMs / 60_000) * 60_000 + SIDE_UNTIL_S * 1000;

/** Waits for this minute's window, at most maxWaitMs. The epoch ms after which no call starts, or
 *  null when the window has passed or is too far off. The end is the minute it was entered in: a
 *  wake-up in the next minute gets null, never that minute's window. */
export async function enterSideWindow(maxWaitMs = Infinity): Promise<number | null> {
  const now = Date.now(), wait = sideWait(now);
  if (wait == null || wait > maxWaitMs) return null;
  const until = sideUntil(now);
  if (wait > 0) await new Promise((r) => setTimeout(r, wait));
  return Date.now() > until ? null : until;
}

/** A call the window's end refused before it started: no brand call was made. */
export class PastCallWindow extends Error {}
