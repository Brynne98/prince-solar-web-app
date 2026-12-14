// ============================================================================
// link.jsx — "Connect your SunSynk account".
//
// A signed-in user with no linked plants sees this instead of the dashboard. They
// enter their SunSynk Connect login once; the link Edge Function exchanges
// it for a token and the password never lands anywhere. When the token later dies
// (password changed, SunSynk migration) the account flips to needs_relink and the
// dashboard shows a banner pointing back here.
//
// Two backends, deliberately: api_link_status / api_link_remove are RPCs (plain
// database calls, self-scoped by auth.uid()); the credential exchange is an Edge
// Function because it has to sign requests with the app secret, which can't live
// in a browser bundle.
// ============================================================================

// A database call that takes longer than ms ends as a 'timed out' error, so nothing waits forever.
import React from 'react';
import { createRoot } from 'react-dom/client';
import { AccountText } from '../supabase/functions/_shared/text.ts';
import { Icon, motionMs, toast } from './app.jsx';
import { AuthCard, FieldLabel, PasswordInput, SignOutButton, checkSession, dropFromAddress, invalidProps, useFieldErrors } from './auth.jsx';
import { BusyButton, Segmented, plantLabel } from './components.jsx';
import { fetchAccountState, fetchPlanQuote, saveChosenPlants } from './data.jsx';
import { sb } from './sb.js';
import { WAKE_FRESH_MS, pageClock } from './plant-store.mjs';
export const withTimeout = (call, ms) => Promise.race([call,
  new Promise(r => setTimeout(() => r({ data: null, error: { message: 'timed out' } }), ms))]);
// A POST to one of our Edge Functions as the signed-in user: [response, its JSON or {}]. x-app-version:
// a crash a cached old copy of the app causes is not mailed (errors.ts, SOLAR-711).
const edgePost = async (path, body, signal) => {
  const { data: { session } } = await sb.auth.getSession();
  if (!session) throw new Error('Your session ended. Sign in again.');
  const res = await fetch(`${window.SUNSYNK_CONFIG.url}/functions/v1/${path}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${session.access_token}`, apikey: window.SUNSYNK_CONFIG.key,
               'x-app-version': window.APP_VERSION },
    body: JSON.stringify(body),
    signal,
  });
  return [res, await res.json().catch(() => ({}))];
};
// Draws node in a root of its own on the body, outside the app; returns the function that removes it.
export const mountNode = (node) => {
  const el = document.body.appendChild(document.createElement('div'));
  const root = createRoot(el);
  root.render(node);
  return () => { root.unmount(); el.remove(); };
};

/**
 * Status of the signed-in user's SunSynk link(s). `refresh()` reads it again and resolves
 * once the newest read has landed, with that read's error or null, so a button can stay
 * busy until the list it changed is back on screen. `loading` is only the first read: a
 * re-read never blanks the list.
 */
export function useLinkStatus() {
  const { useState, useEffect, useRef, useCallback } = React;
  const [state, setState] = useState({ loading: true, accounts: [], error: null });
  const latest = useRef(null);
  const hadLogins = useRef(false);
  const heard = useRef(-Infinity);
  const refresh = useCallback(() => {
    // Ten seconds, then it counts as a failed read. Raced here rather than with an abort
    // signal: supabase-js waits on the stored session before the request even starts, and
    // a stall there never reaches the signal.
    const attempt = () => withTimeout(sb.rpc('api_logins'), 10000).catch(e => ({ data: null, error: e }));
    // One quiet second try: a phone opening the app can stall or fail the first read
    // while its network and stored session wake up, and a retry then loads (SOLAR-21).
    const read = attempt().then(r => (r.error ? attempt() : r)).then(({ data, error }) => {
      // A failed re-read keeps the logins already shown; an empty list would send a
      // signed-in household from the dashboard back to the Connect screen.
      // `|| 'failed'`: a failure with no message must still read as one, not as "no logins".
      // Every login gone at once may be the account deleted on another device: its answers
      // come back empty, not refused, so a tab left on screen would never look (SOLAR-526).
      if (!error && read === latest.current) {
        const some = (data || []).length > 0;
        if (hadLogins.current && !some) checkSession();
        hadLogins.current = some;
      }
      if (read === latest.current) {
        if (!error) heard.current = Date.now();
        setState(s => ({ loading: false, accounts: error ? s.accounts : (data || []), error: error ? (error.message || 'failed') : null }));
      }
      return error || null;
    });
    latest.current = read;
    // An older caller waits for whichever read is newest, so it never settles on a list
    // that is about to be replaced, and never hangs because its own read was dropped.
    const settle = (p) => p.then(e => (p === latest.current ? e : settle(latest.current)));
    return settle(read);
  }, []);
  useEffect(() => { refresh(); }, [refresh]);
  // Read again on the page's clock (every 5th minute while on screen, and on coming back), so the
  // Logins row, the red dot and the cut-off banner follow a login that dies, recovers or is
  // reconnected elsewhere without a reload (SOLAR-153). A hidden page asks nothing (SOLAR-140).
  // Not each minute: each read moves last_ok_at, so the page drew twice a minute; the header's
  // status is the plant's own answer, each minute. Coming back soon after the last read asks
  // nothing, as the store (SOLAR-885).
  useEffect(() => pageClock.on((b) => {
    const age = Date.now() - heard.current; // (below 0: the clock moved back, so ask)
    if (b.kind === 'wake' ? !b.tick && age >= 0 && age < WAKE_FRESH_MS : !b.fifth) return;
    refresh();
  }), [refresh]);
  return { ...state, refresh };
};

export async function linkSunsynk(username, password) {
  const [res, body] = await edgePost('link', { username, password });
  if (res.status === 409 && accountNow()?.plan_link) throw new Error(AccountText.logins.oneLoginLink);
  if (!res.ok) throw new Error(LINK_ERRORS[body.error] || 'Couldn’t connect to SunSynk. Check the login and try again.');
  window.track('plant_linked');
  return body;
};

// The SunSynk login owners share their plant to, as Visitor (SOLAR-310).
const SHARE_TO = 'admin@princesolarhub.co.za';
// A plant shared to us: plantId or an inverter serial. Resolves like linkSunsynk, so the
// screens that take a login take this too; a claimed plant throws with .taken = what was typed.
export async function claimShare(ref) {
  const [res, body] = await edgePost('claim-share', { ref });
  window.track('share_check_done', { result: body.result || body.error || String(res.status) });
  if (body.error === 'taken') throw Object.assign(new Error('taken'), { taken: ref });
  if (body.error === 'not_shared') throw Object.assign(new Error('Not shared with us yet'), { field: true });
  if (!res.ok) throw new Error(LINK_ERRORS[body.error] || 'Couldn’t check SunSynk. Try again.');
  window.track('plant_linked', { via: 'share' });
  return { plants: [{ id: body.plantId, name: body.plantName }], paused: body.result === 'claimed_paused' ? [body.plantId] : [] };
};

// The link function answers in developer shorthand; these are the household's words for it.
const LINK_ERRORS = {
  'SunSynk rejected those credentials': 'SunSynk didn’t accept that email and password.',
  'could not reach SunSynk': 'Can’t reach SunSynk right now. Try again in a minute.',
  'sign in first': 'Your session ended. Sign in again.',
  'session invalid': 'Your session ended. Sign in again.',
  'too many attempts': 'Too many tries. Try again in an hour.',
  // one SunSynk login with no plan (0203)
  'one login': AccountText.logins.oneLogin,
  'no plan': AccountText.logins.noLoginEnded,
};


// ---- Account and billing (SOLAR-641) -------------------------------------------
// Every line about plans, chosen plants, prices, billing, the free week and history comes
// from the text catalog (AccountText, supabase/functions/_shared/text.ts),
// filled from the account's state (api_account_state, 0247). Nothing here works out a count,
// a price, a plan name or a date. AT is shared with the later files (one global scope).
export const AT = AccountText;

