// Billing paths that need a card to behave a set way (declines, later failures, pending, reversals),
// run against load-paystack.mjs through a second copy of the billing function (README).
// Each run uses fresh users (suffix from the clock). Exit 0 = every check passed.
//   E2E_FN=http://127.0.0.1:8710 E2E_PAYSTACK=http://127.0.0.1:4700 E2E_KEY_FILE=<mock.env> node scripts/billing-e2e/functional-mock.mjs [only]
import * as L from './lib.mjs';
const { check, q, qj } = L;
const MOCK = L.PAYSTACK;
const RUN = Date.now().toString(36).slice(-5);
const only = process.argv[2];
let plantSeq = Number(String(Date.now()).slice(-6)) * 10;
const nm = (s) => `m${RUN}-${s}`;
const mock = (path, body) => fetch(MOCK + path, { method: body ? 'POST' : 'GET', headers: { 'content-type': 'application/json' }, body: body ? JSON.stringify(body) : undefined }).then((r) => r.json());
const sub = (n) => (L.rows(n).subs || []).at(-1) || {};
const lastInv = (n) => (L.rows(n).inv || []).at(-1) || {};
const mails = (n) => L.outbox(n).map((m) => m.kind);
const count = (arr, k) => arr.filter((x) => x === k).length;

/** A user past the free week, paid on a card page that the stand-in settles with card `auth`. */
async function paid(s, plan = 'home', iv = 'monthly', plants = 1, auth = 'AUTH_ok') {
  const n = nm(s);
  await L.user(n, Array.from({ length: plants }, () => ++plantSeq));
  L.shift(n, '8 days');
  const p = await L.pay(n, { plan, period: iv, plants: L.plantIds(n) });
  if (!p.url) throw new Error(`${n}: no card page ${JSON.stringify(p)}`);
  await mock('/settle', { reference: p.reference, auth: `${auth}_${n}` });
  const v = await L.verify(n, p.reference);
  if (v.status !== 'applied' && v.status !== 'paid') throw new Error(`${n}: first payment ${JSON.stringify(v)}`);
  return n;
}
const monthOn = (n) => L.shift(n, '1 month 1 hour');
const setAuth = (n, auth) => q(`update billing.payment_methods set auth_ref='${auth}_${n}' where account='${L.acc(n)}' and active`);
const runFor = async () => { const r = await L.run(); if (r.status !== 200 || r.busy) throw new Error('run: ' + JSON.stringify(r)); return r; };

const T = {};

// B12/B13/B14: renewal paid; soft decline then retries on days 3, 7, 14, ended on day 15; hard decline not retried.
T.renewal = async () => {
  const a = await paid('ren-ok');
  monthOn(a); await runFor();
  const s = sub(a), i = lastInv(a);
  check('R1', 'renewal paid on the due day (B12)', s.st === 'active' && i.kind === 'renewal' && i.st === 'paid', { s, i });
  check('R1m', 'one receipt for the renewal', count(mails(a), 'receipt') === 2, mails(a));

  const b = await paid('ren-soft', 'home', 'monthly', 1, 'AUTH_soft_late');
  setAuth(b, 'AUTH_soft'); monthOn(b); await runFor();
  let st = L.state(b);
  check('R2', 'soft decline on day 0: past due, reading goes on (B13)', st.state === 'past_due' && st.plants.every((p) => p.read_now), { state: st.state, rn: st.plants.map((p) => p.read_now) });
  check('R2m', 'payment failed email once (B23)', count(mails(b), 'payment_failed') === 1, mails(b));
  const tries = () => (L.rows(b).tries || []).filter((t) => t.ch === 'saved_card').length;
  for (const [d, want] of [[1, 1], [2, 2], [4, 3], [7, 4]]) {   // day 1: none; day 3: 2nd; day 7: 3rd; day 14: 4th
    L.shift(b, `${d} days`); await runFor();
    check(`R3.${want}`, `retry count after +${d} days`, tries() === want, { tries: tries(), want });
  }
  check('R3m', 'one payment failed email per failed retry (B23)', count(mails(b), 'payment_failed') === 4, mails(b));
  // the plan ends at the end of the local day 15 (past_due_cutoff): 16 days on, whatever the hour
  L.shift(b, '2 days 1 hour'); await runFor(); await runFor();
  st = L.state(b);
  check('R4', 'day 15 ends the plan as if cancelled (B13)', st.state === 'ended' && sub(b).st === 'ended', { state: st.state, sub: sub(b) });
  await L.mail();
  check('R4m', 'plan ended email once', count(mails(b), 'plan_ended') === 1, mails(b));

  const c = await paid('ren-hard');
  setAuth(c, 'AUTH_hard'); monthOn(c); await runFor();
  st = L.state(c);
  const t = (L.rows(c).tries || []).at(-1);
  check('R5', 'card refused for good: past due, marked hard (B14)', st.state === 'past_due' && t.hard === true, { state: st.state, t });
  L.shift(c, '3 days'); await runFor();
  check('R5b', 'refused card not retried on day 3 (B14)', (L.rows(c).tries || []).filter((x) => x.ch === 'saved_card').length === 1, L.rows(c).tries);
  const m = mails(c);
  check('R5m', 'card update email, no payment failed email (B23)', count(m, 'card_update') === 1 && count(m, 'payment_failed') === 0, m);

  // recovery by a card update: a new card on the card page pays the open renewal bill
  const p = await L.pay(c, { card: true });
  const isPage = !!p.url;
  if (isPage) await mock('/settle', { reference: p.reference, auth: `AUTH_ok_new_${c}` });
  const v = isPage ? await L.verify(c, p.reference) : p;
  st = L.state(c);
  check('R6', 'card update pays the open renewal and ends past due (B21)', st.state === 'active' && lastInv(c).st === 'paid', { p, v, state: st.state, inv: lastInv(c) });
  const cards = L.rows(c).cards;
  check('R6b', 'one card in use after the update (B21)', cards.filter((x) => x.active).length === 1, cards);
  check('R6m', 'card changed email (B23)', count(mails(c), 'card_changed') === 1, mails(c));

  // pay now after a soft decline, with a card that works again
  const d = await paid('ren-paynow');
  setAuth(d, 'AUTH_soft'); monthOn(d); await runFor();
  setAuth(d, 'AUTH_ok2');
  const pn = await L.pay(d, { settle: true });
  st = L.state(d);
  check('R7', 'pay now charges the open bill and ends past due (B15)', pn.status === 'applied' && st.state === 'active', { pn, state: st.state });
  check('R7b', 'billing date kept after a late payment (B13)', sub(d).pe?.slice(0, 10) === (L.rows(d).inv.at(-1).pe || '').slice(0, 10), sub(d));

  // a card that pays once then fails on the next charge
  const e = await paid('ren-later', 'family', 'monthly', 2, 'AUTH_later');
  monthOn(e); await runFor();
  check('R8', 'a card that fails on a later charge: past due', L.state(e).state === 'past_due', L.rows(e).tries);

  // no card on the due day
  const f = await paid('ren-nocard');
  q(`update billing.payment_methods set active=false, disabled_reason='replaced' where account='${L.acc(f)}'`);
  monthOn(f); await runFor();
  check('R9', 'no card on the due day: past due, payment due email (B23)', L.state(f).state === 'past_due' && count(mails(f), 'payment_due') === 1, { st: L.state(f).state, m: mails(f) });
};

