// `billing` — takes money through Paystack (SOLAR-208, rebuilt for SOLAR-641). Every rule
// lives in the database (migrations 0240-0245, schema `billing`, reached through
// public.billing_v2); this only talks to Paystack and reports each answer back.
//
//   POST /billing/pay      the signed-in user, { plan, period?, plants, newCard?, due? } (due: the
//                          sum shown; another sum now: { quote }, nothing charged):
//                          a first plan or a restart (start_checkout) when no plan runs, else
//                          an upgrade (at period: monthly to yearly starts the year now, the same plan too). A restart first asks Paystack about card pages on the last
//                          renewal: one paid before the plan ended brings it back instead (SOLAR-644).
//                          { settle: true } pays the open renewal bill now ({ bill } from an
//                          email link: that bill, if it is still the owner's to pay);
//                          { card: true } checks a new card (Paystack's minimum, refunded).
//                          Charges the saved card when there is one; otherwise answers { url }
//                          for Paystack's card page, which comes back with ?reference=.
//   POST /billing/change   the signed-in user, { action: downgrade | interval (yearly to monthly) | cancel |
//                          undo_cancel, plan?, drop?, period? }: booked for the next
//                          billing date. Answers account_state.
//   POST /billing/verify   the signed-in user, { reference }: asks Paystack about that try;
//                          answers its status and the bill's kind, plan and period.
//   POST /billing/webhook  Paystack's notice of a payment, refund or dispute (HMAC-signed).
//                          Stored first (deduped on type, entity and status); answers non-2xx
//                          when it could not be processed, so Paystack sends it again.
//   POST /billing/follow-up  hourly outside the daily window. Verify and refund only.
//   POST /billing/run      pg_cron: the daily job (billing.run). Tries whose lease ran out
//                          are verified first, then the due charges, RUN_PARALLEL at a time for
//                          RUN_BUDGET_MS, then refunds owed or failed before, then stored notices
//                          that never finished (billing.events_to_replay).
//
// verify_jwt is off: Paystack has no Supabase session. Each route checks its caller.
// Secret: PAYSTACK_SECRET_KEY.
import { db } from "../_shared/db.ts";
import { denyUnlessServer } from "../_shared/server.ts";
import { noteError, serve, track } from "../_shared/errors.ts";
import { corsHeaders, json } from "../_shared/cors.ts";
import { createHmac, timingSafeEqual } from "node:crypto";
import { Buffer } from "node:buffer";
import { payClosed } from "../_shared/gate.ts";
import { cardNotSaved, commandFailed, heldRefunds, notFound, pool, REFUND_PAGE, refundIds, RUN_BUDGET_MS, RUN_PARALLEL, verifyStatus } from "./helpers.ts";

const SECRET = Deno.env.get("PAYSTACK_SECRET_KEY") ?? "";
// Local tests point this at a stand-in server.
const PAYSTACK = Deno.env.get("PAYSTACK_URL") ?? "https://api.paystack.co";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
// Secret: auth user ids allowed to pay on a test key in production, comma-separated (SOLAR-267).
const TEST_USERS = Deno.env.get("PAYSTACK_TEST_USERS") ?? "";
const TESTER_EMAILS = Deno.env.get("TESTER_EMAIL_PATTERN") ?? "";

type Tx = Record<string, unknown> & { status?: string; reference?: string };
type Charge = { reference: string; amount_minor: number; currency: string; auth_ref?: string; auth_email?: string };
type Applied = { action: string; status?: string; kind?: string; refund?: string | null; reason?: string; declined?: boolean;
  refund_also?: { refund: string; reference: string }[];
  hard?: boolean; pay_url?: string; user?: string | null; days_since_plan?: number | null };

/** Paystack's HTTP status; 0 when no answer came (timeout, network). */
class PaystackError extends Error {
  constructor(message: string, readonly status: number) { super(message); }
}

// Charges: RUN_PARALLEL at a time for RUN_BUDGET_MS (helpers.ts, SOLAR-719), inside the 150 s a
// call may run with the verifies and refunds around it.
const REFUND_BUDGET_MS = 10_000;
// Stored notices handed back by billing.events_to_replay, one at a time; the rest wait a day.
const REPLAY_BUDGET_MS = 15_000;
// Tries to ask Paystack about, apart from the new charges: 5 at a time for 30 s.
const VERIFY_PARALLEL = 5;
const VERIFY_BUDGET_MS = 30_000;