// The account's state, read once and shared by every screen. reloadAccount() reads it again
// and tells them (ps-account). useAccount(): null until the first read lands.
let acctNow = null, acctLoad = null;
export const reloadAccount = () => acctLoad || (acctLoad = fetchAccountState()
  // _got: when it landed, so a timer set from the server's clock (a.at) can allow for the trip
  .then(a => { if (a) a._got = Date.now(); acctNow = a; window.dispatchEvent(new Event('ps-account')); return a; })
  .finally(() => { acctLoad = null; }));
export const accountNow = () => acctNow;
// the read on its way, if any (it may have started before a change the caller knows about)
export const accountLoading = () => acctLoad;
export function useAccount() {
  const [a, setA] = React.useState(acctNow);
  React.useEffect(() => {
    const on = () => setA(acctNow);
    window.addEventListener('ps-account', on);
    if (acctNow) setA(acctNow); else reloadAccount().catch(() => {});
    return () => window.removeEventListener('ps-account', on);
  }, []);
  return a;
};
sb.auth.onAuthStateChange((event) => { if (event === 'SIGNED_OUT') acctNow = null; });
// A read started now, not one already on its way (it may have started before a change).
const freshAccount = async () => { await acctLoad?.catch(() => {}); return reloadAccount(); };

// An unpaid renewal (SOLAR-644): the account is read again, signed in on any page, while its
// screens can change without the owner doing anything. A hidden tab asks nothing and reads
// again on coming back; a failed read is tried again on the next tick.
//   - a renewal payment may still land (renewal_in_flight, or Billing's checking note): every 15 s;
//   - after the cutoff, a card page Paystack hasn't answered (held_reference; the plan runs on
//     for up to a day meanwhile): asked once a minute, and the account read at once when it settles;
//   - past due: when the plan's end passes (from the server's clock), then every 60 s until a
//     read says it ended, so no page keeps a pay button after readings stop.
const inFlight = (a) => !!a && (a.renewal_in_flight || (a.state === 'past_due' && a.past_due_reason === 'checking'));
// Billing shows a "still checking" note instead of a pay button: the bank is answering a
// saved-card try, or a payment made before the cutoff is still being checked past it. (Before
// the cutoff a card page still being answered changes no screen: Pay reopens it.)
const heldNote = (a) => !!a && a.state === 'past_due' && a.past_due_reason === 'checking';
const readNow = () => { if (!document.hidden) freshAccount().catch(() => {}); };
export function useAccountWatch(acct) {
  const fast = inFlight(acct), held = acct?.held_reference || null;
  const pastDue = acct?.state === 'past_due' && !!acct.plan_ends_at;
  // a plant's old history being deleted: read again each minute until it's gone (SOLAR-659)
  const deleting = !!acct?.plants?.some(p => p.deleting);
  React.useEffect(() => {
    if (!fast && !held && !pastDue) return;
    document.addEventListener('visibilitychange', readNow); // reuse-check: allow (billing's own watch, SOLAR-644)
    const t = fast && setInterval(readNow, 15000);
    return () => { document.removeEventListener('visibilitychange', readNow); clearInterval(t); };
  }, [fast, !!held, pastDue]);
  // its own timer: the 15 s reads must not keep restarting it
  React.useEffect(() => {
    if (!held) return;
    const h = setInterval(() => {
      if (document.hidden) return;
      billingCall('verify', { reference: held }).then(v => {
        if (!SETTLED.includes(v.status)) return;
        if (v.status === 'applied') renewalPaid(held, v);
        freshAccount().catch(() => {});
      }).catch(() => {});
    }, 60000);
    return () => clearInterval(h);
  }, [held]);
  React.useEffect(() => {
    if (!deleting) return;
    const d = setInterval(readNow, 60000);
    return () => clearInterval(d);
  }, [deleting]);
  // set again from each read: the time left comes from the server's clock, so a new read only corrects it
  React.useEffect(() => {
    if (!pastDue) return;
    const left = Date.parse(acct.plan_ends_at) - Date.parse(acct.at || new Date().toISOString()) - (Date.now() - (acct._got || Date.now()));
    // then every minute, so a failed read (acct unchanged, no new effect) is tried again
    let i = null;
    const c = setTimeout(() => { readNow(); i = setInterval(readNow, 60000); }, left > 0 ? left + 1000 : 60000);
    return () => { clearTimeout(c); clearInterval(i); };
  }, [pastDue, acct]);
};

// Paystack (the billing function). A saved card is charged at once; otherwise, or after the
// saved card is declined, Paystack's card page opens and comes back with ?reference=, which
// billingReturn checks.
const billingCall = async (route, body, ms = 30000) => {
  // a payment that hasn't started in 30 s says so (SOLAR-294)
  const [res, out] = await edgePost('billing/' + route, body, AbortSignal.timeout(ms))
    .catch(e => { throw new Error(/abort|timeout/i.test(e.name) ? 'timed out' : e.message); });
  if (!res.ok) throw new Error(out.error || 'payment failed');
  return out;
};
export { billingCall };
// Billing's Plan section, on the plant the user was looking at.
const planUrl = (extra = '') => {
  const plant = new URLSearchParams(location.search).get('plant');
  return `${location.pathname}?tab=billing&section=plan${plant ? `&plant=${encodeURIComponent(plant)}` : ''}${extra}`;
};
const billingPaid = () => location.assign(planUrl('&billing=paid'));
// The toast for a payment or a change that failed, in the catalog's words.
const payFailed = (e, fallback = AT.pay.startFailed) => {
  const t = AT.refused(e?.message || '');
  toast(t === AT.refused('') ? fallback : t, /open soon/.test(e?.message || '') ? { info: true } : { error: true });
};
export { payFailed };
// A saved card's charge: the billing function gives Paystack 30 s to charge and 30 s more to
// check, so the page waits past both (SOLAR-363).
const PAY_WAIT = 70000;
// Still no answer: the charge may land later, so read the account every 5 s for a minute. A
// plan that moved since the Pay tap is paid; otherwise it's still being checked.
const acctSig = (a) => (a ? [a.state, a.plan, a.interval, a.places, a.next_plan, a.next_interval, a.booked?.plan, a.booked?.interval].join('|') : null);
const payLanded = async (beforeP) => {
  const was = acctSig(await beforeP);
  for (let i = 0; was && i < 12; i++) {
    await new Promise(res => setTimeout(res, 5000));
    const a = await fetchAccountState().catch(() => null);
    if (a && acctSig(a) !== was) return { status: 'applied' };
  }
  return { status: 'pending' };
};
// While a payment step runs, a small pop-up says so, so a slow one never looks frozen (SOLAR-294).
// It has no close: every step ends, the slowest after about 2 minutes. Returns the function that closes it.
const working = (text) => mountNode(<Dialog busy label={text}><div className="pop-wait" role="status"><span className="spin" aria-hidden="true" />{text}</div></Dialog>);
// One payment at a time: a second click while one is open does nothing.
let paying = false;
// paidEvent: { name, props } sent once the money is taken, here or back from the card page (SOLAR-268).
const PAID_EVENT = 'ps.paidEvent';
// The card-page payment last opened. Paystack sends the user back with ?reference= only
// once paid; after a decline they close the page and come back without it, so
// billingReturn checks this one instead (SOLAR-338).
const OPEN_REF = 'ps.cardPage';
const openCardPage = (r) => { try { sessionStorage.setItem(OPEN_REF, r.reference); } catch (e) {} location.assign(r.url); };
// Back with the browser's back button the page is restored as it was, so nothing checks
// the payment: load it again.
window.addEventListener('pageshow', (e) => { try { if (e.persisted && sessionStorage.getItem(OPEN_REF)) location.reload(); } catch (x) {} });