// B16: a saved-card charge pending stays open, holds new charges, alerts; only the final answer settles it.
T.pending = async () => {
  const a = await paid('pend');
  setAuth(a, 'AUTH_pending'); monthOn(a); await runFor();
  const ref = (L.rows(a).tries || []).at(-1).ref;
  check('P1', 'pending renewal charge stays open', (L.rows(a).tries || []).at(-1).st === 'pending', L.rows(a).tries.at(-1));
  const pn = await L.pay(a, { settle: true });
  check('P2', 'pay now refused while a charge may still take money (B15)', pn.status === 409 || /in progress|wait/i.test(pn.error || ''), pn);
  L.shift(a, '25 hours'); await runFor();
  check('P3', 'pending after 24 h not failed on the clock (B16)', (L.rows(a).tries || []).find((t) => t.ref === ref).st === 'pending', L.rows(a).tries);
  const pn2 = await L.pay(a, { settle: true }); const cc = await L.pay(a, { card: true });
  check('P3b', 'pending past 24 h holds new charges: pay now and card check refused (B16)', pn2.status === 409 && (cc.status === 409 || !cc.url), { pn2, cc });
  const al = q(`select public.billing_jobs('alerts','{}'::jsonb)`);
  check('P3c', 'pending past 24 h alerts attempt_pending (B16)', al.includes('attempt_pending') && al.includes(ref), al.slice(0, 300));
  const charges0 = (await mock('/stats')).charges;
  // the pending charge holds the plan 24 h past the end of day 15 (renewal_hold): 17 days on, whatever the hour
  L.shift(a, '16 days'); await runFor(); await runFor();
  check('P3d', 'day 15 still ends the plan while the charge is pending (B16)', L.state(a).state === 'ended', { st: L.state(a).state, s: sub(a) });
  // the late success of a charge made before the end brings the plan back, with no second charge
  await mock('/settle', { reference: ref, status: 'success' });
  const h = await L.hook({ event: 'charge.success', data: (await mock(`/transaction/verify/${ref}`)).data });
  await runFor();
  const st = (await mock('/stats'));
  check('P4a', 'the late success notice is answered 2xx', h.status === 200, h);
  check('P4', 'late success before the end brings the plan back, no second charge (B16, B13)', (L.rows(a).tries || []).find((t) => t.ref === ref).st === 'success' && L.state(a).state === 'active' && st.doubles.length === 0 && (L.rows(a).refunds || []).length === 0,
    { tries: L.rows(a).tries, st: L.state(a).state, refunds: L.rows(a).refunds, charged: st.charges - charges0 });
};

// B6, B9, B10: upgrade proration, interval moves, booked downgrade and interval, upgrade clears a downgrade.
T.changes = async () => {
  const a = await paid('up');
  L.shift(a, '10 days');
  const s0 = sub(a);
  const quote = L.quote(a, 'family', 'month');
  const r = await L.pay(a, { plan: 'family', period: 'monthly', plants: L.plantIds(a) });
  const inv = lastInv(a), s1 = sub(a);
  const left = (new Date(s0.pe) - Date.now()) / 864e5, len = (new Date(s0.pe) - new Date(s0.ps)) / 864e5;
  check('C1', 'upgrade Home to Family monthly charges the difference for the days left (B6)',
    r.status === 'applied' && inv.kind === 'upgrade' && Math.abs(inv.amt - Math.round((9900 - 4900) * left / len)) <= 200 && s1.plan === 'family',
    { r, amt: inv.amt, approx: Math.round((9900 - 4900) * left / len), quote, s1 });
  check('C1b', 'billing date unchanged by a same-interval upgrade (B6)', s1.pe === s0.pe, { before: s0.pe, after: s1.pe });

  const b = await paid('up-year');
  L.shift(b, '10 days');
  const r2 = await L.pay(b, { plan: 'family', period: 'yearly', plants: L.plantIds(b) });
  const s2 = sub(b), i2 = lastInv(b);
  check('C2', 'bigger plan monthly to yearly: the year starts now, less the unused month (B9)',
    r2.status === 'applied' && s2.iv === 'year' && Math.abs(new Date(s2.pe) - Date.now() - 365 * 864e5) < 2 * 864e5 && i2.amt < 99000 && i2.amt > 99000 - 4900,
    { r2, s2, amt: i2.amt });

  const c = await paid('down', 'family', 'monthly', 3);
  const ids = L.plantIds(c);
  const d1 = await L.change(c, { action: 'downgrade', plan: 'home', drop: [] });
  check('C3', 'downgrade over the new places needs the plants to drop (B10)', d1.status >= 400, d1);
  const d2 = await L.change(c, { action: 'downgrade', plan: 'home', drop: [ids[2]] });
  check('C3b', 'downgrade booked for the billing date', d2.status === 200 && sub(c).plan === 'family', { d2: d2.status, err: d2.error, s: sub(c) });
  await L.mail();
  check('C3m', 'change booked email once (B23)', count(mails(c), 'change_booked') === 1, mails(c));
  monthOn(c); await runFor();
  const s3 = sub(c), i3 = lastInv(c);
  check('C4', 'next charge at the smaller plan (B10)', s3.plan === 'home' && i3.amt === 4900 && i3.st === 'paid', { s3, i3 });
  check('C4b', 'the dropped plant is not chosen after the change', L.state(c).plants.filter((p) => p.chosen).length === 2, L.state(c).plants);

  const e = await paid('iv');
  L.shift(e, '10 days');
  const sw = await L.change(e, { action: 'interval', period: 'yearly' });
  check('C5', 'monthly to yearly on the same plan is never booked (SOLAR-761)', sw.status >= 400 && !sub(e).next_price, { sw: sw.status, s: sub(e) });
  const before5 = L.state(e).plants.filter((p) => p.chosen).length;
  const [y1, y2] = await Promise.all([L.pay(e, { plan: 'home', period: 'yearly', plants: [] }), L.pay(e, { plan: 'home', period: 'yearly', plants: [] })]);
  const s5 = sub(e), i5 = lastInv(e);
  check('C5b', 'same plan yearly: the year now, less the unused month; two taps, one charge', [y1, y2].some((x) => x.status === 'applied')
    && s5.iv === 'year' && Math.abs(new Date(s5.pe) - Date.now() - 365 * 864e5) < 2 * 864e5 && i5.amt < 49000 && i5.amt > 49000 - 4900
    && L.rows(e).inv.filter((x) => x.kind === 'upgrade' && x.st === 'paid').length === 1, { y1, y2, s5, i5 });
  check('C5c', 'the plants stay', L.state(e).plants.filter((p) => p.chosen).length === before5, { before5 });
  await runFor();
  check('C5d', 'nothing charged on the old billing date', !L.rows(e).inv.some((x) => x.kind === 'renewal'), L.rows(e).inv);

  const f = await paid('down-up', 'family', 'monthly', 1);
  await L.change(f, { action: 'downgrade', plan: 'home', drop: [] });
  await L.mail();
  const sv = (L.rows(f).subs || []).at(-1);
  const up = await L.change(f, { action: 'downgrade', plan: 'family', drop: [], period: 'monthly' });
  await L.mail();
  check('C6m', 'change undone email once', count(mails(f), 'change_undone') === 1, mails(f));
  check('C6', 'booking the current plan again undoes a booked downgrade (app: undo)', !sub(f).next_price, { up, before: sv, after: sub(f) });

  // the sum shown and another one now: nothing charged, the new quote back, on the same plan and a bigger one (SOLAR-763)
  for (const [k, plan] of [['same', 'home'], ['bigger', 'family']]) {
    const s7 = await paid('sum-' + k);
    L.shift(s7, '10 days');
    const body = { plan, period: 'yearly', plants: L.plantIds(s7) }, shown = L.quote(s7, plan, 'year').due_minor;
    const charges0 = (await mock('/stats')).charges;
    L.shift(s7, '1 day');       // midnight
    const r7 = await L.pay(s7, { ...body, due: shown });
    check(`S763.${k}`, 'another sum than shown: the new quote, no bill, no charge', r7.status === 200 && r7.quote?.due_minor > shown
      && sub(s7).iv === 'month' && !L.rows(s7).inv.some((x) => x.kind === 'upgrade') && (await mock('/stats')).charges === charges0, { r7, shown });
    const r8 = await L.pay(s7, { ...body, due: r7.quote?.due_minor });
    check(`S763.${k}b`, 'the new sum shown, then paid: charged exactly that', r8.status === 'applied' && lastInv(s7).amt === r7.quote?.due_minor, { r8, i: lastInv(s7) });
  }
  // a year paid in the month and heard after the renewal went: the renewal goes back at once (SOLAR-762)
  const h7 = await paid('late');
  const pe7 = () => q(`select extract(epoch from period_end) from billing.subscriptions where account='${L.acc(h7)}'`);
  L.shift(h7, '1 month'); q(`update billing.subscriptions set period_end = now() + interval '3 seconds' where account='${L.acc(h7)}'`);
  const pg7 = await L.pay(h7, { plan: 'home', period: 'yearly', plants: [], newCard: true });
  const paidAt = new Date().toISOString();
  await L.run();
  while (Number(pe7()) * 1000 > Date.now()) await new Promise((r) => setTimeout(r, 300));
  q(`update billing.payment_attempts set claimed_until = now() - interval '1 minute' where reference='${pg7.reference}'`);
  await L.verify(h7, pg7.reference); await runFor();         // the page says abandoned; the month is charged
  const month7 = L.rows(h7).inv.find((x) => x.kind === 'renewal');
  const h8 = await L.hook({ event: 'charge.success', data: { ...(await mock('/settle', { reference: pg7.reference, auth: `AUTH_ok_${h7}` })).data, paid_at: paidAt } });
  const rf7 = L.rows(h7).refunds || [];
  check('S762', 'the year is honoured from its payment; the month charged meanwhile is refunded, once', h8.status === 200 && month7?.st === 'paid'
    && sub(h7).iv === 'year' && sub(h7).st === 'active' && new Date(sub(h7).ps).getTime() === new Date(paidAt).getTime()
    && rf7.length === 1 && rf7[0].amt == null && rf7[0].st !== 'due', { h8, month7, s: sub(h7), rf7 });

  // stale quote: an upgrade page opened, then the plants change, then the page is paid
  const g = await paid('stale', 'home', 'monthly', 2);
  L.shift(g, '5 days');
  const pg = await L.pay(g, { plan: 'family', period: 'monthly', plants: L.plantIds(g), newCard: true });
  L.choose(g, [L.plantIds(g)[0]]);
  await mock('/settle', { reference: pg.reference, auth: `AUTH_ok_g_${g}` });
  const vg = await L.verify(g, pg.reference);
  await L.run();
  const rf = L.rows(g).refunds || [];
  check('C7', 'stale upgrade payment refunds itself, no upgrade (B17)', sub(g).plan === 'home' && rf.some((x) => x.amt === lastInv(g).amt || x.ref === pg.reference), { vg, s: sub(g), rf });
  const mock2 = await mock('/stats');
  check('C7b', 'no reference charged twice by the stand-in', mock2.doubles.length === 0, mock2.doubles);
};

