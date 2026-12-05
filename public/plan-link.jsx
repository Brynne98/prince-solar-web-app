// ============================================================================
// plan-link.jsx — a sign-up link's screens (SOLAR-768): /?signup#plan=<token>.
//
// The token stays in the address until the link is used or put aside, and nowhere else in the browser: an
// app's own browser (WhatsApp) that hands the page to Safari or Chrome hands it over too, and the app opened
// by its own address never uses a link. Google sign-in is a pop-up on this page, with no redirect. An email
// sign-up carries the link sealed to its address (api_plan_link_seal), so the email may be opened on another
// device.
// ============================================================================

import React from 'react';
import { SaveToast } from './app.jsx';
import { AuthCard, SignOutButton } from './auth.jsx';
import { BusyButton } from './components.jsx';
import { claimPlanLink, fetchPlanLink, planLinkTold } from './data.jsx';
import { AT, withTimeout } from './link.jsx';
import { sb } from './sb.js';

const fromHash = () => new URLSearchParams(location.hash.slice(1)).get('plan');
let token = fromHash();
// the link pasted into a tab that has the app open
window.addEventListener('hashchange', () => { const t = fromHash(); if (t && t !== token) location.reload(); });

export const planToken = () => token;
/** The link is used or put aside: out of the page and the address. t: the one handled. */
export function dropPlanToken(t = token) {
  if (t !== token) return;          // another link opened meanwhile stays
  token = null;
  hidePlanToken();
}
/** A page's own #section leaves the address on a tab change; a #plan= link stays until it is handled
 *  (SOLAR-777: "A payment is going through" asks to open the link again). */
export function clearPageHash() {
  if (location.hash && !fromHash()) history.replaceState(history.state, '', location.pathname + location.search);
}
// out of the address, kept in this page
function hidePlanToken() {
  if (fromHash()) history.replaceState(history.state, '', location.pathname + location.search);
}
// answers that are not for good, and those about the link itself; any other is about this account
const FOR_NOW = ['payment_open', 'too_many_tries'], OF_LINK = ['used', 'cancelled', 'expired', 'unknown'];
// the one an email sign-up carried
const carried = (user) => user.user_metadata?.plan_link || null;
// the account this page's own form signs up: its seal (email), or the address Google's pop-up answered with.
// A session from another tab is neither
let mySeal = null, myGoogle = null;
export const markLinkEmail = (seal) => { mySeal = seal; };
export const markLinkGoogle = (credential) => {
  try { myGoogle = JSON.parse(atob(credential.split('.')[1].replace(/-/g, '+').replace(/_/g, '/'))).email?.toLowerCase() || null; } catch { myGoogle = null; }
};
// made by this very sign-in (Google)
const justMade = (u) => {
  const last = Date.parse(u.last_sign_in_at);
  return Math.abs(last - Date.parse(u.created_at)) < 5000 && Math.abs(Date.now() - last) < 600000;
};

const HouseIcon = () => (
  <svg className="ico" viewBox="0 0 20 20" aria-hidden="true"><path d="M3 9l7-6 7 6v8H3z" /><path d="M8 17v-5h4v5" /></svg>
);
/** What the link gives, over the sign-up form. */
export const PlanGift = ({ link }) => {
  const t = AT.planLink.gift(link);
  return <div className="plan-gift"><span className="plan-ico"><HouseIcon /></span><div><b>{t.title}</b><span>{t.sub}</span></div></div>;
};

/** A link's screen: words, one button, one quiet link or two. */
export function PlanLinkCard({ t, button, onGo, children }) {
  const [busy, setBusy] = React.useState(false);
  const go = async (e) => { e.preventDefault(); setBusy(true); try { await onGo(); } finally { setBusy(false); } };
  return (
    <div className="login-wrap">
      <AuthCard title={t.title} sub={t.sub} onSubmit={go} busy={busy}>
        <BusyButton type="submit" busy={busy}>{button}</BusyButton>
        {children && <div className="login-links">{children}</div>}
      </AuthCard>
      <SaveToast />
    </div>
  );
}

// The link read: { loading, link }. link null: it could not be read (no connection).
export function usePlanLink(on) {
  const [state, setState] = React.useState({ loading: true, link: null });
  React.useEffect(() => {
    if (!on) return;
    let alive = true;
    fetchPlanLink(token).catch(() => null).then(link => {
      if (!alive) return;
      if (link) window.track('plan_link_opened', { status: link.status, plan: link.plan, months: link.months, signed_in: false });
      setState({ loading: false, link });
    });
    return () => { alive = false; };
  }, [on]);
  return state;
}

/** Signed out with a link that gives nothing any more. onSignIn, onSignUp: the plain screens. */
export function DeadPlanLink({ status, onSignIn, onSignUp }) {
  return (
    <PlanLinkCard t={AT.planLink.dead(status)} button={AT.planLink.signIn} onGo={() => { dropPlanToken(); onSignIn(); }}>
      <button type="button" className="login-link" onClick={() => { dropPlanToken(); onSignUp(); }}>{AT.planLink.create}</button>
    </PlanLinkCard>
  );
}