// A question over the page (SOLAR-286): the browser's own modal dialog dims the page, keeps
// focus inside and closes on Escape. A click on the dimmed page outside it closes it too,
// unless keep (a form: a stray tap must not throw away what was typed). Closing hands focus
// back to what had it, e.g. the plant's switch. size: 'mid' for the plans pop-up and
// the lock's plans. busy: a change is on its way, so nothing closes it until it lands.
// With onClose it has an X top right (SOLAR-516). A plain centred box on every screen (SOLAR-882).
function Dialog({ label, onClose, keep = false, busy = false, size = null, children }) {
  const ref = React.useRef(null);
  // What had focus, read at first render before a child takes it, and whether it showed a ring
  // (a keyboard user): only then does it get one back on close.
  const [back] = React.useState(() => ({ el: document.activeElement, ring: !!document.activeElement?.matches?.(':focus-visible') }));
  React.useEffect(() => {
    const d = ref.current;
    d.showModal();
    // Opened by mouse or touch: Chrome still rings the button showModal or the content focuses
    // (ConfirmCard focuses Cancel), so the pop-up holds focus itself; Tab goes to that button
    // next. Keyboard users keep the ring. After the content's own effects (SOLAR-368).
    const t = setTimeout(() => {
      const a = document.activeElement;
      if (!back.ring && d.open && d.contains(a) && a !== d && a.matches(':focus-visible') && !a.matches('input, textarea, select')) d.focus({ preventScroll: true });
    });
    return () => { clearTimeout(t); if (d.open) d.close(); if (back.el && back.el.isConnected) back.el.focus({ preventScroll: true, focusVisible: back.ring }); };
  }, []);
  // Closing (SOLAR-351): the dialog goes with whatever held it, so its content moves to a
  // copy that fades out on top for --dur-fast. Runs before React removes the dialog.
  React.useLayoutEffect(() => () => {
    const d = ref.current, ms = motionMs('--dur-fast');
    if (!ms || !d?.open || !d.showPopover) return;
    const g = document.createElement('div');
    g.className = d.className + ' leaving';
    g.popover = 'manual'; g.inert = true;
    g.append(...d.childNodes);
    document.body.append(g);
    g.showPopover();
    // moved nodes start their CSS animations again: end them at once, or the content slides in while it fades out
    g.getAnimations({ subtree: true }).forEach(a => { const e = /** @type {KeyframeEffect} */ (a.effect); if (e?.target !== g && e?.getTiming().iterations !== Infinity) a.finish(); });
    setTimeout(() => g.remove(), ms);
  }, []);
  return (
    <dialog ref={ref} tabIndex={-1} className={'pop-dlg' + (size ? ' pop-' + size : '')} aria-label={label}
            onCancel={(e) => { e.preventDefault(); if (!busy && e.target === ref.current) onClose(); }}   // only its own Escape, not one from a pop-up opened over it
            onClick={(e) => { if (!keep && !busy && e.target === ref.current) onClose(); }}>
      <div className="pop-body">{children}</div>
      {/* Only a pop-up that can close has the X (SOLAR-516). After the body, so first focus
          stays where each pop-up puts it; CSS draws it on top. */}
      {onClose && <button type="button" className="pop-x" aria-label="Close" disabled={busy} onClick={onClose}><Icon id="close" /></button>}
    </dialog>
  );
}
export { Dialog };

// The amount, the next bill and the card, shown before any payment: the saved card is charged
// without the card page (SOLAR-276); a new card goes on to it (SOLAR-955). r: AccountText.quoteReview's
// lines; card: the saved card, or "On the next page".
function PayReview({ r, card, onDone }) {
  return (
    <Dialog label={r.title} onClose={() => onDone(false)}>
      <h2 id="pay-review-t" className="pay-review-t">{r.title}</h2>
      {r.due != null && <div className="pay-review-due"><span>{AT.pay.dueToday}</span><b>{r.due}</b></div>}
      <div className="pay-review-box">
        {r.lines.map(l => <div key={l} className="pay-review-ln"><span>{l}</span></div>)}
        {card && <div className="pay-review-ln"><span>{AT.pay.card}</span><b className="pay-review-card">{card}</b></div>}
      </div>
      <div className="pay-review-acts">
        <button type="button" className="ghost-btn" onClick={() => onDone(false)}>{AT.pay.cancel}</button>
        <button type="button" className="save-btn" onClick={() => onDone(true)}>{r.button}</button>
      </div>
    </Dialog>
  );
}
export { PayReview };
// Shown over the page; true: go on.
const askReview = (r, card) => new Promise(resolve => {
  let close;
  const done = (yes) => { close(); resolve(yes); };
  close = mountNode(<PayReview r={r} card={card} onDone={done} />);
});

// A first plan, a restart, an upgrade or the same plan yearly. plants: the final choice (the checkout asked for it
// first). The price comes from the server's quote; with a saved card it is shown before the
// charge. paidEvent: sent once paid.
export async function startPlan(acct, plan, interval, plants, { newCard = false, paidEvent = null } = {}) {
  if (paying) return;
  paying = true;
  try {
    const stop0 = working(AT.pay.checking);
    let q, r;
    try { q = await fetchPlanQuote(plan, interval); } finally { stop0(); }
    const saved = !!acct.card && !newCard;
    for (;;) {
      // the plan changed in another tab, so this isn't a payment any more: show how things stand
      if (q.kind !== 'purchase' && q.kind !== 'upgrade' && q.kind !== 'booked') { reloadAccount().catch(() => {}); return toast(AT.refused(''), { error: true }); }
      const booked = q.kind === 'booked';      // charged on the free plan's last day
      // every payment shows what is due first; a new card is typed on the card page after it (SOLAR-955)
      const review = AT.quoteReview(acct, q);
      // a booking with a new card: the card page takes the card check now (book_plan), refunded
      if (booked && !saved) review.lines = [...review.lines, AT.cardCheck(acct).text];
      // nothing due on an upgrade: waived, no card page, so no card line
      const ok = await askReview(review, saved ? AT.cardLine(acct) : booked || q.due_minor ? AT.pay.newCard : null);
      window.track('pay_review_done', { plan, choice: ok ? 'pay' : 'cancel' });
      if (!ok) return;
      const stop = working(saved && booked ? AT.pay.checking : saved ? AT.pay.taking : AT.pay.opening);
      const before = fetchAccountState().catch(() => null);
      r = null;
      try {
        // the sum shown goes along: another one now is not charged, its quote comes back (SOLAR-763)
        r = await billingCall('pay', { plan, period: interval, plants, newCard: !saved, ...(booked ? { due: q.next_amount_minor, book: true } : { due: q.due_minor }) }, PAY_WAIT)
          .catch(e => (e.message === 'timed out' ? payLanded(before) : Promise.reject(e)));
        if (r.status === 'failed') {
          toast(AT.pay.declined, { error: true });
          // the sum shown goes along here too: another one comes back as a quote, reviewed again
          r = await billingCall('pay', { plan, period: interval, plants, newCard: true, due: q.due_minor });
        }
      } finally { if (!r?.url && r?.status !== 'applied') stop(); }   // a new page is on its way: keep it up
      if (r.url && booked) paidEvent = { name: 'plan_booked_done', props: { plan, period: interval } };
      if (!r.quote) break;
      q = r.quote;
    }
    if (r.url) {
      window.track('checkout_opened', { plan, period: interval });
      try { paidEvent ? sessionStorage.setItem(PAID_EVENT, JSON.stringify(paidEvent)) : sessionStorage.removeItem(PAID_EVENT); } catch (e) {}
      openCardPage(r);
    } else if (r.status === 'applied' && r.renewal) {
      // a renewal paid before the plan ended landed: the plan is back, nothing new started
      const a = await freshAccount().catch(() => null);
      renewalPaid(r.reference, { plan: a?.plan, period: a?.interval });
      billingPaid();
    } else if (r.status === 'applied' && r.booked) {
      window.track('plan_booked_done', { plan, period: interval });
      location.assign(planUrl('&billing=booked'));
    } else if (r.status === 'applied') {
      if (q.kind === 'upgrade') window.track('upgrade_done', { plan, period: interval });
      else { window.track('plan_start_done', { plan, period: interval, ...window.signupSource() }); window.dropSignupSource(); }
      if (paidEvent) window.track(paidEvent.name, paidEvent.props);
      billingPaid();
    } else if (r.status === 'refund') toast(AT.pay.refund, { error: true });
    else toast(AT.pay.pending, { info: true });
  } catch (e) {
    if (!(await inProgress(e))) payFailed(e);
  } finally {
    paying = false;
  }
};

