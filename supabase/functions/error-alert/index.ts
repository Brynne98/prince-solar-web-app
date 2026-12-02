// Error emails to admin@ (SOLAR-682; rules E1-E7 in reports/rework-step-4-messages.md). Two callers:
// - PostHog's error-tracking destination, on a new or reopened issue, with the ERROR_ALERT_KEY
//   secret in x-alert-key (verify_jwt is off for this function). A web-app issue is counted: a new
//   one as a failure (E1), a reopened one like any other note (E3); one from an older release than
//   this (app_version, a cached copy) as a note that is never mailed on its own (SOLAR-711). A function's issue is counted
//   already, by errors.ts, before PostHog's hourly cap.
// - cron (error-mail, every minute, the service key): sends the one email error_mail_take says is
//   due, a failing job check's first (SOLAR-758). Directly through the email sender, not the owner queue, so a stuck queue can't hide its
//   own errors. Nothing is sent unless NOTIFY_LIVE is "1" and RESEND_API_KEY is set.
import { timingSafeEqual } from "node:crypto";
import { Buffer } from "node:buffer";
import { noteError, olderRelease, serve } from "../_shared/errors.ts";
import { db } from "../_shared/db.ts";
import { denyUnlessServer } from "../_shared/server.ts";
import { errorMail, type ErrorItem, FROM_ALERTS } from "../_shared/email.ts";
import { heartbeat } from "../_shared/heartbeat.ts";
import { EMAIL_READY, EMAIL_URL, sendEmail, sendOutboxOne } from "../_shared/outbox.ts";

const KEY = Deno.env.get("ERROR_ALERT_KEY") ?? "";
const LIVE = Deno.env.get("NOTIFY_LIVE") === "1";
const TO = "admin@theronprince.co.za";

const same = (a: string, b: string) => {
  const x = Buffer.from(a), y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
};
const reply = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
const rpc = async <T>(fn: string, args: Record<string, unknown>): Promise<T> => {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data as T;
};

type Due = { key: string; what: "alert" | "summary"; day?: string; tz: string; items: ErrorItem[] };

serve("error-alert", async (req) => {
  if (req.method !== "POST") return reply(405, { error: "method not allowed" });
  const alertKey = req.headers.get("x-alert-key");
  if (alertKey !== null) {
    if (!KEY) return reply(503, { error: "not set up" });
    if (!same(alertKey, KEY)) return reply(401, { error: "unauthorized" });
    const b = await req.json().catch(() => null) as Record<string, unknown> | null;
    const trigger = b?.trigger === "reopened" ? "reopened" : b?.trigger === "created" ? "created" : null;
    if (!trigger) return reply(400, { error: "trigger must be created or reopened" });
    if (String(b!.function ?? "")) return reply(200, { ok: true, counted: false });   // counted by errors.ts
    const str = (v: unknown, n: number) => String(v ?? "").slice(0, n);
    // the web app's release on the error (SOLAR-711): from a cached older copy, counted but never
    // mailed on its own; no version sent keeps the rule before
    const oldApp = olderRelease(str(b!.app_version, 40));
    await rpc("error_notes_add", { p_notes: [{ fn: "web", kind: str(b!.name, 200) || "Unnamed error", n: 1,
      crashed: trigger === "created" && !oldApp, old_app: oldApp, sample: str(b!.description, 300) || null,
      // PostHog sends a failed call again: its event id makes the second one count nothing
      ref: b!.id ? `posthog:${str(b!.id, 90)}` : null }] });
    return reply(200, { ok: true, counted: true });
  }
  const denied = denyUnlessServer(req);
  if (denied) return denied;
  if (!LIVE || !EMAIL_READY) return reply(200, { live: false });
  const due = await rpc<Due | null>("error_mail_take", {});
  if (!due) return reply(200, { live: true, sent: null });
  const mail = errorMail(due);
  const res = await sendOutboxOne(sendEmail, EMAIL_URL,
    { id: 0, payload: { from: FROM_ALERTS, to: [TO], subject: mail.subject, html: mail.html, text: mail.text } }, due.key);
  // refused for good (400, 422): given up, so it never blocks the next one. Anything else: it
  // stays pending and goes again next minute under the same key; an outside fault, not a crash.
  const refused = res.status === 400 || res.status === 422;
  if (res.error && !refused) {
    noteError(`mail_service_${res.status || "network"}`, new Error(res.error), { hourly: true });
    return reply(200, { live: true, sent: null, again: due.key });
  }
  if (refused) {
    console.error(`error-alert: ${due.key} refused: ${res.error}`);
    await heartbeat("job_check", false);   // given up, so nobody reads it: Better Stack says it (SOLAR-758)
  }
  await rpc("error_mail_done", { p_key: due.key });
  return reply(200, { live: true, sent: refused ? null : due.key, ...(refused ? { refused: due.key } : {}) });
});
