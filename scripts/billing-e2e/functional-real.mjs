// Billing paths against real Paystack TEST mode through the stack's own billing function.
// Card pages are finished by hand (checkout.mjs): watch E2E_PAGES for the next page and the option to pick.
//   E2E_KEY_FILE=<file with the test key> E2E_PAGES=<file> node scripts/billing-e2e/functional-real.mjs
// Exit 0 = every check passed.
import * as L from './lib.mjs';
import { checkout } from './checkout.mjs';
const { check, q } = L;
const RUN = Date.now().toString(36).slice(-5);
const nm = (s) => `r${RUN}-${s}`;
let plantSeq = Number(String(Date.now()).slice(-6)) * 10 + 3;
const sub = (n) => (L.rows(n).subs || []).at(-1) || {};
const lastInv = (n) => (L.rows(n).inv || []).at(-1) || {};
const mails = (n) => L.outbox(n).map((m) => m.kind);
const count = (a, k) => a.filter((x) => x === k).length;
const fresh = async (s, plants = 1) => { const n = nm(s); await L.user(n, Array.from({ length: plants }, () => ++plantSeq)); L.shift(n, '8 days'); return n; };
async function page(n, body, option) {
  const p = await L.pay(n, body);
  if (!p.url) throw new Error(`${n}: no card page: ${JSON.stringify(p)}`);
  const end = await checkout(p.url, p.reference, option);
  const v = await L.verify(n, p.reference);
  return { ...p, end, v };
}

// first payments: Home yearly (Success), Family monthly (bank check)
const a = await fresh('home-year');
const pa = await page(a, { plan: 'home', period: 'yearly', plants: L.plantIds(a) }, 'Success');
check('RA1', 'Home yearly first payment: R490 launch, a year (B4, B5, B8)', pa.v.status === 'applied' && lastInv(a).amt === 49000 && sub(a).iv === 'year', { pa, s: sub(a) });
check('RA1b', 'paying ends the free week that day (B8)', L.state(a).state === 'active', L.state(a).state);
const b = await fresh('fam-month', 3);
const pb = await page(b, { plan: 'family', period: 'monthly', plants: L.plantIds(b) }, 'Bank Authentication');
check('RA2', 'Family monthly after a bank check: R99 launch (B4, B5)', pb.v.status === 'applied' && lastInv(b).amt === 9900, { pb, s: sub(b) });

// declined page, then the same owner pays
const c = await fresh('declined');
const pc = await page(c, { plan: 'home', period: 'monthly', plants: L.plantIds(c) }, 'Declined');
check('RA3', 'declined card page: no plan, owner can try again', pc.end === 'failed' && L.state(c).state !== 'active', { pc, st: L.state(c).state, tries: L.rows(c).tries });
const pc2 = await page(c, { plan: 'home', period: 'monthly', plants: L.plantIds(c) }, 'Success');
check('RA3b', 'second try after a decline pays', pc2.v.status === 'applied' && L.state(c).state === 'active', pc2);

// a page left open is handed back on the next tap
const d = await fresh('abandon');
const d1 = await L.pay(d, { plan: 'home', period: 'monthly', plants: L.plantIds(d) });
await checkout(d1.url, d1.reference, 'abandon');
const d2 = await L.pay(d, { plan: 'home', period: 'monthly', plants: L.plantIds(d) });
check('RA4', 'an open card page is handed back, not a second one', d2.url === d1.url && d2.reference === d1.reference, { d1, d2 });

// renewal on the real saved card, then a card Paystack refuses for good
L.shift(b, '1 month 1 hour');
const r1 = await L.run();
check('RB1', 'renewal charged on the saved card (real charge_authorization)', lastInv(b).kind === 'renewal' && lastInv(b).st === 'paid', { r1, inv: lastInv(b), t: L.rows(b).tries.at(-1) });
const e = await fresh('hard');
const pe = await page(e, { plan: 'home', period: 'monthly', plants: L.plantIds(e) }, 'Success');
q(`update billing.payment_methods set auth_ref='AUTH_e2einvalid${RUN}' where account='${L.acc(e)}' and active`);
L.shift(e, '1 month 1 hour');
const r2 = await L.run();
const te = L.rows(e).tries.at(-1);
check('RB2', 'an authorization Paystack calls invalid: refused for good, past due (B14)', L.state(e).state === 'past_due' && te.hard === true, { pe: pe.v, r2, te });
await L.mail();
check('RB2m', 'card update email only (B23)', count(mails(e), 'card_update') === 1 && count(mails(e), 'payment_failed') === 0, mails(e));

// upgrade Home yearly to Family yearly on the saved card: the difference for the days left
L.shift(a, '30 days');
const s0 = sub(a);
const up = await L.pay(a, { plan: 'family', period: 'yearly', plants: L.plantIds(a) });
const left = (new Date(s0.pe) - Date.now()) / 864e5, len = (new Date(s0.pe) - new Date(s0.ps)) / 864e5;
const want = Math.round((99000 - 49000) * left / len);
check('RC1', 'upgrade charged on the saved card, prorated to the cent (B6)', up.status === 'applied' && Math.abs(lastInv(a).amt - want) <= 150 && sub(a).plan === 'family' && sub(a).pe === s0.pe,
  { up, amt: lastInv(a).amt, want, s: sub(a) });

// card check: R1 on a new card, refunded by the run (B21)
const pk = await page(a, { card: true }, 'Success');
await L.run();
const rf = (L.rows(a).refunds || []).at(-1) || {};
check('RC2', 'card check: new card in use, R1 refunded (B21)', L.rows(a).cards.filter((x) => x.active).length === 1 && (rf.amt === 100 || rf.amt === null) && ['pending', 'processed', 'sent'].includes(rf.st), { pk: pk.v, rf, cards: L.rows(a).cards });

// hand refund (as the dashboard does) of the renewal, with Paystack's own refund record sent as the notice
const rref = L.rows(b).tries.at(-1).ref;
const made = await L.ps('POST', '/refund', { transaction: rref });
const rec = made.data || {};
const ev = { event: 'refund.processed', data: { id: rec.id, status: 'processed', amount: String(rec.amount ?? 9900), currency: 'ZAR', transaction_reference: rref, refund_reference: rec.refund_reference ?? null, reason: 'e2e hand refund' } };
const h1 = await L.hook({ ...ev, event: 'refund.pending', data: { ...ev.data, status: 'pending' } });
const h2 = await L.hook(ev); const h3 = await L.hook(ev);
await L.mail();
check('RD1', 'hand refund: plan kept, one refund row, one refund email (B18)', L.state(b).state === 'active' && (L.rows(b).refunds || []).length === 1 && count(mails(b), 'refund') === 1,
  { made: made.status, h: [h1.status, h2.status, h3.status], rf: L.rows(b).refunds, mail: mails(b) });

// the real charge.success notice 10 times at once
const aref = L.rows(c).tries.find((t) => t.st === 'success').ref;
const many = await Promise.all(Array.from({ length: 10 }, () => L.hookSuccess(aref)));
check('RE1', 'real charge.success 10 times at once: 2xx each, one receipt', many.every((x) => x.status === 200) && count(mails(c), 'receipt') === 1, { st: many.map((x) => x.status), m: mails(c) });

await L.mail();
const { failed } = L.summary();
process.exit(failed.length ? 1 : 0);
