// ============================================================================
// plan-link.jsx — a sign-up link's screens (SOLAR-768): /?signup#plan=<token>.
//
// The token stays in the address until the link is used or put aside, so an app's own browser
// (WhatsApp) that hands the page to Safari or Chrome hands it over too. It is also kept in this
// browser for 30 days (signing in comes back to the bare address), and an email sign-up carries it
// in the user's own data, so the email may be opened on another device. Google sign-in is a pop-up
// on this page, with no redirect.
// ============================================================================

import React from 'react';
import { SaveToast } from './app.jsx';
import { AuthCard, SignOutButton } from './auth.jsx';
import { BusyButton } from './components.jsx';
import { claimPlanLink, fetchPlanLink, planLinkTold } from './data.jsx';
import { AT } from './link.jsx';
import { sb } from './sb.js';

const STORE = 'ps.planLink', DONE = 'ps.planLink.done', KEEP_MS = 30 * 86400000;
const fromHash = () => new URLSearchParams(location.hash.slice(1)).get('plan');
let token = fromHash();
let opened = !!token;      // by the link itself, not kept from before
try {
  if (token) localStorage.setItem(STORE, JSON.stringify({ t: token, at: Date.now() }));
  else { const kept = JSON.parse(localStorage.getItem(STORE)); if (kept && Date.now() - kept.at < KEEP_MS) token = kept.t; else localStorage.removeItem(STORE); }
} catch { /* storage blocked: the address and this page have it */ }
// the link pasted into a tab that has the app open
window.addEventListener('hashchange', () => { const t = fromHash(); if (t && t !== token) location.reload(); });

export const planToken = () => token;
/** Opened by the link itself: only then is an account already there asked, or a dead link told. */
export const linkOpened = () => opened;
/** The link is used or put aside: out of the page, the browser and the address. */
export function dropPlanToken(t = token) {
  try { if (t) localStorage.setItem(DONE, t.slice(0, 8)); } catch { /* storage blocked */ }
  if (t !== token) return;          // another link opened meanwhile stays
  try { localStorage.removeItem(STORE); } catch { /* storage blocked */ }
  token = null; opened = false;
  if (fromHash()) history.replaceState(history.state, '', location.pathname + location.search);
}
// the one an email sign-up carried, unless this browser is done with it
const carried = (user) => {
  const t = user.user_metadata?.plan_link;
  try { return t && localStorage.getItem(DONE) !== t.slice(0, 8) ? t : null; } catch { return t; }
};
// the sign-in came from this page's own form, not from another tab or before
let signingUp = false;
export const markLinkSignUp = () => { signingUp = true; };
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
      // kept from before and over: gone, nothing said
      if (link && link.status !== 'open' && !opened) dropPlanToken();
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
  const [view, setView] = React.useState(() => {
    const own = carried(user);
    // a kept link, the app opened by its own address: the app. Only a sign-up made here still uses it
    return own || (token && (opened || (signingUp && justMade(user)))) ? { at: 'wait' } : { at: 'app' };
  });
  // kept through the steps: the store is cleared on the way
  const mine = React.useRef(null);
  const toApp = () => { dropPlanToken(mine.current); setView({ at: 'app' }); };
  const answer = (r, how) => {
    if (r.result === 'claimed') window.track('plan_link_claimed_done', { plan: r.plan, months: r.months, started: r.started, how });
    else if (r.result !== 'yours') window.track('plan_link_refused_done', { result: r.result });
    if (r.result === 'claimed' && r.started) return setView({ at: 'started', r });
    if (r.result === 'claimed' || r.result === 'yours') return toApp();
    setView({ at: 'no', status: r.result, link: r });
  };
  const claim = async (how) => {
    let r;
    try { r = await claimPlanLink(mine.current); }
    // kept, so the next open tries again
    catch { return setView({ at: 'failed', how }); }
    // the token off this session too (the server took it off the account)
    if (user.user_metadata?.plan_link) sb.auth.refreshSession().catch(() => {});
    answer(r, how);
  };
  React.useEffect(() => {
    if (view.at !== 'wait') return;
    const own = carried(user);
    // the link just opened before one carried from the sign-up
    mine.current = opened ? token : own || token;
    if (mine.current === own || (signingUp && justMade(user))) { claim('sign_up'); return; }
    let alive = true;
    fetchPlanLink(mine.current).then(link => {
      if (!alive) return;
      window.track('plan_link_opened', { status: link.status, plan: link.plan, months: link.months, signed_in: true });
      if (link.mine === 'yours' && link.status === 'used') return toApp();
      const no = link.status !== 'open' ? link.status : link.mine;
      if (link.mine === 'yours' && link.status === 'expired') planLinkTold().catch(() => {});   // said here: not again in the app
      setView(no ? { at: 'no', status: no, link } : { at: 'ask', link });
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
    <PlanLinkCard t={AT.planLink.no(view.status, view.link, <b>{user.email}</b>)} button={AT.planLink.account} onGo={toApp}>{signOut}</PlanLinkCard>
  );
  return children;
}
