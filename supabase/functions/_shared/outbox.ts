// The one email sender (SOLAR-682): every email goes through sendEmail, today to Resend. A second
// service is a second Post behind the same type. One call per row or per batch, under a key tied
// to those rows alone, so a retry after a lost answer is answered from the first send, whatever
// other rows are due by then. Resend keeps a key for 24 hours.
import { readRate, type Rate } from "./pace.ts";
// rate: the reply's rate-limit headers, which set the pace (pace.ts).
export type Post = (url: string, body: unknown, key: string) =>
  Promise<{ status: number; error?: string; retryAfter?: string | null; rate?: Rate | null }>;

export const RESEND_KEY = Deno.env.get("RESEND_API_KEY") ?? "";
// Local tests point this at a stand-in server. One email here, a batch at `${RESEND_URL}/batch`.
export const RESEND_URL = Deno.env.get("RESEND_URL") ?? "https://api.resend.com/emails";

/** One call. A network failure comes back as a status too, so the rows are retried. */
export const sendEmail: Post = async (url, body, key) => {
  try {
    const res = await fetch(url, {
      method: "POST",
      headers: { Authorization: `Bearer ${RESEND_KEY}`, "Content-Type": "application/json", "Idempotency-Key": key },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(15_000),
    });
    const rate = readRate(res.headers);
    return res.ok ? { status: res.status, rate } : { status: res.status, error: `resend ${res.status}: ${(await res.text()).slice(0, 200)}`,
                                                     retryAfter: res.headers.get("Retry-After"), rate };
  } catch (e) {
    return { status: 0, error: `resend: ${e instanceof Error ? e.message : e}` };
  }
};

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