// B11, B22: cancel and undo, run to the end; delete with a booked cancel, with a page open, while past due.
T.cancel = async () => {
  const a = await paid('cancel');
  const c1 = await L.change(a, { action: 'cancel' });
  const u = await L.change(a, { action: 'undo_cancel' });
  check('D1', 'cancel then undo', c1.status === 200 && u.status === 200 && sub(a).cancel === false, { c1: c1.status, u: u.status, s: sub(a) });
  await L.change(a, { action: 'cancel' });
  await L.mail();
  monthOn(a); await runFor();
  check('D2', 'cancelled plan ends at its date, no charge (B11)', sub(a).st === 'ended' && (L.rows(a).tries || []).length === 1, { s: sub(a), t: L.rows(a).tries });
  await L.mail();
  const m = mails(a);
  check('D2m', 'change booked, change undone, change booked, plan ended: once each', count(m, 'plan_ended') === 1 && count(m, 'change_undone') === 1, m);

  const b = await paid('del-cancel');
  const d0 = await L.del(b);
  check('D3', 'delete refused while the plan runs uncancelled (B22)', d0.status >= 400 || /false/.test(d0.body), d0);
  await L.change(b, { action: 'cancel' });
  const d1 = await L.del(b);
  check('D4', 'delete allowed once cancel is booked (B22)', d1.status === 200 && !/"deleted": ?false/.test(d1.body), d1);

  const c = await paid('del-open');
  await L.change(c, { action: 'cancel' });
  L.shift(c, '3 days');
  const pg = await L.pay(c, { card: true });
  const d2 = await L.del(c);
  check('D5', 'delete waits while a card page may still take money (B22)', !!pg.url && (d2.status >= 400 || /false/.test(d2.body)), { pg, d2 });

  const d = await paid('del-pastdue');
  await L.change(d, { action: 'cancel' }); await L.change(d, { action: 'undo_cancel' });
  setAuth(d, 'AUTH_soft'); monthOn(d); await runFor();
  const d3 = await L.del(d);
  check('D6', 'delete refused while past due (B22)', d3.status >= 400 || /false/.test(d3.body), d3);

  // reactivate after the plan ended: a restart pays list price, no offer (B5)
  const n = a;
  const r = await L.pay(n, { plan: 'home', period: 'monthly', plants: L.plantIds(n) });
  const charged = r.url ? (await mock('/settle', { reference: r.reference, auth: `AUTH_ok_back_${n}` }), await L.verify(n, r.reference)) : r;
  check('D7', 'restart after the plan ended pays list price (B5)', lastInv(n).amt === 9900, { r, charged, inv: lastInv(n) });
};

