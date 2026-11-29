// `notify-email` (SOLAR-645 step 2, cron every minute from 0257): the one email sender's run.
// Each run: the sweeps (email_sweep and billing's clock), then the urgent lane of the message
// outbox (alerts and billing emails, SOLAR-682), then the bulk lane (welcome, reports,
// history, ...). Both share one Resend pace, and a 429 holds both until its Retry-After.
// Pop-ups are notify-push. The building and sending is notify's (../notify/index.ts).
//
// Nothing is sent unless NOTIFY_LIVE is "1" and RESEND_API_KEY is set. Otherwise, and with
// ?dry=1, nothing is written.
import { denyUnlessServer } from "../_shared/server.ts";
import { noteError, reportError, serve } from "../_shared/errors.ts";
import { EMAIL_READY, json, LIVE, msgBulkPass, msgEmailPass, sweep } from "../notify/index.ts";

// The cron call times out at 55 s. Takes stop at these marks from the start; whatever
// is taken and not sent by DEADLINE_MS goes back untouched.
export const URGENT_MS = 38_000, BULK_MS = 45_000, DEADLINE_MS = 50_000;

export type Passes = {
  sweep: () => Promise<unknown>;
  alerts: (until: number, deadline: number) => Promise<unknown>;
  bulkOutbox: (until: number, deadline: number) => Promise<unknown>;
};

/** One run, in order: sweep, the urgent lane, the bulk lane. A failed pass stops nothing
 *  after it. A dry run does nothing: the outbox has no peek. */
export async function drain(p: Passes, started: number, dry: boolean) {
  if (dry) return { live: false };
  const swept = await p.sweep();
  const alerts = await p.alerts(started + URGENT_MS, started + DEADLINE_MS).catch((e) => {
    noteError("msg_email_pass_failed", e, { hourly: true });
    return { error: String(e?.message ?? e) };
  });
  const bulkOutbox = await p.bulkOutbox(started + BULK_MS, started + DEADLINE_MS).catch((e) => {
    noteError("msg_email_bulk_failed", e, { hourly: true });
    return { error: String(e?.message ?? e) };
  });
  return { live: true, swept, alerts, bulkOutbox };
}

if (import.meta.main) serve("notify-email", async (req) => {
  const denied = denyUnlessServer(req);
  if (denied) return denied;
  const dry = !LIVE || !EMAIL_READY || new URL(req.url).searchParams.get("dry") === "1";
  try {
    return json(await drain({
      sweep,
      alerts: (until, deadline) => msgEmailPass(until, deadline),
      bulkOutbox: msgBulkPass,
    }, Date.now(), dry));
  } catch (e) {
    await reportError("notify-email", e);
    console.error("notify-email failed:", e);
    return json({ error: String(e instanceof Error ? e.message : e) }, 500);
  }
});