// Billing's Plan section, from any page: the address, so the page that opens it reads it.
// text: a toast to show there; a page load would drop it, so it is kept for that load.
const CARRY_TOAST = 'ps.carryToast';
const toBilling = (text) => {
  if (new URLSearchParams(location.search).get('tab') === 'billing') { if (text) toast(text, { error: true }); return; }
  try { if (text) sessionStorage.setItem(CARRY_TOAST, text); } catch (e) {}
  location.assign(planUrl());
};
// The server's "a payment is already in progress" (409): a renewal the bank is still answering
// shows its note in Billing; anything else says so here. True when it was that refusal.
const inProgress = async (e) => {
  if (!/already in progress/i.test(e?.message || '')) return false;
  const a = await freshAccount().catch(() => null);
  if (heldNote(a)) toBilling(); else toast(AT.pay.inProgress, { error: true });
  return true;
};
// Pay an unpaid renewal with another card. bill: the bill an email names, else the one due now.
export async function settlePayment(bill) {
  if (paying) return;
  paying = true;
  const stop = working(AT.pay.opening);
  try {
    // another card: the saved one is not charged again (it just failed)
    const r = await billingCall('pay', { settle: true, newCard: true, ...(bill ? { bill } : {}) });
    if (r.url) openCardPage(r); else { stop(); if (r.status === 'applied') billingPaid(); else toast(AT.pay.pending, { info: true }); }
  } catch (e) {
    stop();
    if (await inProgress(e)) return;
    // paid already or no longer due: Billing shows how things stand, with the reason
    if (/already been made|no longer due/i.test(e?.message || '')) { freshAccount().catch(() => {}); return toBilling(AT.refused(e.message)); }
    payFailed(e, AT.pay.cardFailed);
  } finally {
    paying = false;
  }
};

// Change the saved card (SOLAR-238): the market's smallest charge on Paystack's card page,
// refunded once the card is saved. Comes back through billingReturn like any card-page payment.
export async function changeCard() {
  const stop = working(AT.pay.opening);
  try {
    const r = await billingCall('pay', { card: true });
    openCardPage(r);
  } catch (e) {
    stop();
    payFailed(e, AT.pay.cardFailed);
  }
};

// A change booked for the billing date (downgrade, interval, cancel) or its undo, through the
// billing function. Answers the new state, or null after a toast.
export async function bookChange(body, event) {
  try {
    await billingCall('change', body);
    if (event) window.track(event.name, event.props);
    return await reloadAccount();
  } catch (e) {
    payFailed(e, AT.refused(''));
    reloadAccount().catch(() => {});
    return null;
  }
};

// The card-page payment to check on this page load: back from Paystack (?reference=), or a
// card page closed without paying (OPEN_REF). SignedIn waits for it before reading the
// plan, the plants and the pay screen, so a paid one shows on this load, not after a
// second (SOLAR-579). Once per page; null when there is none.
let returnCheck = null;
// A payment's end: kept until then, so a reload checks it again.
const SETTLED = ['applied', 'failed', 'void', 'refund'];
const checkRef = async (ref) => {
  // not this user's (another account signed in on this tab): forgotten, nothing said
  const v = await billingCall('verify', { reference: ref }).catch(e => ({ status: /unknown reference/.test(e.message) ? 'unknown' : 'error' }));
  try {
    // only this reference's own slot: a newer card page opened meanwhile keeps its own
    const kept = sessionStorage.getItem(OPEN_REF);
    if (SETTLED.includes(v.status) || v.status === 'unknown') { if (kept === ref) sessionStorage.removeItem(OPEN_REF); }
    else if (!kept) sessionStorage.setItem(OPEN_REF, ref);
  } catch (e) {}
  return { ...v, reference: ref };
};
export const checkReturn = () => returnCheck || (returnCheck = (async () => {
  const q = new URLSearchParams(location.search);
  let open = null;
  try { open = sessionStorage.getItem(OPEN_REF); } catch (e) {}
  const ref = q.get('reference') || (!q.get('billing') && !q.get('pay') ? open : null);
  return ref ? checkRef(ref) : null;
})());
// renewal_paid_done (SOLAR-644): once per payment, whichever check saw it applied first.
const PAID_REFS = 'ps.renewalPaid';
const renewalPaid = (ref, v) => {
  let seen = [];
  try { seen = JSON.parse(localStorage.getItem(PAID_REFS)) || []; } catch (e) {}
  if (!ref || seen.includes(ref)) return;
  try { localStorage.setItem(PAID_REFS, JSON.stringify([...seen, ref].slice(-200))); } catch (e) {}
  window.track('renewal_paid_done', { plan: v?.plan ?? null, period: v?.period ?? null });
};
// set by a payment, read once by PickAfterPay
let pickAsked = false;
const paidNow = (text = AT.pay.received) => {
  toast(text);
  // a bigger plan may have places open for locked plants: PickAfterPay asks which are read
  pickAsked = true; window.dispatchEvent(new Event('ps-pick'));
};

// Once, when Settings opens: back from Paystack's card page (?reference=), after a
// payment (?billing=paid), or from the "Pay with another card" email (?pay=1). Also once
// on any other page, for a card page closed without paying (OPEN_REF).
export async function billingReturn(acct) {
  const q = new URLSearchParams(location.search);
  const done = q.get('billing'), pay = q.get('pay');
  try { const t = sessionStorage.getItem(CARRY_TOAST); sessionStorage.removeItem(CARRY_TOAST); if (t) toast(t, { error: true }); } catch (e) {}
  const check = await checkReturn();
  returnCheck = Promise.resolve(null);
  if (!check && !done && !pay) return;
  if (q.get('reference') || done || pay) history.replaceState(null, '', planUrl());
  if (pay) {
    // an email's bill (?pay=<bill id>); an older email's ?pay=1 just opens Billing. A renewal the
    // bank is still answering shows its note here instead.
    const bill = /^[0-9a-f-]{36}$/i.test(pay) ? pay : null;
    // the server says if it is paid or no longer due
    if (bill && !heldNote(acct)) await settlePayment(bill);
    return;
  }
  if (done === 'paid') return paidNow();
  if (done === 'booked') return toast(AT.pay.booked);
  // The event a card-page payment was opened with: sent only if it was paid.
  let paidEvent = null;
  // kept while the result is unknown, so a reload during the check still sends it
  try { paidEvent = JSON.parse(sessionStorage.getItem(PAID_EVENT)); if (SETTLED.includes(check.status)) sessionStorage.removeItem(PAID_EVENT); } catch (e) {}
  return payResult(check, paidEvent);
};
// What a checked card-page payment says. Still being checked: asked again every 5 s for a
// minute, then a Check again button; no answer from Paystack: Check again too.
async function payResult(v, paidEvent = null, polled = false) {
  const { status, kind } = v;
  if (SETTLED.includes(status)) try { sessionStorage.removeItem(PAID_EVENT); } catch (e) {}
  const again = () => { toast(AT.pay.pending, { info: true, sticky: true }); checkRef(v.reference).then(r => payResult(r, paidEvent, true)); };
  // A card change changes no plan: the caller re-reads the card ('card').
  if (status === 'unknown') return;
  if (status === 'applied' && kind === 'card_check' && paidEvent?.name === 'plan_booked_done') {
    // the card for a plan booked for the free plan's end: booked, or its price went meanwhile
    const a = await freshAccount().catch(() => null), done = a?.booked?.plan === paidEvent.props.plan;
    if (done) window.track(paidEvent.name, paidEvent.props);
    toast(done ? AT.pay.booked : AT.refused('price has ended'), done ? undefined : { error: true });
    return 'card';
  }
  if (status === 'applied' && kind === 'card_check') {
    window.track('card_change_done');
    toast(AT.pay.cardChanged);
    if (polled) freshAccount().catch(() => {});   // the first check's caller reads the card itself
    return 'card';
  }
  if (status === 'applied') {
    if (paidEvent) window.track(paidEvent.name, paidEvent.props);
    if (kind === 'renewal') renewalPaid(v.reference, v);
    else if (kind === 'owed') window.track('owed_paid_done', {});   // money taken back, paid (SOLAR-683)
    else if (kind === 'upgrade') window.track('upgrade_done', {});
    else { window.track('plan_start_done', window.signupSource()); window.dropSignupSource(); }
    freshAccount().catch(() => {});   // Billing's red note goes
    return paidNow(AT.paidText(v));
  }
  if (status === 'refund') return toast(kind === 'card_check' ? (v.card_not_saved ? AT.pay.cardNotSaved : AT.pay.cardRefund) : AT.pay.refund, { error: true });
  if (status === 'failed') return toast(AT.pay.failed, { error: true });
  if (status === 'void') return toast(AT.pay.void, { info: true });
  if (status === 'error') return toast(AT.pay.checkFailed, { error: true, action: { label: AT.pay.checkAgain, onClick: again } });
  if (polled) return toast(AT.pay.pending, { info: true, action: { label: AT.pay.checkAgain, onClick: again } });
  toast(AT.pay.pending, { info: true, sticky: true });
  // one loop per payment, a minute long; a hidden tab waits
  if (polling.has(v.reference)) return;
  polling.add(v.reference);
  try {
    const end = Date.now() + 60000;
    while (Date.now() < end) {
      await new Promise(res => setTimeout(res, 5000));
      if (document.hidden) continue;
      const r = await checkRef(v.reference);
      if (r.status !== 'pending') return payResult(r, paidEvent, true);
    }
    return payResult({ ...v, status: 'pending' }, paidEvent, true);
  } finally { polling.delete(v.reference); }
}
const polling = new Set();