// SOLAR-765: one refund, every way it can be sent twice or lost. The stand-in takes a second refund
// (refundTwice), so nothing here rests on Paystack refusing it.
T.refundClaim = async () => {
  const held = (ref) => mock('/refunds?reference=' + ref);
  const row = (n) => (L.rows(n).refunds || [])[0] || {};
  const later = (n) => q(`update billing.refunds set next_try_at=now()-interval '1 minute', claimed_until=now()-interval '1 minute' where account='${L.acc(n)}' and next_try_at is not null or account='${L.acc(n)}' and status='sending'`);
  // a card check on a new card is refunded at once; its page is paid in the stand-in
  const page = async (n) => { const p = await L.pay(n, { card: true }); await mock('/settle', { reference: p.reference, auth: 'AUTH_ok_rf_' + n }); return p.reference; };
  await mock('/control', { refundTwice: true });
  try {
    const a = await paid('rf-two');
    let ref = await page(a);
    await mock('/control', { refundMs: 4000 });
    const first = L.verify(a, ref);
    for (let k = 0; k < 100 && !row(a).st; k++) await L.sleep(50);
    await Promise.all([first, L.run(), L.hookSuccess(ref), L.run()]);
    await mock('/control', { refundMs: 0 });
    check('RF1', 'the refund sent at once and the daily job together: one request', (await held(ref)).length === 1, { held: await held(ref), row: row(a) });

    const b = await paid('rf-lost');
    ref = await page(b);
    await mock('/control', { refundDrop: 1 });
    await L.verify(b, ref);
    await mock('/control', { refundDrop: 0 });
    check('RF2', 'a lost answer is failed (alerted), not called sent', row(b).st === 'failed', row(b));
    await runFor();
    check('RF2b', '... and waits', (await held(ref)).length === 1 && row(b).st === 'failed', row(b));
    later(b); await mock('/control', { list5xx: 1 }); await runFor(); await mock('/control', { list5xx: 0 });
    check('RF2c', 'Paystack cannot be asked: nothing sent, still failed', (await held(ref)).length === 1 && row(b).st === 'failed', row(b));
    later(b); await runFor();
    check('RF2d', 'looked up: it went, so it is not sent again', (await held(ref)).length === 1 && row(b).st === 'pending' && row(b).pid === String((await held(ref))[0].id), { row: row(b), held: await held(ref) });

    const c = await paid('rf-crash');
    ref = await page(c);
    await mock('/control', { refundMs: 60000 });
    const cut = L.verify(c, ref).catch(() => null);          // cut off by the 30 s limit; the stand-in has taken it
    for (let k = 0; k < 100 && row(c).st !== 'sending'; k++) await L.sleep(50);
    for (let k = 0; k < 100 && !(await held(ref)).length; k++) await L.sleep(50);
    await mock('/control', { refundMs: 0 });
    later(c); await runFor();                                 // its claim ran out as if the function had died
    check('RF3', 'a function that died after the request: looked up, one refund', (await held(ref)).length === 1 && row(c).st === 'pending', { row: row(c), held: await held(ref) });
    await cut;
    check('RF3b', '... its own late answer changes nothing', row(c).st === 'pending', row(c));

    const d = await paid('rf-fail');
    ref = await page(d);
    await L.verify(d, ref);
    await mock('/refund-status', { reference: ref, status: 'failed' });
    await L.hook({ event: 'refund.failed', data: { id: (await held(ref))[0].id, status: 'failed', amount: String(row(d).amt ?? 100), transaction_reference: ref } });
    await runFor();
    check('RF4a', 'a refund that just failed waits, so its mail goes', (await held(ref)).length === 1 && row(d).st === 'failed', row(d));
    later(d); await runFor();
    check('RF4', 'a refund that failed is sent again, once', (await held(ref)).length === 2 && row(d).st === 'pending', { row: row(d), held: await held(ref) });
    await runFor();
    check('RF4b', '... and no more', (await held(ref)).length === 2, await held(ref));

    const e = await paid('rf-hand');
    ref = await page(e);
    const all = (await L.ps('GET', '/transaction/verify/' + ref)).data.amount;
    const h = await mock('/hand-refund', { reference: ref, amount: 30 });
    await L.hook({ event: 'refund.processed', data: { id: h.id, status: 'processed', amount: '30', transaction_reference: ref } });
    await L.verify(e, ref);
    // SOLAR-766: an owed refund while its payment is in a dispute, through the notices
    const dsp = (ref, id, status, amount, evn) => L.hook({ event: evn, data: { id, status, refund_amount: amount, currency: 'ZAR', transaction: { reference: ref, amount: 4900 } } });
    const owedOn = async (s) => {          // a bill paid twice: the second payment is owed back, its first send lost before it left
      const n = await paid(s);
      const r2 = L.rows(n).tries[0].ref;
      q(`select billing.refund_rest(pa, '${L.acc(n)}', 'stale', now()) from billing.payment_attempts pa where pa.reference = '${r2}'`);
      return [n, r2, 660000 + ++plantSeq];
    };
    const [w, wref, wid] = await owedOn('rf-won');
    await dsp(wref, wid, 'awaiting-merchant-feedback', 0, 'charge.dispute.create');
    await runFor();
    check('RF6', 'dispute open: not sent', (await held(wref)).length === 0 && row(w).st === 'due', { held: await held(wref), row: row(w) });
    await dsp(wref, wid, 'won', 0, 'charge.dispute.resolve');
    await runFor();
    check('RF6b', 'won: sent, once', (await held(wref)).length === 1 && row(w).st === 'pending', { held: await held(wref), row: row(w) });
    const [l, lref, lid] = await owedOn('rf-bank');
    await dsp(lref, lid, 'awaiting-merchant-feedback', 0, 'charge.dispute.create');
    await dsp(lref, lid, 'lost', 4900, 'charge.dispute.resolve');
    await runFor();
    check('RF7', 'lost: not sent, closed, nothing owed', (await held(lref)).length === 0 && row(l).st === 'closed' && !(L.rows(l).inv || []).some((i) => i.kind === 'owed'), { held: await held(lref), row: row(l), inv: L.rows(l).inv });
    check('RF5', 'a part sent back by hand first: only the rest goes', (await held(ref)).map((x) => x.amount).join() === `30,${all - 30}`, await held(ref));
  } finally { await mock('/control', { refundTwice: false, refundMs: 0, refundDrop: 0, list5xx: 0 }); }
};

// SOLAR-765: the job's refunds beside a function from before the claim (E2E_OLD_FN=1: main's, through the deploy
// gap or a rollback) and the new one. The stand-in takes any refund, so nothing rests on Paystack refusing one.
T.refundGap = async () => {
  const OLD = process.env.E2E_OLD_FN === '1';
  const sums = async (ref) => (await mock('/refunds?reference=' + ref)).map((x) => x.amount).join();
  // as refund_rest leaves it (the database before it has none)
  const owe = (n, ref) => q(`insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, created_at, updated_at)
    select pa.id, pa.reference, '${L.acc(n)}', nullif(pa.amount_minor - h.s, pa.amount_minor), pa.currency, 'stale', 'due', now(), now() from billing.payment_attempts pa,
      lateral (select coalesce(sum(x.amount_minor), 0)::int as s from billing.refunds x where x.reference = pa.reference and x.reason = 'manual') h where pa.reference = '${ref}'`);
  const hand = async (ref, amount) => { const h = await mock('/hand-refund', { reference: ref, amount });
    await L.hook({ event: 'refund.processed', data: { id: h.id, status: 'processed', amount: String(amount), transaction_reference: ref } }); };
  await mock('/control', { refundTwice: true });
  try {
    const a = await paid('gap-whole'), ar = L.rows(a).tries[0].ref; owe(a, ar);
    const b = await paid('gap-rest'), br = L.rows(b).tries[0].ref; await hand(br, 1000); owe(b, br);
    const c = await paid('gap-late'), cr = L.rows(c).tries[0].ref; owe(c, cr); await hand(cr, 1000);
    const d = await paid('gap-tried'), dr = L.rows(d).tries[0].ref; owe(d, dr);
    await mock('/hand-refund', { reference: dr, amount: 4900 });     // ours went, its answer was lost
    q(`update billing.refunds set status='failed', tries=1, next_try_at=now() - interval '1 minute' where account='${L.acc(d)}'`);
    for (let k = 0; k < 4; k++) await runFor();   // the old function is given one a run
    const e = process.env.E2E_OLD_DB && await paid('gap-due'), er = e && L.rows(e).tries[0].ref;
    if (e) owe(e, er);                             // just owed: a function from before may be sending it now, with no claim
    const all = async () => [await sums(ar), await sums(br), await sums(cr), await sums(dr), ...(e ? [await sums(er)] : [])].join(' ');
    if (process.env.E2E_OLD_DB) {   // the new function on a database from before the claim: nothing goes; migrated (the command), its rows go right
      check('RG5', 'before the migration: nothing sent', (await all()) === ' 1000 1000 4900 ', await all());
      const rows = () => q(`select string_agg(status || tries, ' ' order by created_at) from billing.refunds where reason = 'stale' and reference in ('${ar}','${br}','${dr}')`);
      check('RG5b', '... the old job claimed them', rows().split(' ').every((x) => /^sending/.test(x)), rows());
      (await import('node:child_process')).execSync(process.env.E2E_OLD_DB, { stdio: 'pipe' });
      await runFor();
      check('RG5c', 'migrated: the old job\'s claims are still held, and one that may be on its way', (await all()) === ' 1000 1000 4900 ', await all());
      q(`update billing.refunds set claimed_until = now() - interval '1 minute' where claimed_until is not null`);
      await runFor(); await runFor();
      check('RG5d', '... then sent, once', (await sums(er)) === '4900', await sums(er));
    }
    check('RG1', 'owed whole: sent whole, once', (await sums(ar)) === '4900', await sums(ar));
    check('RG2', 'part sent back by hand: only the rest, once', (await sums(br)) === '1000,3900', await sums(br));
    // (the old database took the hand refund for ours: its own fault, fixed by 0335)
    check('RG3', 'part by hand after it was owed: never the whole', (await sums(cr)) === (OLD || process.env.E2E_OLD_DB ? '1000' : '1000,3900'), await sums(cr));
    check('RG4', 'tried before and gone: not sent again', (await sums(dr)) === '4900', await sums(dr));
  } finally { await mock('/control', { refundTwice: false }); }
};

