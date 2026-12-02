// deno test -A --node-modules-dir=none error-alert/check_mail_test.ts (SOLAR-758)
import { errorMail } from "../_shared/email.ts";

const ok = (c: boolean, what: string) => { if (!c) throw new Error(what); };
const item = (kind: string, sample: string | null = null) =>
  ({ fn: "check", kind, n: 1, first: "2026-12-01T20:52:30Z", last: "2026-12-01T20:52:30Z", sample });

Deno.test("a failing check's email names it, since when, and why", () => {
  const m = errorMail({ what: "alert", tz: "Africa/Johannesburg", items: [item("cron:trim", "reason: failed, message: <boom>")] });
  ok(m.subject === "Check failing: cron:trim", m.subject);
  ok(m.html.includes("cron:trim") && m.html.includes("22:52") && m.html.includes("&lt;boom&gt;"), "body");
});

Deno.test("several in one email: the first in the subject, every one in the body", () => {
  const m = errorMail({ what: "alert", tz: "Africa/Johannesburg", items: [item("cron:trim"), item("call:poll")] });
  ok(m.subject === "Check failing: cron:trim and 1 more", m.subject);
  ok(m.html.includes("cron:trim") && m.html.includes("call:poll"), "body");
});
