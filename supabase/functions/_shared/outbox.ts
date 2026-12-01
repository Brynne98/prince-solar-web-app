// The one email sender (SOLAR-682): every email goes through sendEmail. A second service is a
// second Post behind the same type. One call per row or per batch, under a key tied
// to those rows alone, so a retry after a lost answer is answered from the first send, whatever
// other rows are due by then. The service keeps a key for 24 hours.
import type { Rate } from "./pace.ts";
import { email } from "./resend.ts";
// rate: the reply's rate-limit headers, which set the pace (pace.ts).
export type Post = (url: string, body: unknown, key: string) =>
  Promise<{ status: number; error?: string; retryAfter?: string | null; rate?: Rate | null }>;

// the service today; a second one is a second file with the same shape
export const { url: EMAIL_URL, ready: EMAIL_READY, send: sendEmail } = email;

// msg.outbox email rows (SOLAR-645 step 4).
export const msgKey = (id: number) => `ms-${id}`;

/** A 409 counts as sent only when Resend's body says this key already sent the row and its
 *  words read again since differ (invalid_idempotent_request). The first call still in
 *  progress (concurrent_idempotent_requests), or any other 409, is retried: the retry under
 *  the same key is answered from the first send, so nothing goes twice and nothing is lost. */
export async function sendOutboxOne(post: Post, url: string, o: { id: number; payload: unknown }, key: string) {
  const res = await post(url, o.payload, key);
  return res.status === 409 && /invalid_idempotent_request/.test(res.error ?? "") ? { status: 200, ...(res.rate ? { rate: res.rate } : {}) } : res;
}