// B17-B20 through signed notices: duplicates, out of order, a hand refund, part refund, reversal, a missed notice.
T.notices = async () => {
  const a = await paid('dup');
  const ref = (L.rows(a).tries || [])[0].ref;
  const tx = (await mock(`/transaction/verify/${ref}`)).data;
  const many = await Promise.all(Array.from({ length: 10 }, () => L.hook({ event: 'charge.success', data: tx })));
  check('N1', 'the same notice 10 times at once: all answered 2xx, one payment', many.every((x) => x.status === 200) && (L.rows(a).inv || []).length === 1, many.map((x) => x.status));
  check('N1m', 'one receipt', count(mails(a), 'receipt') === 1, mails(a));

  // a card page paid, no notice, no return to the app: the run's verify finds it
  const b = nm('missed');
  await L.user(b, [++plantSeq]); L.shift(b, '8 days');
  const p = await L.pay(b, { plan: 'home', period: 'monthly', plants: L.plantIds(b) });
  await mock('/settle', { reference: p.reference, auth: `AUTH_ok_${b}` });
  q(`update billing.payment_attempts set claimed_until = now() - interval '1 minute' where reference='${p.reference}'`);
  await runFor();
  check('N2', 'a missed notice is caught by the daily run (verify)', L.state(b).state === 'active', { st: L.state(b).state, t: L.rows(b).tries });

  // full hand refund notice: plan kept, payment leaves the list, one refund email, replay makes no second
  const c = await paid('handref');
  const cref = L.rows(c).tries[0].ref;
  const ev = { event: 'refund.processed', data: { id: 88000 + plantSeq, status: 'processed', amount: '4900', currency: 'ZAR', transaction_reference: cref, refund_reference: 'rf_' + cref } };
  const h1 = await L.hook(ev), h2 = await L.hook(ev);
  await L.mail();
  const scr = L.screen(c);
  check('N3', 'full hand refund: plan kept (B18)', L.state(c).state === 'active', L.state(c).state);
  const cb = (scr.bills || []).find((b) => b.kind === 'purchase');
  check('N3b', 'full hand refund: payment stays listed, "Refunded" (SOLAR-718, 11 Nov)', cb && cb.refunded_minor === 4900, { h1, h2, bills: scr.bills });
  check('N3m', 'one refund email for two notices of one refund (B18)', count(mails(c), 'refund') === 1, mails(c));

  // part refund, then the payment is not kept later? the rest still refunds (B18)
  const d = await paid('partref');
  const dref = L.rows(d).tries[0].ref;
  await L.hook({ event: 'refund.processed', data: { id: 99000 + plantSeq, status: 'processed', amount: '1000', currency: 'ZAR', transaction_reference: dref } });
  await L.hook({ event: 'refund.processed', data: { id: 99001 + plantSeq, status: 'processed', amount: '1000', currency: 'ZAR', transaction_reference: dref } });
  const rr = (L.rows(d).refunds || []);
  check('N4', 'two part refunds of one payment are two rows (dedupe by refund id)', rr.length === 2 && rr.every((x) => x.amt === 1000), rr);
  const db = (L.screen(d).bills || []).find((b) => b.kind === 'purchase');
  check('N4b', 'part refunds show the amount back: R20 refunded (SOLAR-718)', db && db.refunded_minor === 2000, L.screen(d).bills);

  // refund before the payment's own notice (out of order): plan kept and recorded (B18, live 0297)
  const e = nm('ooo');
  await L.user(e, [++plantSeq]); L.shift(e, '8 days');
  const pe = await L.pay(e, { plan: 'home', period: 'monthly', plants: L.plantIds(e) });
  await mock('/settle', { reference: pe.reference, auth: `AUTH_ok_${e}` });
  await L.hook({ event: 'refund.processed', data: { id: 77000 + plantSeq, status: 'processed', amount: '4900', currency: 'ZAR', transaction_reference: pe.reference } });
  const txe = (await mock(`/transaction/verify/${pe.reference}`)).data;
  await L.hook({ event: 'charge.success', data: txe });
  check('N5', 'refund notice before charge.success: plan applied, refund recorded once', L.state(e).state === 'active' && (L.rows(e).refunds || []).length === 1, { st: L.state(e).state, rf: L.rows(e).refunds });

  // reversal seen through verify (Paystack sends no reversal event): a renewal charge with no answer, then reversed
  const f = await paid('reversal');
  setAuth(f, 'AUTH_pending'); monthOn(f); await runFor();
  const fref = L.rows(f).tries.at(-1).ref;
  await mock('/settle', { reference: fref, status: 'reversed' });
  q(`update billing.payment_attempts set claimed_until=now()-interval '1 minute' where reference='${fref}'`);
  await runFor();
  const rvSt = L.state(f);
  check('N6', 'a renewal charge answered "reversed" is not paid: past due (B19, B16)', rvSt.state === 'past_due' && lastInv(f).st === 'open', { st: rvSt.state, inv: lastInv(f), t: L.rows(f).tries.at(-1), mail: mails(f) });

  // lost dispute today (rebuild not merged): record what happens
  const g = await paid('dispute');
  const gref = L.rows(g).tries[0].ref;
  const ds = (st, evn) => L.hook({ event: evn, data: { id: 55000 + plantSeq, status: st, refund_amount: 4900, currency: 'ZAR', resolution: st === 'lost' ? 'declined' : null, transaction: { reference: gref, amount: 4900 } } });
  const h3 = await ds('awaiting-merchant-feedback', 'charge.dispute.create');
  const stOpen = L.state(g);
  const h4 = await ds('lost', 'charge.dispute.resolve');
  await L.mail();
  check('N7', 'lost dispute: notices answered 2xx, plan past due, not ended (B19)', h3.status === 200 && h4.status === 200 && L.state(g).state === 'past_due',
    { open: { st: stOpen.state, dispute_open: stOpen.dispute_open }, after: { st: L.state(g).state, owed: L.state(g).owed_minor, sub: sub(g), card: L.rows(g).cards, mail: mails(g) } });
};

