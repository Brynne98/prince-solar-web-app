import { writeFileSync } from "node:fs";
const { outboxMail } = await import("./lib/email.mts");
const { mail } = await import("./lib/text.mts");
const out = process.argv[2];
const st = { state: "active", plan: "home", plan_name: "Home", interval: "month", currency: "ZAR", locale: "en-ZA", time_zone: "Africa/Johannesburg",
  at: "2026-12-13T08:00:00Z", next_charge_at: "2027-01-05T08:00:00Z", period_end: "2027-01-05T08:00:00Z", next_plan: "home", next_plan_name: "Home",
  next_interval: "month", next_amount_minor: 9900, owed_minor: 0, plants: [{ id: 1, name: "Home", chosen: true }], prices: [], card_type: "visa", last4: "4242",
  cancel_at: "2027-01-05T08:00:00Z", history_kept_until: "2027-02-04T08:00:00Z" };
const bill = { id: "b1", kind: "renewal", plan: "home", plan_name: "Home", interval: "month", amount_minor: 9900, currency: "ZAR", next_amount_minor: 9900,
  period_start: "2026-12-05T08:00:00Z", period_end: "2027-01-05T08:00:00Z", paid_at: "2026-12-05T08:00:00Z", reference: "psh_0b6f3c1e2d9a4f7b8c5e1a2d3f4b5c6d7e8f", card_type: "visa", last4: "4242" };
const cases = {
  "bill-receipt": { key: "receipt", state: st, bill },
  "bill-payment-failed": { key: "payment_failed", state: { ...st, state: "past_due", past_due_reason: "retrying", next_try_on: "2026-12-16T08:00:00Z", owed_minor: 9900, due_bill: bill, plan_ends_at: "2026-12-20T08:00:00Z" }, bill },
  "bill-cancel-booked": { key: "change_booked", state: st, event: { kind: "cancel", before: null, after: null } },
  "bill-renewal-soon": { key: "renewal_soon", state: { ...st, interval: "year", next_interval: "year", next_amount_minor: 99000 } },
};
for (const [n, m] of Object.entries(cases)) {
  try { const x = mail(m as any); if (!x) { console.log(n, "null"); continue; } writeFileSync(`${out}/${n}.html`, outboxMail(x).html); console.log(n, "ok", x.subject); }
  catch (e) { console.log(n, "ERR", (e as Error).message); }
}