// From the website's pricing: ?plan=home&period=yearly. Sign-in drops the query, so it is kept
// for a day; once signed in with no running plan, the plans pop-up opens on that plan, which
// asks for the plants first (the checkout needs the final choice).
(() => {
  const q = new URLSearchParams(location.search), plan = q.get('plan');
  if (plan !== 'home' && plan !== 'family') return;
  try { localStorage.setItem('ps.wantPlan', JSON.stringify({ plan, period: q.get('period') === 'yearly' ? 'year' : 'month', at: Date.now() })); } catch (e) {}
  q.delete('plan'); q.delete('period');
  history.replaceState(null, '', location.pathname + (q.toString() ? `?${q}` : '') + location.hash);
})();
// The website's plan, once: { plan, period } or null.
export const takeWantPlan = () => {
  let want = null;
  try { want = JSON.parse(localStorage.getItem('ps.wantPlan')); localStorage.removeItem('ps.wantPlan'); } catch (e) {}
  return want && Date.now() - want.at < 86400000 ? want : null;
};

// "Add your plant" in the emails: ?add=plant (SOLAR-473), kept through sign-in with the
// rest of an email's link (auth.jsx). Setup opens its Add plant form, App its Billing Plants
// section with Add plant open; whichever opens it takes it out of the address, so it opens once.
export const addAsked = () => new URLSearchParams(location.search).get('add') === 'plant';
export const takeAddAsk = () => { const r = addAsked(); if (r) dropFromAddress(['add']); return r; };
// Reconnect (an email's ?reconnect=1, or the header's button): Plants opens the form of the plant on
// screen's stopped login (SOLAR-893). Kept until that form closes, Plants finds nothing to open, or
// the owner leaves Plants (SOLAR-898): Settings can mount twice while the account loads, and the first goes.
// The address is read when asked, as signing in puts an email's link back only then (auth.jsx), and
// taken out of it at once, so no page in the browser's history keeps it for Back or Forward (SOLAR-898).
let reconnectAsk = false;
export const askReconnect = () => { reconnectAsk = true; window.dispatchEvent(new Event('ps-reconnect')); };
export const reconnectAsked = () => {
  if (new URLSearchParams(location.search).has('reconnect')) { reconnectAsk = true; dropFromAddress(['reconnect']); }
  return reconnectAsk;
};
export const reconnectDone = () => { dropFromAddress(['reconnect']); reconnectAsk = false; };

// The same moment on the Connect screen and inside Settings; one wording for both.
const NO_PLANT_TEXT = 'has no plant shared with it yet. Your login is saved.';

// One form for a SunSynk login, built from the app's own Settings parts (SOLAR-96).
// `compact`: inside Account's SunSynk logins section (Add plant, Reconnect). Otherwise the
// The pick itself (SOLAR-959): laid out as the Plants page, a card per login (its email in the
// shaded head) and a row per plant; a circle each when exactly 1 must be picked, else a tick box.
// Once room plants are ticked the other boxes can't be ticked (ChooseDialog's head says how to
// swap). lock(p): that row can't be ticked; with a word (tag) the word stands in place of an empty box.
// The last tick stays unless min is 0. Inside ChooseDialog only.
function KeepPicker({ room, value, onChange, logins, min = 1, verb = 'Keep', tag, lock }) {
  const [last, setLast] = React.useState(false);
  const one = room === 1 && min > 0;
  const full = !one && value.length >= room;
  const tick = (id) => {
    setLast(false);
    if (one) return onChange([id]);
    if (value.includes(id)) return value.length <= min ? setLast(true) : onChange(value.filter(x => x !== id));
    if (!full) onChange([...value, id]);
  };
  return (
    <div className="keep-pick">
      {logins.map(acc => (
        <div key={acc.account_id} className="sset login-grp pl-card">
          <div className="pl-head"><span className="pl-who"><Icon id="account" /><span>{acc.kind === 'share' ? 'Shared plants' : acc.username}</span></span></div>
          {acc.plants.map(p => {
            const name = plantLabel(p), on = value.includes(p.plant_id), shut = !!(lock && lock(p)), word = tag && tag(p);
            return (
              <label key={p.plant_id} className="login-plant keep-row">
                <span className="conn-user plant-nm"><Icon id="panel" />{name}</span>
                {word && <span className="keep-tag">{word}</span>}
                {!(shut && word && !on) && <input type={one ? 'radio' : 'checkbox'} name="keep-pick" checked={on} disabled={shut || (full && !on)} aria-label={verb + ' ' + name} onChange={() => tick(p.plant_id)} />}{/* reuse-check: allow: tick boxes, not switches, for the keep pick (SOLAR-486) */}
              </label>
            );
          })}
        </div>
      ))}
      {last && <div className="field-note keep-count warn">{AT.checkoutPick(null, '', 0).none}</div>}
    </div>
  );
}

// The account's plants under their logins, in KeepPicker's shape. A plant two logins reach
// goes under the first; a claimed one under "Shared plants". keep(p): which plants to list.
/** @param {any} a @param {(p: any) => boolean} [keep] */
const acctLogins = (a, keep = () => true) => {
  const seen = new Set(), groups = [];
  const put = (id, kind, name, p) => {
    let g = groups.find(x => x.account_id === id);
    if (!g) groups.push(g = { account_id: id, kind, username: name, plants: [] });
    g.plants.push({ plant_id: p.plant, plant_name: AT.plantName(p) });
  };
  for (const p of a.plants) {
    if (!keep(p) || seen.has(p.plant)) continue;
    seen.add(p.plant);
    // a login that lists it; else, unless the share reaches it, the login it went from
    const l = a.logins.find(x => p.logins.includes(x.id)) || (!p.claimed && a.logins.find(x => (p.gone_logins || []).includes(x.id)));
    if (l) put(l.id, 'login', l.username, p); else put('share', 'share', null, p);
  }
  return groups;
};
export { acctLogins };
// The plants a pick lists: every plant the account reaches, a deleted one too (it starts again
// with no history); a keep pick, only the chosen ones.
const pickLogins = (a, mode) => acctLogins(a, p => mode !== 'keep' || p.chosen);
export { pickLogins };
// The pick's button: 'close' (nothing changed), 'confirm' (SwitchConfirm first: a plant read now
// stops), 'save' (only plants starting: no confirm, SOLAR-781, SOLAR-798), else 'done'.
const pickNext = (mode, going, coming) => mode === 'choose' ? (!going.length && !coming.length ? 'close' : !going.length ? 'save' : 'confirm')
  : mode === 'checkout' && going.length ? 'confirm' : 'done';