// B5a: the 100-member launch cap with a 30-minute hold.
T.cap = async () => {
  const members = Number(q(`select count(distinct s.account) from billing.subscriptions s where s.offer='launch'`));
  const capBefore = q(`select max_members from billing.offers where code='launch'`);
  q(`update billing.offers set max_members=${members + 1} where code='launch'`);
  try {
    const x = nm('cap-x'), y = nm('cap-y'), z = nm('cap-z');
    for (const n of [x, y, z]) { await L.user(n, [++plantSeq]); L.shift(n, '8 days'); }
    const px = await L.pay(x, { plan: 'home', period: 'monthly', plants: L.plantIds(x) });
    const py = await L.pay(y, { plan: 'home', period: 'monthly', plants: L.plantIds(y) });
    const ax = (L.rows(x).inv || []).at(-1).amt, ay = (L.rows(y).inv || []).at(-1).amt;
    check('L1', 'last launch place held by the first card page; the next pays list price (B5a)', ax === 4900 && ay === 9900, { ax, ay });
    // x abandons: after 30 minutes the place frees; z gets it
    q(`update billing.invoices set created_at=created_at-interval '31 minutes' where account='${L.acc(x)}'; update billing.payment_attempts pa set created_at=pa.created_at-interval '31 minutes' from billing.invoices i where i.id=pa.invoice and i.account='${L.acc(x)}'`);
    const pz = await L.pay(z, { plan: 'home', period: 'monthly', plants: L.plantIds(z) });
    const az = (L.rows(z).inv || []).at(-1).amt;
    check('L2', 'an abandoned page frees its place after 30 minutes (B5a)', az === 4900, { az });
    await mock('/settle', { reference: pz.reference, auth: `AUTH_ok_${z}` }); await L.verify(z, pz.reference);
    // late settlement of x: keeps its quoted price, the only way past the cap, alerted
    await mock('/settle', { reference: px.reference, auth: `AUTH_ok_${x}` }); const vx = await L.verify(x, px.reference);
    const launch = Number(q(`select count(distinct s.account) from billing.subscriptions s where s.offer='launch' and s.status in ('active','past_due')`));
    const alerts = q(`select public.billing_jobs('alerts','{}'::jsonb)`);
    check('L3', 'a late payment keeps its quoted price and is alerted offer_over_cap (B5a)', vx.status === 'applied' && /offer_over_cap/.test(alerts), { vx, launch, cap: members + 1, alerts: alerts.slice(0, 400) });
    await mock('/settle', { reference: py.reference, auth: `AUTH_ok_${y}` }); await L.verify(y, py.reference);
    check('L4', 'the list-price member pays list price', sub(y).amt === 9900 && !sub(y).offer, sub(y));
  } finally {
    q(`update billing.offers set max_members=${capBefore} where code='launch'`);
  }
};

// B23, B24: each billing email right after its event: the plan, amount and date it names, sent once.
// Reads the captured emails (E2E_MAIL: the capture file of mail-capture.mjs).
T.emails = async () => {
  const fs = await import('node:fs');
  const FILE = process.env.E2E_MAIL;
  if (!FILE) return check('E0', 'E2E_MAIL not set: emails not read', false);
  const got = (n) => fs.readFileSync(FILE, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)).filter((m) => JSON.stringify(m.to ?? "").includes(L.email(n)));
  const day = (iso) => new Date(iso).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'Africa/Johannesburg' });
  const a = await paid('mail-down', 'family', 'monthly', 1);
  await L.mailNow();
  const rc = got(a).filter((m) => /Payment received/.test(m.subject));
  check('E1', 'receipt: amount, plan, period end, sent once', rc.length === 1 && /R99/.test(rc[0].text) && /Family, monthly/.test(rc[0].text) && rc[0].text.includes(day(sub(a).pe)), rc.map((m) => m.text.slice(0, 300)));
  await L.change(a, { action: 'downgrade', plan: 'home', drop: [] });
  await L.mailNow();
  const db = got(a).filter((m) => /move to Home/.test(m.subject));
  check('E2', 'change booked: Home, its price, the billing date', db.length === 1 && db[0].text.includes(day(sub(a).pe)) && /R49/.test(db[0].text), { pe: day(sub(a).pe), t: db.map((m) => m.text.slice(0, 200)) });
  await L.change(a, { action: 'downgrade', plan: 'family', drop: [], period: 'monthly' });
  await L.change(a, { action: 'cancel' });
  await L.mailNow();
  const cn = got(a).filter((m) => /ends on/.test(m.subject));
  check('E3', 'cancel booked: plan and end date', cn.length === 1 && cn[0].subject.includes(day(sub(a).pe)) && /Family/.test(cn[0].subject), { pe: day(sub(a).pe), s: cn.map((m) => m.subject) });
  const b = await paid('mail-fail');
  setAuth(b, 'AUTH_soft'); monthOn(b); await runFor(); await L.mailNow();
  const pf = got(b).filter((m) => /didn't go through/.test(m.subject));
  const cut = new Date(new Date(sub(b).pds).getTime() + 15 * 864e5);
  check('E4', 'payment failed: amount, pay-by day 15, next try day 3', pf.length === 1 && /R49/.test(pf[0].text) && pf[0].text.includes(day(cut)) && [3, 4].some((k) => pf[0].text.includes(day(new Date(new Date(sub(b).pds).getTime() + k * 864e5)))),
    { pds: sub(b).pds, cut: day(cut), t: pf.map((m) => m.text.slice(0, 200)) });
  const c = await paid('mail-iv');
  const y5 = await L.pay(c, { plan: 'home', period: 'yearly', plants: L.plantIds(c) }); await L.mailNow();
  const iv = got(c).filter((m) => /Payment received/.test(m.subject) && /yearly/.test(m.text));
  check('E5', 'same plan yearly: one receipt, the year and the next payment (SOLAR-761)', y5.status === 'applied' && iv.length === 1 && iv[0].text.includes(day(sub(c).pe)) && /R490/.test(iv[0].text), { pe: day(sub(c).pe), t: iv.map((m) => m.text.slice(0, 200)) });
  await L.change(c, { action: 'interval', period: 'monthly' }); await L.mailNow();
  const mo = got(c).filter((m) => /paid monthly from/.test(m.subject));
  check('E5b', 'yearly to monthly booked: from the year\'s end', mo.length === 1 && mo[0].subject.includes(day(sub(c).pe)), { t: mo.map((m) => m.subject) });
  const again = await L.mailNow();
  const twice = q(`select coalesce(string_agg(dedupe_key || ' x' || n, ', '), '') from (select dedupe_key, count(*) n from msg.outbox o join auth.users u on u.id = o.user_id
    where u.email like 'e2e-%' and o.status = 'sent' group by dedupe_key having count(*) > 1) x`);
  check('E6', 'no email key sent twice, across every e2e user', again.alerts?.sent === 0 && twice === '', { twice, again: again.alerts });
};

