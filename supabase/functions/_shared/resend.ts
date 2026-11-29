// Resend, the email service today (SOLAR-682): its address, key and one call. Everything else
// sends through _shared/outbox.ts, so a second service is a second file like this one.
import { readRate } from "./pace.ts";
import type { Post } from "./outbox.ts";

const KEY = Deno.env.get("RESEND_API_KEY") ?? "";
// Local tests point this at a stand-in server. One email here, a batch at `${url}/batch`.
const URL_ = Deno.env.get("RESEND_URL") ?? "https://api.resend.com/emails";

/** One call. A network failure comes back as a status too, so the rows are retried. */
const send: Post = async (url, body, key) => {
  try {
    const res = await fetch(url, {
      method: "POST",
      headers: { Authorization: `Bearer ${KEY}`, "Content-Type": "application/json", "Idempotency-Key": key },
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

export const email = { url: URL_, ready: !!KEY, send };