async function paystack<T>(method: "GET" | "POST", path: string, body?: unknown): Promise<T> {
  const what = `paystack ${path.split("?")[0].split("/").slice(0, 3).join("/")}`;
  const res = await fetch(PAYSTACK + path, {
    method,
    headers: { Authorization: `Bearer ${SECRET}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(30_000),
  }).catch((e) => { throw new PaystackError(`${what}: ${e instanceof Error ? e.message : e}`, 0); });
  const out = await res.json().catch(() => ({}));
  if (!res.ok || out.status !== true) throw new PaystackError(`${what} ${res.status}: ${out.message ?? ""}`, res.status);
  return out.data as T;
}

/** One billing command (public.billing_v2, service role only). */
async function bill<T>(cmd: string, args: Record<string, unknown> = {}, door = "billing_v2"): Promise<T> {
  const { data, error } = await db.rpc(door, { p_cmd: cmd, p_args: args });
  if (error) throw Object.assign(new Error(`${cmd}: ${error.message}`), { code: error.code });
  return data as T;
}

const verifyTx = (reference: string) => paystack<Tx>("GET", `/transaction/verify/${encodeURIComponent(reference)}`);

/** What the provider holds for a payment: the sum paid and every refund of it. Throws when it can't say. */
async function refundsHeld(reference: string) {
  const tx = await verifyTx(reference);
  return heldRefunds(reference, tx, await paystack("GET", `/refund?transaction=${tx.id}&perPage=${REFUND_PAGE}`));
}

/** Send a refund the database says is owed, and record the answer. Every request, at once or
 *  from the daily job, takes the one claim first (SOLAR-765); nothing is sent without it. A refund
 *  tried before is looked up, and only what is not on its way back is sent. No answer to
 *  the look-up, or to the send: failed (alerted), looked up on the daily job's next go. */
async function sendRefund(refund: string) {
  const c = await bill<{ reference: string; amount_minor: number | null; try: number; ask: boolean } | null>("claim_refund", { refund });
  if (!c) return;
  const left = async () => (await bill<{ send?: number }>("refund_checked",
    { refund, try: c.try, ...await refundsHeld(c.reference) })).send;
  let err: string | null = null;
  let id: string | null = null;
  try {
    // no amount: the whole payment; an amount: the rest after a refund made by hand
    const amount = c.ask ? await left() : c.amount_minor;
    if (c.ask && !amount) return;
    const r = await paystack<{ id?: number | string }>("POST", "/refund",
      amount ? { transaction: c.reference, amount } : { transaction: c.reference });
    id = r?.id != null ? String(r.id) : null;
  } catch (e) {
    err = e instanceof Error ? e.message : String(e);
    // "already exist": sent before, if the provider's list says so too
    if (/already/i.test(err) && !await left().catch(() => 1)) return;
    noteError("refund_refused", e, { ref: c.reference });
  }
  await bill("record_refund", { refund, try: c.try, error: err, provider_id: id });
}

/** Hand one Paystack answer to apply_payment; send any refund it owes; count it (user id only). */
async function report(reference: string, tx: Tx): Promise<Applied> {
  const r = await bill<Applied>("apply_payment", { reference, tx, claims: true });
  if (r.refund && (r.action === "refund" || r.kind === "card_check")) {
    if (r.action === "refund") {
      console.error(`billing ${reference}: not applied (${r.reason}): refunding`);
      noteError(`payment_${r.reason ?? "not_applied"}`, new Error(`${reference}: ${r.reason}: refunding`), { ref: reference });
    }
    await sendRefund(r.refund);
  }
  // a renewal charged meanwhile, sent back because the year was paid first (SOLAR-762)
  for (const x of r.refund_also ?? []) {
    console.error(`billing ${x.reference}: renewal refunded, the year was paid first (${reference})`);
    await sendRefund(x.refund);
  }
  const at = new Date().toISOString();
  if (r.user && r.action === "failed" && r.declined) {
    await track("payment_failed", r.user, reference, at, { renewal: r.kind === "renewal" }).catch(() => {});
  }
  if (r.user && r.action === "applied" && r.kind === "purchase") {
    await track("plan_started_done", r.user, reference, at,
      { returning: r.days_since_plan != null, days_since_plan: r.days_since_plan ?? null }).catch(() => {});
    // A purchase after the win-back email (SOLAR-328), read from the new tables (0246).
    const w = await bill<{ user: string; email_id: number; days: number; at: string } | null>("winback", { reference }, "billing_jobs")
      .catch(() => null);
    if (w) await track("winback_resubscribed_done", w.user, String(w.email_id), w.at, { days: w.days }).catch(() => {});
  }
  return r;
}

/** Ask Paystack about one try. Not found (said so): it never reached Paystack. No answer: left for the next
 *  call, and recorded on a renewal card page (a payment that may still land holds a restart; at 24
 *  hours after the plan ended the database fails the page instead, answered here as failed). */
async function verify(reference: string): Promise<Applied | null> {
  try {
    return await report(reference, await verifyTx(reference));
  } catch (e) {
    if (e instanceof PaystackError && notFound(e.status, e.message)) return await report(reference, { status: "not_found" });
    if (e instanceof PaystackError) {
      console.error(`billing verify ${reference}: ${e.message}`);
      const u = await bill<Applied>("verify_unanswered", { reference })
        .catch((err) => { noteError("verify_unanswered_failed", err, { ref: reference }); return null; });
      return u?.action === "failed" ? u : null;
    }
    throw e;
  }
}

/** Charge a saved card for a try already written. A timeout can still have taken the money:
 *  Paystack is asked before anything is called failed. */
async function charge(c: Charge): Promise<Applied> {
  let err: PaystackError;
  try {
    const tx = await paystack<Tx>("POST", "/transaction/charge_authorization", {
      authorization_code: c.auth_ref, email: c.auth_email, amount: c.amount_minor, currency: c.currency, reference: c.reference,
    });
    return await report(c.reference, tx);
  } catch (e) {
    if (!(e instanceof PaystackError)) throw e;
    err = e;
  }
  try {
    return await report(c.reference, await verifyTx(c.reference));
  } catch (e) {
    if (!(e instanceof PaystackError)) throw e;
    // Not found after Paystack refused the charge with a 400 (a dead card, "Email does not
    // match Authorization code"): a failed try. Anything else: unknown, verified before any new try.
    if (notFound(e.status, e.message) && err.status === 400) {
      return await report(c.reference, { status: "failed", reference: c.reference, gateway_response: err.message });
    }
    console.error(`billing charge ${c.reference}: ${err.message}; unknown`);
    noteError("charge_unknown", err, { ref: c.reference });
    return await report(c.reference, { status: "unknown", message: err.message });
  }
}

/** A webhook's event, the payment reference it names, and its dedupe entity and status. */
function parseEvent(ev: Record<string, any>) {
  const event = String(ev.event ?? "");
  const d = ev.data ?? {};
  // Only our own references; Paystack may send events for payments made elsewhere.
  let ref = "", entity = "", status = "";
  if (event === "charge.success") {
    ref = entity = String(d.reference ?? ""); status = String(d.status ?? "success");
  } else if (event.startsWith("refund.")) {
    // data is the refund, naming the payment in transaction_reference. Dashboard refunds come this way too.
    ref = String(d.transaction_reference ?? ""); status = event.slice("refund.".length);
    entity = String(d.id ?? d.refund_reference ?? ref);
  } else if (event.startsWith("charge.dispute.")) {
    ref = String(d.transaction?.reference ?? ""); status = String(d.status ?? event.slice("charge.dispute.".length));
    entity = String(d.id ?? ref);
  }
  return { event, ref, entity, status };
}

/** Handle one stored notice (its payment_events id), from the webhook or replayed by the daily
 *  job. False when it could not be processed: it stays unprocessed until sent again or the job's replay. */
async function handleEvent(id: number, ev: Record<string, any>, replay = false): Promise<boolean> {
  const { event, ref, status } = parseEvent(ev);
  const d = ev.data ?? {};
  try {
    if (event === "charge.success") {
      await report(ref, d as Tx);
    } else if (event.startsWith("refund.")) {
      if (status === "failed" && !replay) noteError("refund_failed", new Error(`refund ${ref} failed: ${d.reason ?? ""}`), { ref });
      // Paystack sends amount as a string ("10000", in cents) in its samples.
      const cents = Number(d.amount);
      await bill("record_refund_event", {
        reference: ref, status, ...refundIds(d),
        amount: Number.isSafeInteger(cents) && cents > 0 ? cents : null, reason: d.reason ?? null,
      });
    } else {
      // Lost: resolved with money given back (refund_amount above 0, or the merchant accepted it).
      const back = Number(d.refund_amount);
      const lost = event === "charge.dispute.resolve"
        && (d.status === "lost" || d.resolution === "merchant-accepted" || (Number.isFinite(back) && back > 0));
      if (!replay) noteError("dispute", new Error(`dispute ${ref}: ${event} ${status}${lost ? " (lost)" : ""}`), { ref });
      await bill("record_dispute", {
        reference: ref, event, status, lost, amount: Number.isSafeInteger(back) && back > 0 ? back : null,
        dispute_id: d.id != null ? String(d.id) : null,
      });
    }
    await bill("event_done", { id });
    return true;
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    console.error(`billing webhook ${event}: ${msg}`);
    if (!replay) noteError("webhook_failed", err);
    await bill("event_done", { id, error: msg }).catch(() => {});
    return false;
  }
}

async function signedInUser(req: Request) {
  const auth = req.headers.get("authorization") ?? "";
  const jwt = auth.startsWith("Bearer ") ? auth.slice(7) : "";
  if (!jwt) return null;
  const { data, error } = await db.auth.getUser(jwt);
  return error || !data?.user ? null : data.user;
}

const interval = (v: unknown) => v === "yearly" || v === "year" ? "year" : v === "monthly" || v === "month" ? "month" : null;
const uuid = (v: unknown) => typeof v === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v) ? v : null;
const ids = (v: unknown) => Array.isArray(v) ? v.filter(Number.isSafeInteger) : null;

serve("billing", async (req) => {
  const route = new URL(req.url).pathname.split("/").pop();
  const origin = req.headers.get("origin");
  const cors = corsHeaders(origin);
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405, cors);
  if (!SECRET) return json({ error: "payments not set up" }, 503, cors);

  if (route === "webhook") {
    // Signed with the secret key over the raw body (Paystack docs, "Verify event origin").
    const raw = await req.text();
    const want = createHmac("sha512", SECRET).update(raw).digest();
    const got = Buffer.from(req.headers.get("x-paystack-signature") ?? "", "hex");
    if (got.length !== want.length || !timingSafeEqual(got, want)) return json({ error: "bad signature" }, 401);
    const ev = JSON.parse(raw);
    const { event, ref, entity, status } = parseEvent(ev);
    if (!ref.startsWith("psh_")) return json({ ok: true }, 200);
    const e = await bill<{ id: number; process: boolean }>("event_begin",
      { provider: "paystack", type: event, entity, status, payload: ev });
    if (!e.process) return json({ ok: true, duplicate: true }, 200);
    if (!await handleEvent(e.id, ev)) return json({ error: "not recorded" }, 500);
    return json({ ok: true }, 200);
  }

  if (route === "run" || route === "follow-up") {
    const deny = denyUnlessServer(req);
    if (deny) return deny;
    const followUp = route === "follow-up";
    const r = await bill<{ busy?: boolean; verify: string[]; charges: Charge[]; refunds: { refund: string; reference: string }[];
      steps: Record<string, number> }>(followUp ? "follow_up" : "run", { claims: true });   // claims: each refund is claimed before it is sent
    if (r.busy) return json({ busy: true }, 200);
    const out = { verified: 0, charged: 0, applied: 0, failed: 0, pending: 0, unknown: 0, refund: 0, void: 0, left: 0, refunds: 0, replayed: 0, replay_left: 0 };
    // Unanswered tries first, on their own budget, so a slow Paystack cannot eat the charges'.
    const v = await pool(r.verify, VERIFY_PARALLEL, VERIFY_BUDGET_MS,
      (ref) => verify(ref).catch((e) => noteError("run_verify_failed", e, { ref })));
    out.verified = v.done.length;
    const c = await pool(followUp ? [] : r.charges, RUN_PARALLEL, RUN_BUDGET_MS, async (ch) => {
      out.charged++;
      const a = await charge(ch).catch((e) => {
        console.error(`billing run ${ch.reference}: ${e instanceof Error ? e.message : e}`);
        noteError("run_charge_failed", e, { ref: ch.reference });
        return null;
      });
      const k = (a?.action ?? "unknown") as keyof typeof out;
      if (k in out) out[k]++;
    });
    // Charges never started never reached Paystack: void, so the next call tries again.
    for (const ch of c.left) await report(ch.reference, { status: "not_found" }).catch(() => {});
    out.left = c.left.length;
    const refundsStart = Date.now();
    for (const f of r.refunds) {
      if (Date.now() - refundsStart >= REFUND_BUDGET_MS) break;
      await sendRefund(f.refund).catch((e) => noteError("run_refund_failed", e, { ref: f.reference }));
      out.refunds++;
    }
    // A follow-up never replays unrelated events or masks a missed daily run.
    if (followUp) return json(out, 200);
    // notices stored but never finished, an hour on: handled again (SOLAR-683)
    const replay = await bill<{ id: number; payload: Record<string, any> }[]>("events_to_replay")
      .catch((e) => { noteError("run_replay_failed", e); return []; });
    const rp = await pool(replay, 1, REPLAY_BUDGET_MS, async (x) => { if (await handleEvent(x.id, x.payload, true)) out.replayed++; });
    out.replay_left = rp.left.length;
    // the daily job's heartbeat (0246): billing.alerts lists it once it goes quiet
    await bill("heartbeat", { job: "billing-run", result: { ...out, steps: r.steps } }, "billing_jobs")
      .catch((e) => noteError("billing_heartbeat_failed", e, { hourly: true }));
    return json({ ...out, steps: r.steps }, 200);
  }

  const user = await signedInUser(req);
  if (!user) return json({ error: "sign in first" }, 401, cors);
  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "body must be JSON" }, 400, cors);
  }
  // 22023: a refused command ("pay the failed payment first", ...): say why.
  const refused = (e: unknown) => {
    const r = commandFailed(e, (kind, err) => noteError(kind, err, { user: user.id }));
    return json({ error: r.error }, r.status, cors);
  };

  if (route === "verify") {
    const ref = String(body.reference ?? "");
    if (!ref.startsWith("psh_")) return json({ error: "unknown reference" }, 400, cors);
    // Only the user who opened the try hears about it.
    const owner = await bill<{ user?: string; kind?: string; plan?: string | null; plan_name?: string | null;
      interval?: string | null; changed?: boolean } | null>("attempt_user", { reference: ref });
    if (owner?.user !== user.id) return json({ error: "unknown reference" }, 400, cors);
    const r = await verify(ref);
    // the bill's own facts, so the paid message is right even when the webhook settled it first
    return json({ status: verifyStatus(r), card_not_saved: cardNotSaved(r), kind: r?.kind ?? owner.kind ?? null, plan: owner.plan ?? null,
      plan_name: owner.plan_name ?? null, period: owner.interval ?? null, changed: owner.changed ?? false }, 200, cors);
  }

  if (route === "change") {
    const action = String(body.action ?? "");
    try {
      const state = action === "downgrade"
        ? await bill("downgrade", { user: user.id, plan: body.plan, drop: ids(body.drop) ?? [], interval: interval(body.period) })
        : action === "interval" ? await bill("switch_interval", { user: user.id, interval: interval(body.period) })
        : action === "cancel" ? await bill("cancel", { user: user.id, unpaid: uuid(body.unpaid) })
        : action === "undo_cancel" ? await bill("undo_cancel", { user: user.id })
        : null;
      if (!state) return json({ error: "unknown change" }, 400, cors);
      return json(state, 200, cors);
    } catch (e) {
      return refused(e);
    }
  }

  if (route !== "pay") return json({ error: "not found" }, 404, cors);
  const confirmedEmail = user.email_confirmed_at ? user.email ?? "" : "";
  if (payClosed(SECRET, SUPABASE_URL, TEST_USERS, user.id, TESTER_EMAILS, confirmedEmail)) return json({ error: "paid plans open soon" }, 503, cors);
  // The card page sends the user back here; only an allowed app origin.
  if (!origin || !cors["Access-Control-Allow-Origin"]) return json({ error: "origin not allowed" }, 403, cors);

  let inv: { invoice: string; kind: string; status: string; amount_minor: number; currency: string; saved_card: boolean };
  // an email's link names its bill: that bill is paid, or the owner hears why not (begin_attempt)
  const billId = uuid(body.bill);
  try {
    if (body.settle === true && billId) inv = { invoice: billId, kind: "renewal", status: "open", amount_minor: 0, currency: "", saved_card: false };
    else if (body.settle === true) inv = await bill("pay_now", { user: user.id });
    else if (body.card === true) inv = await bill("start_card_check", { user: user.id });
    else {
      const st = await bill<{ state: string; plan: string | null }>("account_state", { user: user.id });
      // extra places are never sold here: room above Family is set by hand (SOLAR-683)
      const args = { user: user.id, plan: String(body.plan ?? ""), plants: ids(body.plants),
        // the sum the review showed; another one is not charged (SOLAR-763)
        due: Number.isSafeInteger(body.due) ? body.due : null };
      // the interval the plans pop-up showed: monthly to yearly starts the year now (SOLAR-675)
      // a booking never becomes an upgrade
      if (body.book !== true && st.plan && (st.state === "active" || st.state === "past_due")) inv = await bill("upgrade", { ...args, interval: interval(body.period) });
      else {
        // A renewal card page paid just before the plan ended may only now be answered: asked
        // first, lease or not. Paid: the plan is back, no restart. Still processing or no answer:
        // start_checkout refuses (a payment is already in progress).
        for (const ref of await bill<string[]>("renewal_pages", { user: user.id })) {
          const r = await verify(ref);
          // a money-back page paid instead (it holds the plan too): owed no more, the new plan goes ahead
          if (r?.action === "applied" && r.kind === "renewal") return json({ status: "applied", renewal: true, reference: ref }, 200, cors);
        }
        inv = await bill("start_checkout", { ...args, interval: interval(body.period) ?? "month", book: body.book === true });
      }
    }
  } catch (e) {
    // the sum moved since the review (midnight, the plan ended): nothing is charged, the new one is shown
    if (/price changed/.test(e instanceof Error ? e.message : "")) {
      return json({ quote: await bill("quote", { user: user.id, plan: String(body.plan ?? ""), interval: interval(body.period) }) }, 200, cors);
    }
    return refused(e);
  }
  // a plan booked for the free plan's end: nothing is charged now
  if (inv.status === "booked") return json({ status: "applied", booked: true }, 200, cors);
  if (inv.status === "waived") return json({ status: "applied", waived: true }, 200, cors);

  // A card check and a new card go to the card page: a new card is the point.
  const channel = inv.saved_card && body.newCard !== true && body.card !== true && inv.kind !== "card_check" ? "saved_card" : "card_page";
  type Try = Charge & { busy?: boolean; verify?: string[]; url?: string };
  let t: Try;
  try {
    t = await bill<Try>("begin_attempt", { user: user.id, invoice: inv.invoice, channel });
    if (t.verify) {
      for (const ref of t.verify) await verify(ref);
      t = await bill<Try>("begin_attempt", { user: user.id, invoice: inv.invoice, channel });
    }
  } catch (e) {
    return refused(e);
  }
  if (t.busy || t.verify) return json({ error: "a payment is already in progress" }, 409, cors);
  // The card page for this bill is still open: the owner goes back to the same page.
  if (t.url) return json({ url: t.url, reference: t.reference }, 200, cors);

  if (channel === "saved_card") {
    const r = await charge(t);
    return json({ status: r.action, kind: inv.kind, reference: t.reference, url: r.pay_url ?? null }, 200, cors);
  }
  try {
    const page = await paystack<{ authorization_url: string }>("POST", "/transaction/initialize", {
      email: user.email, amount: t.amount_minor, currency: t.currency, reference: t.reference,
      channels: ["card"], callback_url: `${origin}/?tab=account&section=plan`,
    });
    // kept, so closing the page and trying again within its hour lands on the same page
    await bill("attempt_page", { reference: t.reference, url: page.authorization_url })
      .catch((e) => noteError("pay_page_not_saved", e, { user: user.id, ref: t.reference }));
    return json({ url: page.authorization_url, reference: t.reference }, 200, cors);
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    console.error(`billing pay ${t.reference}: ${msg}`);
    noteError("pay_failed", e, { user: user.id, ref: t.reference });
    await report(t.reference, { status: "not_found" }).catch(() => {});
    return json({ error: "could not reach Paystack" }, 502, cors);
  }
});