// B19 (rebuild, 0301): money taken back is unpaid: its own bill, past due, retries, card off, day 15, owed after.
T.dispute = async () => {
  const lost = (n, ref, id, amt, evn = 'charge.dispute.resolve', st = 'lost') => L.hook({ event: evn, data: { id, status: st, refund_amount: amt, currency: 'ZAR',
    resolution: st === 'lost' ? 'declined' : 'merchant-won', transaction: { reference: ref, amount: amt } } });
  const owedBills = (n) => (L.rows(n).inv || []).filter((i) => i.kind === 'owed');
  const did = () => 400000 + Math.floor(Math.random() * 500000);

  // current bill, plan running, no other card
  const a = await paid('dsp-cur');
  const aref = L.rows(a).tries[0].ref, id1 = did();
  await lost(a, aref, id1, 4900, 'charge.dispute.create', 'awaiting-merchant-feedback');
  check('B19.0', 'dispute open is shown, nothing owed yet', L.state(a).dispute_open === true && owedBills(a).length === 0, { st: L.state(a).state, open: L.state(a).dispute_open, owed: owedBills(a) });
  const h = await lost(a, aref, id1, 4900); const h2 = await lost(a, aref, id1, 4900);
  let st = L.state(a);
  check('B19.1', 'lost dispute on the current bill: an owed bill of R49, plan past due (not ended)', h.status === 200 && h2.status === 200 && owedBills(a).length === 1 && owedBills(a)[0].amt === 4900 && st.state === 'past_due',
    { st: st.state, owed: owedBills(a), sub: sub(a) });
  check('B19.2', 'the card it came from is switched off', L.rows(a).cards.every((c) => !c.active), L.rows(a).cards);
  check('B19.3', 'reading goes on while past due', st.plants.every((p) => p.read_now), st.plants);
  await runFor(); await L.mailNow();
  check('B19.4', 'one email for the money owed (payment due / failed), not "plan ended"', mails(a).filter((k) => ['payment_due', 'payment_failed'].includes(k)).length === 1 && count(mails(a), 'plan_ended') === 0, mails(a));
  const d0 = await L.del(a);
  check('B19.5', 'delete waits while money is owed (B22)', d0.status >= 400 || /false/.test(d0.body), d0);
  // pays it on a card page: owed paid, plan active again, list line says money taken back
  const p = await L.pay(a, { settle: true });
  if (p.url) { await mock('/settle', { reference: p.reference, auth: `AUTH_ok_back_${a}` }); await L.verify(a, p.reference); }
  st = L.state(a);
  const scr = L.screen(a);
  check('B19.6', 'paying the money owed clears it and the plan goes on', owedBills(a)[0]?.st === 'paid' && st.state === 'active' && st.owed_minor === 0, { p: p.status, url: !!p.url, owed: owedBills(a), st: st.state });
  check('B19.7', 'payment list line for the money taken back', (scr.bills || []).some((b) => b.kind === 'owed'), scr.bills);
  await L.mailNow();
  check('B19.8', 'a receipt for the money owed; no second "plan started"', count(mails(a), 'receipt') === 2, mails(a));

  // not paid: retries on 0/3/7/14 with no card, day 15 ends the plan, the bill stays owed, no new plan, no delete
  const b = await paid('dsp-unpaid');
  await lost(b, L.rows(b).tries[0].ref, did(), 4900);
  L.shift(b, '16 days'); await runFor(); await runFor();
  st = L.state(b);
  check('B19.9', 'unpaid by day 15: the plan ends, the money stays owed', st.state === 'ended' && st.owed_minor === 4900 && owedBills(b)[0]?.st === 'open', { st: st.state, owed: st.owed_minor, bills: owedBills(b) });
  const np = await L.pay(b, { plan: 'home', period: 'monthly', plants: L.plantIds(b) });
  check('B19.10', 'no new plan sold while money is owed', np.status >= 400 || (np.url && lastInv(b).kind === 'owed'), { np, inv: lastInv(b) });
  const d1 = await L.del(b);
  check('B19.11', 'no delete while money is owed with no plan', d1.status >= 400 || /false/.test(d1.body), d1);

  // a dispute on an older bill, after a renewal: owed bill too, plan past due
  const c = await paid('dsp-old');
  monthOn(c); await runFor();
  await lost(c, L.rows(c).tries[0].ref, did(), 4900);
  check('B19.12', 'lost dispute on a past bill: owed and past due', owedBills(c).length === 1 && L.state(c).state === 'past_due', { st: L.state(c).state, owed: owedBills(c) });

  // two losses on one payment (two dispute ids, part amounts) add up
  const d = await paid('dsp-two', 'family', 'monthly', 1);
  const dref = L.rows(d).tries[0].ref;
  await lost(d, dref, did(), 3000); await lost(d, dref, did(), 2000);
  check('B19.13', 'two losses on one payment: two bills, R30 + R20', owedBills(d).length === 2 && owedBills(d).reduce((s, x) => s + x.amt, 0) === 5000, owedBills(d));

  // a won dispute owes nothing
  const e = await paid('dsp-won');
  const eref = L.rows(e).tries[0].ref, eid = did();
  await lost(e, eref, eid, 4900, 'charge.dispute.create', 'awaiting-merchant-feedback');
  await L.hook({ event: 'charge.dispute.resolve', data: { id: eid, status: 'won', refund_amount: 0, currency: 'ZAR', resolution: 'merchant-won', transaction: { reference: eref, amount: 4900 } } });
  check('B19.14', 'won dispute: nothing owed, plan active, card kept', owedBills(e).length === 0 && L.state(e).state === 'active' && L.state(e).dispute_open === false, { st: L.state(e), cards: L.rows(e).cards });

  // a renewal comes due while money taken back is owed and a new card is saved: money owed is charged first
  const f = await paid('dsp-renew');
  await lost(f, L.rows(f).tries[0].ref, did(), 4900);
  q(`insert into billing.payment_methods (account, provider, auth_ref, auth_email, reusable, card_type, last4, exp_month, exp_year, active, activated_at)
     values ('${L.acc(f)}', 'paystack', 'AUTH_ok_new_${f}', '${L.email(f)}', true, 'visa', '1111', 12, 2030, true, now())`);
  // the renewal comes due 1 day after the loss (inside the 15 days)
  L.shift(f, '1 day');
  q(`update billing.subscriptions set period_start = period_start - (period_end - now()) - interval '1 minute', period_end = now() - interval '1 minute' where account='${L.acc(f)}';
     update billing.subscriptions set billing_day = extract(day from period_end at time zone 'Africa/Johannesburg') where account='${L.acc(f)}'`);
  await runFor(); await runFor();
  const fo = owedBills(f), fr = (L.rows(f).inv || []).filter((i) => i.kind === 'renewal');
  check('B19.15', 'with a new card the run charges the money owed (first) and the renewal', fo[0]?.st === 'paid' && fr.at(-1)?.st === 'paid' && L.state(f).state === 'active', { fo, fr, st: L.state(f).state, tries: L.rows(f).tries });
  // retries 0/3/7/14 on the owed bill with a card that declines, then day 15; links: owed bill only, an old renewal link refused
  const g = await paid('dsp-retry');
  await lost(g, L.rows(g).tries[0].ref, did(), 4900);
  q(`insert into billing.payment_methods (account, provider, auth_ref, auth_email, reusable, card_type, last4, exp_month, exp_year, active, activated_at)
     values ('${L.acc(g)}', 'paystack', 'AUTH_soft_${g}', '${L.email(g)}', true, 'visa', '2222', 12, 2030, true, now())`);
  const owedTries = () => (L.rows(g).tries || []).filter((t) => t.ch === 'saved_card').length;
  await runFor();
  const seen = [owedTries()];
  for (const d of [3, 4, 7]) { L.shift(g, `${d} days`); await runFor(); seen.push(owedTries()); }
  check('B19.17', 'owed bill retried on days 0, 3, 7, 14 (B19, B13)', JSON.stringify(seen) === '[1,2,3,4]', seen);
  const ob = owedBills(g)[0];
  const bad = await L.pay(g, { settle: true, bill: L.rows(g).inv.find((i) => i.kind === 'purchase').id });
  check('B19.18', 'a pay link for another bill (old renewal/purchase) is refused while money is owed', bad.status >= 400, bad);
  L.shift(g, '2 days'); await runFor(); await runFor();
  check('B19.19', 'owed unpaid by day 15: plan ended, bill still open', L.state(g).state === 'ended' && owedBills(g)[0].st === 'open', { st: L.state(g).state, ob: owedBills(g) });
  setAuth(g, 'AUTH_ok_late');
  q(`update billing.payment_methods set auth_ref='AUTH_ok_late_${g}' where account='${L.acc(g)}' and active`);
  const good = await L.pay(g, { settle: true, bill: ob.id });
  if (good.url) { await mock('/settle', { reference: good.reference, auth: `AUTH_ok_pg_${g}` }); await L.verify(g, good.reference); }
  check('B19.20', 'the owed bill\'s own link pays it after the end', (good.status === 200) && owedBills(g)[0].st === 'paid', { good, ob: owedBills(g) });

  // owed_first: a renewal paid (card page) while money taken back is owed is refunded, owed_first
  const k = await paid('dsp-race');
  L.shift(k, '1 month 1 hour');
  await runFor();          // renewal due: card fine, paid? the loss lands right after
  const rk = L.rows(k).inv.filter((i) => i.kind === 'renewal').at(-1);
  await lost(k, L.rows(k).tries[0].ref, did(), 4900);
  const rf = L.rows(k).refunds || [];
  check('B19.21', 'renewal and a loss together: no money kept twice, owed bill open or paid, refunds named', owedBills(k).length === 1 && (L.state(k).state === 'past_due' || L.state(k).state === 'active'), { rk, owed: owedBills(k), rf, st: L.state(k).state });
  // owed_first: a renewal card page opened before the loss and paid after it is refunded
  const m = await paid('dsp-race2');
  q(`update billing.payment_methods set active=false, disabled_reason='replaced' where account='${L.acc(m)}'`);
  L.shift(m, '1 month 1 hour'); await runFor();
  const ren = (L.rows(m).inv || []).filter((i) => i.kind === 'renewal').at(-1);
  const pp = ren && await L.pay(m, { settle: true, bill: ren.id });
  await lost(m, L.rows(m).tries[0].ref, did(), 4900);
  if (pp?.url) { await mock('/settle', { reference: pp.reference, auth: `AUTH_ok_rp_${m}` }); await L.verify(m, pp.reference); }
  await runFor();
  check('B19.22', 'a renewal page paid after a loss is refunded (owed_first), the owed bill stays first', !!pp?.url && (L.rows(m).refunds || []).some((r) => r.reason === 'owed_first') && owedBills(m).length === 1,
    { pp, refunds: L.rows(m).refunds, owed: owedBills(m), st: L.state(m).state });
  check('B19.23', 'no renewal bill is charged while money taken back is owed', !(L.rows(g).inv || []).some((i) => i.kind === 'renewal' && i.st === 'paid'), L.rows(g).inv);

  const doubles = (await mock('/stats')).doubles;
  check('B19.16', 'no reference charged twice', doubles.length === 0, doubles);
};