/** Signed in: a new sign-up's link is used at once; anyone else is asked; then the app. */
export function PlanLinkGate({ user, fallback, children }) {
  const [view, setView] = React.useState(() => ({ at: token || carried(user) ? 'wait' : 'app' }));
  const mine = React.useRef(null);
  // the sign-up's own seal is the link open here
  const drop = () => dropPlanToken(mine.current === mySeal ? token : mine.current);
  const toApp = () => { drop(); setView({ at: 'app' }); };
  // Refused for good: out of the address at once. The link is over: gone. This account may not: kept in this
  // page, so "Not you? Sign out" hands it to the next person. For now: it stays in the address, for later
  const refuse = (status, link) => {
    if (OF_LINK.includes(status)) drop(); else if (!FOR_NOW.includes(status)) hidePlanToken();
    setView({ at: 'no', status, link });
  };
  const answer = (r, how) => {
    if (r.result === 'claimed') window.track('plan_link_claimed_done', { plan: r.plan, months: r.months, started: r.started, how });
    else if (r.result !== 'yours') window.track('plan_link_refused_done', { result: r.result });
    if (r.result === 'claimed' && r.started) return setView({ at: 'started', r });
    if (r.result === 'claimed' || r.result === 'yours') return toApp();
    // their own link, its time over, a payment going through: nothing to say, the payment decides
    // (SOLAR-777). Kept, so the next open asks again once it is done
    if (r.result === 'payment_open' && r.mine) return setView({ at: 'app' });
    refuse(r.result, r);
  };
  const claim = async (how) => {
    let r;
    try { r = await claimPlanLink(mine.current, user.id); }
    // kept, so the next open tries again
    catch { return setView({ at: 'failed', how }); }
    // signed in as someone else meanwhile (another tab): asked again, for them
    if (r.result === 'other_account') return location.reload();
    // off this session too (the server took it off the account), before the answer shows: a reload then
    // does not try it again. Not answered for good: kept
    // At most 5 s: a dropped connection would hold the loading screen ~30 s (SOLAR-777)
    if (carried(user) && !FOR_NOW.includes(r.result)) await withTimeout(sb.auth.refreshSession(), 5000).catch(() => {});
    answer(r, how);
  };
  React.useEffect(() => {
    if (view.at !== 'wait') return;
    const own = carried(user);
    // the link open here before one carried by a sign-up elsewhere; that one stays for later
    const ours = own ? own === mySeal : !!myGoogle && myGoogle === user.email?.toLowerCase() && justMade(user);
    mine.current = ours ? own || token : token || own;
    if (!token || ours) { claim('sign_up'); return; }
    let alive = true;
    fetchPlanLink(mine.current).then(link => {
      if (!alive) return;
      window.track('plan_link_opened', { status: link.status, plan: link.plan, months: link.months, signed_in: true });
      if (link.mine === 'yours' && link.status === 'used') return toApp();
      // a payment going through (their own link, its time over, or one they could still use): no card,
      // the app; the link stays for the next open, once the payment is answered (SOLAR-777, Sol)
      if (link.mine === 'payment_open') return setView({ at: 'app' });
      const no = link.status !== 'open' ? link.status : link.mine;
      if (link.mine === 'yours' && link.status === 'expired') planLinkTold().catch(() => {});   // said here: not again in the app
      if (no) refuse(no, link); else setView({ at: 'ask', link });
    }, () => alive && setView({ at: 'app' }));      // not read: the app, and the link is kept
    return () => { alive = false; };
  }, []); // eslint-disable-line react-hooks/exhaustive-deps
  const signOut = <SignOutButton className="login-link quiet">{AT.planLink.notYou}</SignOutButton>;
  if (view.at === 'wait') return fallback;
  if (view.at === 'ask') return (
    <PlanLinkCard t={AT.planLink.ask(view.link, <b>{user.email}</b>)} button={AT.planLink.use} onGo={() => claim('asked')}>
      {signOut}
    </PlanLinkCard>
  );
  if (view.at === 'failed') return (
    <PlanLinkCard t={AT.planLink.failed} button={AT.planLink.again} onGo={() => claim(view.how)}>
      <button type="button" className="login-link quiet" onClick={() => setView({ at: 'app' })}>{AT.planLink.later}</button>
    </PlanLinkCard>
  );
  if (view.at === 'started') return <PlanLinkCard t={AT.planLink.started(view.r)} button={AT.planLink.goOn} onGo={toApp} />;
  if (view.at === 'no') return (
    <PlanLinkCard t={AT.planLink.no(view.status, view.link, <b>{user.email}</b>)} button={AT.planLink.account} onGo={FOR_NOW.includes(view.status) ? () => setView({ at: 'app' }) : toApp}>{signOut}</PlanLinkCard>
  );
  return children;
}