export { pickNext };
// After a payment: a place open and a plant that may start (the server's may_start, SOLAR-820).
const pickWaiting = (a) => !!a && a.may_choose && a.open > 0 && a.plants.some(p => p.may_start);
export { pickWaiting };
// Places not yet taken: the free week's, else the plan's; the server's (screen_state free_places, SOLAR-794).
const placesFree = (a) => a.free_places ?? 0;
export { placesFree };
// A plant not read now that can be turned on: not one still being deleted, nor in the free
// week one that had its free week elsewhere; the server's (screen_state may_start, SOLAR-820).
const mayStart = (a, p) => !!p.may_start;
// Choose plants has something to do: a plant to turn off, or one to turn on with a place free.
// starting: only turning one on counts (the locked-plants screen).
const mayPick = (a, starting = false) => !!a && a.may_choose && a.plants.some(p => (!starting && p.chosen) || (placesFree(a) > 0 && mayStart(a, p)));
export { mayPick };
// After a login or a shared plant is linked (SOLAR-781): the new plants that can start go on at
// once when they all fit ({ on }); more than the free places: the pick, with them ({ pick }).
const linkPick = (a, fresh) => {
  const none = { on: [], pick: [] };
  if (!a || !a.may_choose || placesFree(a) <= 0) return none;
  const can = a.plants.filter(p => fresh.includes(p.plant) && mayStart(a, p)).map(p => p.plant);
  return !can.length ? none : can.length <= placesFree(a) ? { on: can, pick: [] } : { on: [], pick: can };
};
export { linkPick };

// A plant going is confirmed here (pickNext): it names the plants that go and says whether each
// one's history is deleted now or kept by another account, the plants that start, and the one line
// on history loading (design, "History fetch speed"). The checkout pick's says when the payment goes through.
function SwitchConfirm({ acct, going, coming, atPayment = false, busy, onConfirm, onCancel }) {
  const t = AT.switchConfirm(acct, going, coming, atPayment);
  return (
    <Dialog keep label={t.title} busy={busy} onClose={onCancel}>
      <div className="confirm-title">{t.title}</div>
      {t.lines.map(l => <div key={l} className="confirm-text">{l}</div>)}
      <div className="conn-form-actions">
        <button type="button" className="ghost-btn" onClick={onCancel} disabled={busy}>{AT.pay.cancel}</button>
        <BusyButton className={t.danger ? 'danger-btn' : 'save-btn'} onClick={onConfirm} busy={busy}>{t.button}</BusyButton>
      </div>
    </Dialog>
  );
}

// Choosing plants: one pop-up for every pick (SOLAR-641).
//   mode 'choose'    the plants read now (Plants page, after a link, after a payment), up to
//                    the plan's places or the free week's. Saved through api_choose_plants; a
//                    plant stopping is confirmed first (SwitchConfirm). prefill: ids to tick.
//   mode 'checkout'  the final choice for plan (a first plan, a restart, an upgrade), before
//                    paying: onDone(ids); a chosen plant going is confirmed first.
//   mode 'keep'      the plants a smaller plan keeps: onDone(ids).
// onDone(ids | null): null when closed with nothing done. onBack: drawn as a step inside the
// pop-up that holds it (the plans pop-up), with Back in place of Cancel.
function ChooseDialog({ acct, mode = 'choose', plan = null, from = 'plants', prefill = [], onDone, onBack = null }) {
  const { useState } = React;
  const chosen = acct.plants.filter(p => p.chosen).map(p => p.plant);
  /** @type {any} */
  const t = mode === 'checkout' ? AT.checkoutPick(acct, plan.name, plan.places)
    : mode === 'keep' ? AT.keepPick(acct, plan.name, plan.places)
    : acct.state === 'none' ? { ...AT.choosePlants(acct), ...AT.weekPick(acct) } : AT.choosePlants(acct);
  // the free week's places or the plan's: the server's (screen_state choose_places, SOLAR-820)
  const room = mode === 'choose' ? acct.choose_places : plan.places;
  // after a link: the plants read now (held on) and the new ones, nothing else (SOLAR-781)
  const logins = from === 'link' ? acctLogins(acct, p => p.chosen || prefill.includes(p.plant)) : pickLogins(acct, mode);
  // a plant whose old history is still being deleted can't be picked until it's gone (SOLAR-659)
  const deleting = (id) => !chosen.includes(id) && !!acct.plants.find(x => x.plant === id)?.deleting;
  // a plant that had its free week on another account can't be ticked in the choose pick: its
  // "Plan needed" tag says why (the server's week_used_elsewhere; the save refuses it too, SOLAR-823)
  const planNeeded = (id) => mode === 'choose' && !chosen.includes(id) && !!acct.plants.find(x => x.plant === id)?.week_used_elsewhere;
  // after a link the plants read now stay on: no history is deleted with no confirm (SOLAR-781)
  const held = (id) => from === 'link' && chosen.includes(id);
  const all = logins.flatMap(g => g.plants.map(x => x.plant_id)).filter(id => !deleting(id));
  // choose: as chosen now, plus a new login's plants; checkout: every plant that fits, chosen
  // ones first; keep: the chosen ones that fit
  const start = mode === 'choose' ? [...new Set([...chosen, ...prefill.filter(id => !deleting(id) && !planNeeded(id))])].slice(0, room)
    : mode === 'checkout' ? [...new Set([...chosen, ...all])].slice(0, room) : chosen.slice(0, room);
  const [picked, setPicked] = useState(start);
  const [confirm, setConfirm] = useState(false);
  const [busy, setBusy] = useState(false);
  const going = chosen.filter(id => !picked.includes(id)), coming = picked.filter(id => !chosen.includes(id));
  const tag = (p) => {
    const s = acct.plants.find(x => x.plant === p.plant_id);
    if (deleting(p.plant_id)) return AT.deletingWord;
    return s && mode === 'choose' && s.week_used_elsewhere ? t.usedElsewhere : null;
  };
  const save = async () => {
    setBusy(true);
    try {
      const a = await saveChosenPlants(picked);
      window.track('plant_switch_done', { from, going: going.length, coming: coming.length, state: acct.state });
      toast(AT.chosenToast(acct, coming, going));
      onDone(picked);
      return a;
    } catch (e) {
      toast(AT.refused(e?.message || ''), { error: true });
      setBusy(false); setConfirm(false);
    }
  };
  const next = () => {
    if (mode !== 'choose' && !picked.length) return;
    const n = pickNext(mode, going, coming);
    if (n === 'close') return onDone(null);
    if (n === 'save') return save();
    if (n === 'confirm') return setConfirm(true);
    onDone(picked);
  };
  const ask = confirm && <SwitchConfirm acct={acct} going={going} coming={coming} atPayment={mode === 'checkout'} busy={busy} onCancel={() => setConfirm(false)}
    onConfirm={mode === 'choose' ? save : () => onDone(picked)} />;
  // its own pop-up: the confirm takes its place; a step: the confirm opens over it, the step stays drawn
  if (ask && !onBack) return ask;
  // the count at the title's right; full, the line under it says how to swap (SOLAR-959)
  // full as KeepPicker has it: a circle pick (exactly 1) is never full
  const c = AT.pickCount(picked.length, room), full = room > 0 && !(room === 1 && mode !== 'choose') && picked.length >= room;
  const sub = [full && c.full, t.note].filter(Boolean).join(' ');
  const body = <>
    {onBack && <button type="button" className="fs-back pick-back" onClick={onBack} disabled={busy}><Icon id="back" />{AT.pay.back}</button>}
    <div className="pick-hd">
      <div className="confirm-title">{t.title}</div>
      <div className="pick-count"><b>{c.count}</b><span>{c.word}</span></div>
    </div>
    {sub && <div className="confirm-text pick-sub">{sub}</div>}
    <KeepPicker logins={logins} room={room} value={picked} onChange={setPicked} min={mode === 'choose' ? 0 : 1}
      verb={mode === 'keep' ? 'Keep' : 'Read'} tag={tag} lock={p => deleting(p.plant_id) || held(p.plant_id) || planNeeded(p.plant_id)} />
    <div className="conn-form-actions">
      {!onBack && <button type="button" className="ghost-btn" onClick={() => onDone(null)} disabled={busy}>{AT.pay.cancel}</button>}
      <BusyButton className="save-btn" onClick={next} busy={busy} disabled={mode !== 'choose' && !picked.length}>{t.button}</BusyButton>
    </div>
  </>;
  // onBack: a step inside the plans pop-up (SOLAR-959), not a pop-up over it
  return onBack ? <div className="pick-step">{body}{ask}</div> : <Dialog keep label={t.title} busy={busy} onClose={() => onDone(null)}>{body}</Dialog>;
}
export { ChooseDialog };