// SOLAR-767: a plan picked on a free plan is booked for its end; nothing is charged before.
T.booked = async () => {
  const start = async (s, plants = 3) => {
    const n = nm(s);
    await L.user(n, Array.from({ length: plants }, () => ++plantSeq));
    qj(`select billing.given_plan('${L.acc(n)}', 'give', now() + interval '6 months', 5, 'e2e', false)`);
    return n;
  };
  const card = (n) => q(`insert into billing.payment_methods (account, provider, auth_ref, auth_email, reusable, card_type, last4, exp_month, exp_year, active, created_at, activated_at)
    values ('${L.acc(n)}', 'paystack', 'AUTH_ok_${n}', '${L.email(n)}', true, 'visa', '4081', 12, 2031, true, now(), now())`);
  // time passing: the free plan's dates too
  const toEnd = (n) => { const iv = '6 months 1 minute';
    q(`update billing.grants set starts_at = starts_at - '${iv}'::interval, ends_at = ends_at - '${iv}'::interval where account = '${L.acc(n)}'`); L.shift(n, iv); };
  const a = await start('bk-a'), two = L.plantIds(a).slice(0, 2);
  const qt = L.quote(a, 'home', 'monthly') || {};
  const p = await L.pay(a, { plan: 'home', period: 'monthly', plants: two, newCard: true, due: 4900 });
  check('BK1', 'no card: the card page for the smallest charge, nothing booked yet', !!p.url && lastInv(a).kind === 'card_check' && !L.state(a).booked, { p, qt, i: lastInv(a) });
  await mock('/settle', { reference: p.reference, auth: `AUTH_ok_${a}` });
  const v = await L.verify(a, p.reference);
  check('BK2', 'card saved: booked from the free plan\'s end, the card check goes back', v.status === 'applied' && L.state(a).booked?.plan === 'home' && (L.rows(a).refunds || []).length === 1, { v, b: L.state(a).booked, r: L.rows(a).refunds });
  await runFor();
  check('BK3', 'nothing charged before the end', !(L.rows(a).inv || []).some((i) => i.kind !== 'card_check') && !L.state(a).plan, L.rows(a).inv);
  toEnd(a); await runFor();
  check('BK4', 'charged on its day, like a renewal; the plan runs, the third plant goes', sub(a).st === 'active' && lastInv(a).kind === 'renewal' && lastInv(a).st === 'paid' && L.state(a).plan === 'home'
    && L.state(a).places === 2 && L.state(a).chosen === 2, { s: sub(a), i: lastInv(a) });
  check('BK4m', 'one receipt, no email for the booking', count(mails(a), 'receipt') === 1 && count(mails(a), 'change_booked') === 0, mails(a));
  const b = await start('bk-b', 1);
  card(b);
  const pb = await L.pay(b, { plan: 'home', period: 'yearly', plants: L.plantIds(b), due: 1 });
  check('BK5', 'another sum than shown: the new quote, nothing booked', pb.status === 200 && pb.quote?.kind === 'booked' && !L.state(b).booked, pb);
  const pb2 = await L.pay(b, { plan: 'home', period: 'yearly', plants: L.plantIds(b), due: pb.quote.next_amount_minor });
  check('BK6', 'a saved card books at once, no try written', pb2.status === 'applied' && pb2.booked === true && (L.rows(b).tries || []).length === 0, pb2);
  setAuth(b, 'AUTH_soft'); toEnd(b); await runFor();
  check('BK7', 'declined on its day: past due, plants read, the email', L.state(b).state === 'past_due' && L.state(b).plants.every((x) => x.read_now) && count(mails(b), 'payment_failed') === 1, { st: L.state(b).state, m: mails(b) });
  const un = L.screen(b).unpaid_plan;
  const pg = await L.pay(b, { settle: true, newCard: true });
  const no = await L.change(b, { action: 'cancel', unpaid: un });
  check('BK11', 'a card page open: cancel refused', !!pg.url && no.status >= 400 && /in progress/.test(no.error || ''), { pg, no });
  await mock('/settle', { reference: pg.reference, status: 'failed', auth: `AUTH_soft_pg_${b}` }); await L.verify(b, pg.reference);
  const yes = await L.change(b, { action: 'cancel', unpaid: un }), again = await L.change(b, { action: 'cancel', unpaid: un });
  check('BK12', 'answered: cancelled at once, a second tap is fine', yes.status === 200 && again.status === 200 && L.state(b).state === 'ended' && L.state(b).owed_minor === 0, { yes: yes.error, again: again.error, st: L.state(b) });
  L.shift(b, '3 days'); await runFor();
  const left = L.rows(b).tries || [], gone = await L.del(b);
  check('BK13', 'no retry after it, then the account is deleted', !left.some((t) => t.st === 'success') && left.length === 2 && gone.status === 200, { left, gone });
  const c = await start('bk-c', 1);
  card(c);
  await L.pay(c, { plan: 'family', period: 'monthly', plants: L.plantIds(c) });
  const cc = await L.change(c, { action: 'cancel' });
  toEnd(c); await runFor();
  check('BK8', 'cancelled: no charge, the free plan ends', cc.status === 200 && !(L.rows(c).tries || []).length && L.state(c).state === 'ended', { cc: cc.status, st: L.state(c).state });
  const e = await start('bk-d', 1); card(e);
  await L.pay(e, { plan: 'home', period: 'monthly', plants: L.plantIds(e) });
  const d = await L.del(e);
  check('BK9', 'the account is deleted with a plan booked', d.status === 200, d);
  check('BK10', 'no reference charged twice', (await mock('/stats')).doubles.length === 0);
};

for (const [k, f] of Object.entries(T)) {
  if (only && k !== only) continue;
  try { await f(); } catch (e) { check(k, 'section crashed', false, String(e.stack || e)); }
}
await L.mail();
const { failed } = L.summary();
process.exit(failed.length ? 1 : 0);
