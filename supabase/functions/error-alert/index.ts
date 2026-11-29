// Error emails to admin@ (SOLAR-682; rules E1-E7 in reports/rework-step-4-messages.md). Two callers:
// - PostHog's error-tracking destination, on a new or reopened issue, with the ERROR_ALERT_KEY
//   secret in x-alert-key (verify_jwt is off for this function). A web-app issue is counted: a new
//   one as a failure (E1), a reopened one like any other note (E3). A function's issue is counted
//   already, by errors.ts, before PostHog's hourly cap.
// - cron (error-mail, every minute, the service key): sends the one email error_mail_take says is
//   due. Directly through the email sender, not the owner queue, so a stuck queue can't hide its
//   own errors. Nothing is sent unless NOTIFY_LIVE is "1" and RESEND_API_KEY is set.
import { timingSafeEqual } from "node:crypto";
import { Buffer } from "node:buffer";
import { serve } from "../_shared/errors.ts";
import { db } from "../_shared/db.ts";
import { denyUnlessServer } from "../_shared/server.ts";
import { errorMail, type ErrorItem, FROM_ALERTS } from "../_shared/email.ts";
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
    await rpc("error_notes_add", { p_notes: [{ fn: "web", kind: str(b!.name, 200) || "Unnamed error", n: 1,
      crashed: trigger === "created", sample: str(b!.description, 300) || null }] });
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
  // not sent: it stays pending and goes again next minute under the same key
  if (res.error) throw new Error(res.error);
  await rpc("error_mail_done", { p_key: due.key });
  return reply(200, { live: true, sent: due.key });
});