// After a payment (billingReturn): the pick pop-up when the plan has places open and a plant
// waits. Nothing to choose: nothing shows. onDone(ids): the plants read now.
function PickAfterPay({ onDone }) {
  const acct = useAccount();
  const [ask, setAsk] = React.useState(() => !!pickAsked);
  React.useEffect(() => {
    const on = () => { setAsk(true); reloadAccount().catch(() => {}); };
    window.addEventListener('ps-pick', on);
    return () => window.removeEventListener('ps-pick', on);
  }, []);
  const close = () => { pickAsked = false; setAsk(false); };
  const waiting = pickWaiting(acct);
  React.useEffect(() => { if (ask && acct && !waiting) close(); });
  if (!ask || !waiting) return null;
  return <ChooseDialog acct={acct} from="upgrade" onDone={(ids) => { close(); if (ids) onDone({ plants: ids.map(id => ({ id })), paused: [] }); }} />;
}
export { PickAfterPay };

// Connect card that opens in place on a page with no inverter yet (Setup), with its title.
// Either way: one line on which login, the two fields, a note, then Cancel and the green
// button at the right.
function LinkForm({ relink, changing, onLinked, compact, onCancel, initialUsername }) {
  const { useState, useEffect, useRef } = React;
  const [username, setUsername] = useState(initialUsername || '');
  const [password, setPassword] = useState('');
  const [busy, setBusy] = useState(false);
  // The request checks the login, then lists its plants; the button names each half.
  const [finding, setFinding] = useState(false);
  const findTimer = useRef(null);
  // Most households use one email for both, so start from the account's own.
  const [ownEmail, setOwnEmail] = useState(null);
  useEffect(() => {
    if (initialUsername) return;
    let alive = true;
    sb.auth.getSession().then(({ data }) => {
      const email = data.session?.user?.email;
      if (!alive || !email) return;
      setOwnEmail(email);
      setUsername(u => u || email);
    });
    return () => { alive = false; };
  }, []);
  // A failure that isn't one box's is the red toast (SOLAR-166); a box's stays on its label.
  const fail = (text) => toast(text, { error: true });
  const [noPlants, setNoPlants] = useState(false);
  // Field id → message, shown on the label line.
  const { bad, setBad, flag, edited } = useFieldErrors();
  // 'share': no password, the owner shares the plant to us in SunSynk (SOLAR-310).
  const [mode, setMode] = useState('login');
  const [ref, setRef] = useState('');
  // A plant someone else has: its id, for the line on how to get it back.
  const [taken, setTaken] = useState(null);
  const share = mode === 'share' && !relink;
  // The plants a link brought when more than the places open: the owner ticks which run
  // (SOLAR-537). { acct, prefill, done }: the pop-up is up; done(ids) carries on with the plants ticked.
  const [pick, setPick] = useState(null);
  // After a login or a shared plant is linked (SOLAR-781): every new plant that fits goes on at
  // once; more than the places open, the pick. Not after Reconnect or a new password: no login
  // was added.
  // before: the account as it was before the link; a plant it already had is not new (the link
  // lists every plant on the login), so one the owner turned off stays off
  const linked = async (r, before) => {
    const ids = (r.plants || []).map(p => Number(p.id ?? p.plantId)).filter(Boolean);
    // Reconnect or nothing listed: the state is read again (a login back on), nothing chosen
    if (relink || !ids.length) { await reloadAccount().catch(() => null); return onLinked(r); }
    const fresh = ids.filter(id => !before?.plants.some(p => p.plant === id));
    // a read already on its way may have started before the link: wait it out, then read again
    await acctLoad?.catch(() => {});
    const acct = await reloadAccount().catch(() => null);
    const { on: fit, pick: ask } = linkPick(acct, fresh);
    let on = fit, refusal = null;
    if (fit.length) {
      try {
        await saveChosenPlants([...acct.plants.filter(p => p.chosen).map(p => p.plant), ...fit]);
        window.track('plant_switch_done', { from: 'link', going: 0, coming: fit.length, state: acct.state });
      } catch (e) {
        refusal = AT.refused(e?.message || '');
        on = [];
      }
    } else if (ask.length) {
      on = (await new Promise(done => setPick({ acct, prefill: ask, done }))) || [];
      setPick(null);
    }
    // paused: the login's plants not read now (the state not read: nothing was turned on)
    const was = (acct || before)?.plants.filter(p => p.chosen).map(p => p.plant) || [];
    const done = await onLinked({ ...r, paused: ids.filter(id => !on.includes(id) && !was.includes(id)) });
    // after the caller's own toast ("Login added."), so the refusal is the one left showing
    if (refusal) toast(refusal, { error: true });
    return done;
  };

  const check = async () => {
    if (!ref.trim()) return flag({ 'ss-ref': 'Enter a plant ID or serial' });
    setBusy(true); setBad({}); setTaken(null);
    try {
      const before = accountNow();
      await linked(await claimShare(ref.trim()), before);
    } catch (ex) {
      if (ex.taken) setTaken(ex.taken);
      else if (ex.field) flag({ 'ss-ref': ex.message });
      else fail(ex instanceof TypeError ? 'Can’t reach Prince Solar Hub. Check your connection and try again.' : ex.message);
    } finally {
      setBusy(false);
    }
  };

  const submit = async (e) => {
    e?.preventDefault();
    if (share) return check();
    const problems = {};
    if (!username.trim()) problems['ss-user'] = 'Enter your email';
    if (!password) problems['ss-pass'] = 'Enter your password';
    if (Object.keys(problems).length) return flag(problems);
    setBusy(true); setBad({});
    findTimer.current = setTimeout(() => setFinding(true), 2500);
    try {
      const before = accountNow();
      const r = await linkSunsynk(username.trim(), password);
      // No plant yet. Nothing on the server looks at this login again, so Retry has to
      // ask SunSynk afresh: the password stays in memory while the form is up, no longer.
      if (r.warning) {
        if (noPlants) fail('Still no plant on this login.');
        setNoPlants(true);
        return;
      }
      // Busy until the caller has the new login list, or the screen sits idle before it changes.
      await linked(r, before);
      setPassword(''); setNoPlants(false);
    } catch (ex) {
      fail(ex instanceof TypeError ? 'Can’t reach Prince Solar Hub. Check your connection and try again.' : ex.message);
    } finally {
      clearTimeout(findTimer.current); setFinding(false);
      setBusy(false);
    }
  };

  const invalid = (id) => invalidProps(id, bad[id]);
  const green = share ? (busy ? 'Checking…' : 'Check') : noPlants ? (busy ? 'Checking…' : 'Retry now')
    : busy ? (finding ? 'Finding your plant…' : 'Checking your login…')
    : relink ? (changing ? 'Save password' : 'Reconnect') : compact ? 'Add plant' : 'Connect';

  return (
    <form className={compact ? 'conn-form link-form' : 'link-form link-card'} onSubmit={submit} noValidate aria-busy={busy}>
      {pick && <ChooseDialog acct={pick.acct} prefill={pick.prefill} from="link" onDone={pick.done} />}
      {!compact && <h2 className="sset-title">{noPlants ? 'Connected, but no plant yet' : relink ? 'Reconnect SunSynk' : 'Connect your solar system'}</h2>}
      {!compact && !relink && !noPlants && <p className="sset-note">SunSynk calls your solar system a plant.</p>}{/* reuse-check: allow: owner-approved wording (SOLAR-997) */}
      {!relink && !noPlants && (
        <Segmented block label="How to add it" className="link-mode" value={mode}
          onChange={(m) => { setMode(m); setBad({}); setTaken(null); window.track('link_mode_picked', { mode: m }); }}
          options={[{ value: 'login', label: 'SunSynk login' }, { value: 'share', label: 'Share plant' }]} />
      )}
      {share ? (<>
        <p className="sset-note">No password needed. In SunSynk Connect, share your plant with <b>{SHARE_TO}</b> as a Visitor.</p>
        <div className="field link-last">
          <FieldLabel id="ss-ref" label="Plant ID or inverter serial number" error={bad['ss-ref']} />
          <input id="ss-ref" className="input" type="text" inputMode="text" autoComplete="off" placeholder="123456" value={ref}
                 onChange={(e) => { setRef(e.target.value); edited('ss-ref'); setTaken(null); }} {...invalid('ss-ref')} />
        </div>
        {taken ? (
          <div className="field-note link-note" role="alert">
            {taken} is linked to another account. If it’s yours, remove the share in SunSynk, wait 2 hours, share it again and press Check.
            {' '}Or <a className="mini-link" href={`mailto:hello@princesolarhub.co.za?subject=${encodeURIComponent(`${taken} is linked to another account`)}`}
                     onClick={() => window.track('share_taken_email_done')}>email us</a>.
          </div>
        ) : (
          <div className="field-note link-note">Only the person who created the plant in SunSynk can share it. Installer set it up? Ask them or SunSynk support to share it.</div>
        )}
      </>) : noPlants ? (
        // The login worked but SunSynk lists no plant for it. Say so and offer Retry; never
        // send the owner to an installer or SunSynk.
        <p className="sset-note"><b>{username.trim()}</b> {NO_PLANT_TEXT}</p>
      ) : (<>
        {/* changing: a new SunSynk password for a login that still works, so nothing stopped */}
        {!changing && <p className="sset-note">{relink
          ? 'SunSynk disconnected. Your history is safe.'
          : 'Use your SunSynk Connect login. We never store your password.'}</p>}
        {/* In Account the two fields share one line, as they did before (SOLAR-97); a phone
            stacks them. On the Connect card they stack. */}
        <div className={compact ? 'field-row' : undefined}>
          <div className="field">
            <FieldLabel id="ss-user" label="SunSynk email" error={bad['ss-user']} hint={ownEmail && username === ownEmail ? 'Your account email' : null} />
            <input id="ss-user" className="input" type="text" placeholder="you@example.com" value={username} autoComplete="off"
                   readOnly={!!relink} onChange={(e) => { setUsername(e.target.value); edited('ss-user'); }} {...invalid('ss-user')} />
          </div>
          <div className="field link-last">
            <FieldLabel id="ss-pass" label="SunSynk password" error={bad['ss-pass']} />
            <PasswordInput id="ss-pass" className="input" value={password} onChange={(v) => { setPassword(v); edited('ss-pass'); }} aria={invalid('ss-pass')} />
          </div>
        </div>
        {!compact && <div className="field-note link-note">Disconnect any time in Plants.</div>}
      </>)}
      {!relink && !noPlants && <div className="field-note link-note">We only read your solar data. We never change your inverter settings.</div>}
      <div className="conn-form-actions link-actions">
        {noPlants
          ? <button type="button" className="ghost-btn" disabled={busy} onClick={() => { setNoPlants(false); setPassword(''); }}>Use a different login</button>
          : onCancel && <button type="button" className="ghost-btn" onClick={onCancel} disabled={busy}>Cancel</button>}
        <BusyButton type="submit" className="save-btn" busy={busy}>{green}</BusyButton>
      </div>
    </form>
  );
}
export { LinkForm };

// The link form over the page, as Add plant and Reconnect open it. Closing it is
// its Cancel. note: a line above the form.
function LinkDialog({ title, note, onCancel, ...form }) {
  return (
    <Dialog keep label={title} onClose={onCancel}>
      <div className="confirm-title">{title}</div>
      {note && <div className="confirm-text">{note}</div>}
      <LinkForm compact onCancel={onCancel} {...form} />
    </Dialog>
  );
}
export { LinkDialog };
/**
 * Sits inside AuthGate. Hands the login list to its child, which shows the dashboard
 * when a login lists a plant and the Setup frame (Connect on Live) when none does.
 * A read that failed shows its own card, since it says nothing about the logins. A login that needs reconnecting never
 * hides the dashboard, even when every login has died: the stored readings are
 * still worth seeing, and the app shell shows a banner leading to Settings, where
 * each login reconnects on its own.
 */
// A plant to show: on some login, and not paused (SOLAR-208). Paused plants are listed
// in Account only, so an account with nothing else stays on the Connect screen.
export const hasActivePlant = (accounts) => accounts.some(a => (a.plants || []).some(p => !p.paused));

export function LinkGate({ children, fallback = null }) {
  const [checking, setChecking] = React.useState(false);
  const { loading, accounts, error, refresh } = useLinkStatus();
  // The wall tablet's connection drops for minutes at a time, and Chrome on iPad reloads
  // the page now and then; a reload inside a drop fails both tries and used to sit on
  // "Couldn't check" until someone tapped it (SOLAR-21). Keep checking while stuck there:
  // every 15 s, and the moment the tablet is back online or on screen.
  const stuck = !loading && !!error && !hasActivePlant(accounts);
  React.useEffect(() => {
    if (!stuck) return;
    // One read at a time: a read inside a drop can take its full 20 s.
    let busy = false;
    const again = () => {
      if (busy || document.visibilityState !== 'visible') return;
      busy = true; refresh().finally(() => { busy = false; });
    };
    const timer = setInterval(again, 15000);
    window.addEventListener('online', again); // reuse-check: allow (signed out: no store yet)
    document.addEventListener('visibilitychange', again); // reuse-check: allow (signed out: no store yet)
    return () => { clearInterval(timer); window.removeEventListener('online', again); document.removeEventListener('visibilitychange', again); };
  }, [stuck, refresh]);

  if (loading) return fallback;

  // A read that failed says nothing about the logins, so it must not ask for one: a
  // household with plants would land on Connect, and a login that just connected would
  // be asked for again.
  if (!hasActivePlant(accounts)) {
    if (error) {
      const retry = async (e) => { e.preventDefault(); setChecking(true); await refresh(); setChecking(false); };
      return (
        <div className="login-wrap">
          {/* the device's own connection first, else it is us: not the SunSynk logins (SOLAR-604) */}
          <AuthCard title={navigator.onLine === false ? 'You’re offline' : 'Can’t reach Prince Solar Hub'}
            sub={navigator.onLine === false ? 'Check your internet, then try again.' : 'Try again in a minute.'} onSubmit={retry} busy={checking}>
            <BusyButton type="submit" busy={checking} busyText="Checking…">Try again</BusyButton>
            {/* No server text on screen (SOLAR-163). */}
            <div className="login-links"><SignOutButton className="login-link quiet" /></div>
          </AuthCard>
        </div>
      );
    }
  }
  return typeof children === 'function' ? children({ accounts, error, refresh }) : children;
};
