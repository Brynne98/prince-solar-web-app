// ============================================================================
// auth.jsx — Supabase session + the sign-in / sign-up / reset screens.
//
// Every read goes through an api_* RPC granted to `authenticated`, so the app needs
// a signed-in session before it can show anything. The session is persisted by
// supabase-js in localStorage and auto-refreshed, so a wall-mounted tablet signs in
// once and stays in.
//
// Four screens, one component, switched by `mode`:
//   signin    email + password
//   signup    email + password, Google first. If the project requires email
//             confirmation it moves on to `inbox`; otherwise they land straight in
//             the app (and then on the Connect screen, step 2 of 2).
//   inbox     "Check your inbox": no form. The emailed link signs them in, and a
//             sign-in in another tab of this browser reaches this one too
//             (supabase-js broadcasts it), so the screen moves on by itself.
//   forgot    email → reset link
//   link      from a confirm or reset email: one button that spends the link (SOLAR-586)
//   recovery  reached from the reset link. Supabase signs the user in with a
//             short-lived session and fires PASSWORD_RECOVERY; we ask for the new
//             password and call updateUser. Until then the app is gated.
//
// Sign-in and sign-up also offer "Continue with Google", as Google's own button
// (SOLAR-122). It signs in through a Google popup on this page and hands back an ID
// token, which signInWithIdToken trades for a session, so the same onAuthStateChange
// path lights the app up. Google's popup names this site, not the Supabase host that
// a redirect would go through. A Google account whose email already has a password
// login is linked to it. There is no redirect fallback: it would go through
// supabase.co, which Google's brand check won't accept as ours. If Google's script
// is blocked, the card says so and email sign-in still works.
// ============================================================================

import React from 'react';
import { SaveToast, toast } from './app.jsx';
import { BusyButton } from './components.jsx';
import { pushTurnOff, sealPlanLink } from './data.jsx';
import { DeadPlanLink, PlanGift, PlanLinkGate, markLinkEmail, markLinkGoogle, planToken, usePlanLink } from './plan-link.jsx';
import { sb, SESSION_KEY } from './sb.js';
// Where emailed links (confirmation, password reset) bring the user back to.
const SITE_URL = location.origin + location.pathname.replace(/\/[^/]*$/, '/');
// Reset links come back tagged, so an expired one can be told from a confirmation (SOLAR-198).
const RESET_URL = SITE_URL + '?link=reset';
// A failed emailed link comes back as #error_code=…. supabase-js reads it on start and
// signs out, and the sign-out clears the hash, so keep it from before that (SOLAR-340).
let linkHash = location.hash.slice(1);
// Confirm and reset emails link here as #verify=<token hash>&type=signup|recovery (SOLAR-586).
// Mail scanners (Outlook Safe Links) open every link first; Supabase's own one-time link
// was spent by that visit, and the person then saw "expired". Here the link is spent only
// when the person taps the button. Taken out of the address at once.
// Read after the last '#': the email adds its own after the caller-set address, which
// could carry a #verify of its own.
let pendingLink = (() => {
  const p = new URLSearchParams(location.hash.split('#').pop()), token_hash = p.get('verify'), type = p.get('type');
  if (!token_hash || !['signup', 'recovery'].includes(type)) return null;
  linkHash = '';
  history.replaceState(null, '', location.pathname + location.search);
  return { token_hash, type };
})();

// "Reset password" in the password-changed email links to ?reset=1 (SOLAR-155). Signed in,
// it opens Change password on Account; signed out, "Forgot password?". Read once and taken
// out of the address, so a reload or a later sign-in doesn't open it again.
let resetPending = new URLSearchParams(location.search).get('reset') === '1';
if (resetPending) {
  const u = new URL(location.href);
  u.searchParams.delete('reset');
  history.replaceState(null, '', u.pathname + u.search + u.hash);
}
// Takes those params (and the #section, with hash) out of the address, leaving the rest.
export const dropFromAddress = (keys, hash = false) => {
  const u = new URL(location.href);
  keys.forEach(k => u.searchParams.delete(k));
  if (hash) u.hash = '';
  if (u.href !== location.href) history.replaceState(null, '', u.pathname + u.search + u.hash);
};
export const resetAsked = () => resetPending;
export const takeResetAsk = () => { const r = resetPending; resetPending = false; return r; };

// An email's link to a page (SOLAR-473): ?tab, ?section, ?plant, ?pay, ?add, ?reconnect (SOLAR-893). Signing in with
// Google or an emailed link comes back to the bare address, so the link is kept a day and
// put back in the address once signed in, once; the pages then read and clear it as usual.
const DEEP_KEYS = ['tab', 'section', 'plant', 'pay', 'add', 'reconnect'], DEEP_STORE = 'ps.deepLink';
(() => {
  const q = new URLSearchParams(location.search), keep = new URLSearchParams();
  DEEP_KEYS.forEach(k => { if (q.has(k)) keep.set(k, q.get(k)); });
  if (keep.toString()) try { localStorage.setItem(DEEP_STORE, JSON.stringify({ q: keep.toString(), at: Date.now() })); } catch {}
})();
const restoreDeepLink = () => {
  let kept = null;
  try { kept = JSON.parse(localStorage.getItem(DEEP_STORE)); localStorage.removeItem(DEEP_STORE); } catch {}
  if (!kept || Date.now() - kept.at > 86400000) return;
  const u = new URL(location.href);
  new URLSearchParams(kept.q).forEach((v, k) => u.searchParams.set(k, v));
  if (u.href !== location.href) history.replaceState(null, '', u.pathname + u.search + u.hash);
};
sb.auth.onAuthStateChange((event, session) => { if (session) restoreDeepLink(); });

// Resolves once the initial session lookup is done, so the first render doesn't
// flash the login form at an already-signed-in user. `recovering` is true from the
// moment a reset link lands until the user sets a new password.
export function useSession() {
  const { useState, useEffect } = React;
  const [state, setState] = useState({ loading: true, session: null, recovering: false });

  useEffect(() => {
    let alive = true;
    sb.auth.getSession().then(({ data }) => {
      if (data.session) { restoreDeepLink(); window.identifyUser(data.session.user.id); }
      if (alive) setState(s => ({ ...s, loading: false, session: data.session || null }));
    });
    const { data: sub } = sb.auth.onAuthStateChange((event, session) => {
      // A first sign-in is a sign-up: email confirmed (or Google account made) and signed in
      // in the same minute, and that minute is now (SOLAR-85).
      if (event === 'SIGNED_IN' && session) {
        // ?signup has opened its screen; left in, the next sign-out would open Create an account
        dropFromAddress(['signup']);
        const u = session.user, last = Date.parse(u.last_sign_in_at);
        window.identifyUser(u.id);
        // Every open tab gets this SIGNED_IN, and so does each load in that minute. The
        // first tab to take the lock marks the user in shared storage; the rest see the
        // mark and send nothing (SOLAR-456).
        const key = 'synsynk.signup.' + u.id;
        const once = () => {
          if (localStorage.getItem(key)) return;
          localStorage.setItem(key, '1');
          window.track('sign_up_done', { method: u.app_metadata?.provider, ...window.signupSource(u.id) });
        };
        if (Math.abs(last - Date.parse(u.email_confirmed_at || u.created_at)) < 60000 && Date.now() - last < 60000)
          navigator.locks ? navigator.locks.request(key, once) : once();
        else window.dropSignupSource(true);   // an existing account: a source left unclaimed is no one's (SOLAR-861)
      }
      if (event === 'SIGNED_OUT') window.identifyUser(null);
      if (!alive) return;
      if (event === 'PASSWORD_RECOVERY') setState({ loading: false, session, recovering: true });
      // Whoever signs in next starts on the dashboard, not on the Settings tab the
      // last person signed out from: the address loses its page and plant too.
      else if (event === 'SIGNED_OUT') {
        localStorage.removeItem('synsynk.tab');
        localStorage.removeItem('ps.plantName'); // the next person never sees this one's plant name (SOLAR-874)
        // a link opened here stays in it for the next person (SOLAR-768)
        dropFromAddress(['tab', 'plant', 'section', 'pay', 'add', 'reconnect'], !planToken());
        setState({ loading: false, session: null, recovering: false });
      }
      else setState(s => ({ ...s, loading: false, session: session || null }));
    });
    return () => { alive = false; sub.subscription.unsubscribe(); };
  }, []);

  return { ...state, doneRecovering: () => setState(s => ({ ...s, recovering: false })) };
};

// Eye / eye-with-a-line-through-it, for the reveal toggle.
const EyeIcon = () => (
  <svg className="ico" viewBox="0 0 20 20" aria-hidden="true">
    <path d="M1.5 10S4.5 4.5 10 4.5 18.5 10 18.5 10 15.5 15.5 10 15.5 1.5 10 1.5 10Z" />
    <circle cx="10" cy="10" r="2.5" />
  </svg>
);
const EyeOffIcon = () => (
  <svg className="ico" viewBox="0 0 20 20" aria-hidden="true">
    <path d="M8.1 4.7A7.7 7.7 0 0 1 10 4.5c5.5 0 8.5 5.5 8.5 5.5a15 15 0 0 1-2.4 3.1M4.4 6A15 15 0 0 0 1.5 10S4.5 15.5 10 15.5c1.2 0 2.2-.2 3.2-.6" />
    <path d="M8.3 8.3a2.5 2.5 0 0 0 3.4 3.4" />
    <path d="M2.5 2.5l15 15" />
  </svg>
);

/** Google's four-colour G, as drawn in their sign-in branding guide. */
const GoogleMark = () => (
  <svg width="20" height="20" viewBox="0 0 48 48" aria-hidden="true"> {/* reuse-check: allow: Google's own mark, filled */}
    <path fill="#EA4335" d="M24 9.5c3.5 0 6.6 1.2 9.1 3.6l6.8-6.8C35.8 2.5 30.3 0 24 0 14.6 0 6.5 5.4 2.6 13.2l7.9 6.1C12.4 13.7 17.7 9.5 24 9.5z"/>
    <path fill="#4285F4" d="M46.5 24.5c0-1.6-.1-3.1-.4-4.5H24v8.5h12.7c-.6 2.9-2.2 5.4-4.7 7.1l7.6 5.9c4.4-4.1 6.9-10.1 6.9-17z"/>
    <path fill="#FBBC05" d="M10.5 28.7c-.5-1.5-.8-3-.8-4.7s.3-3.2.8-4.7l-7.9-6.1C1 16.5 0 20.1 0 24s1 7.5 2.6 10.8l7.9-6.1z"/>
    <path fill="#34A853" d="M24 48c6.5 0 11.9-2.1 15.9-5.8l-7.6-5.9c-2.1 1.4-4.9 2.3-8.3 2.3-6.3 0-11.6-4.2-13.5-9.9l-7.9 6.1C6.5 42.6 14.6 48 24 48z"/>
  </svg>
);

/** "Continue with Google" (SOLAR-122), in our own look over Google's real button. Signs in through a Google
 *  popup and passes the ID token to Supabase. Google hashes the nonce we give it into
 *  the token; Supabase checks the token against the plain one. Google's button only
 *  comes in its own look (and turns into "Continue as <name>"), so it sits invisible
 *  on top of ours, stretched to cover it, and takes the click. */
function GoogleSignIn({ onStart, onDone }) {
  const { useState, useEffect, useRef } = React;
  const box = useRef(null);
  const [state, setState] = useState('loading'); // loading | ready | failed
  // Kept current for Google's callback, which is registered once.
  const cbs = useRef({});
  cbs.current = { onStart, onDone };

  useEffect(() => {
    let alive = true, tries = 0;
    const raw = btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32))));
    // Google's script (276 KB) loads only for the sign-in screen, not on every open
    // (SOLAR-143), and only once the page has loaded, so the screen shows first (SOLAR-858).
    // Our look of the button shows meanwhile. No integrity hash: Google updates it in place (SOLAR-122).
    const add = () => {
      if (!alive || document.getElementById('gsi-client')) return setup();
      const s = document.createElement('script');
      s.id = 'gsi-client'; s.src = 'https://accounts.google.com/gsi/client'; s.async = true;
      document.head.appendChild(s);
      setup();
    };
    const setup = async () => {
      if (!alive) return;
      if (!window.google?.accounts?.id) {
        // async script: wait up to 10 s, then give up on it.
        if (++tries > 50) return setState('failed');
        return setTimeout(setup, 200);
      }
      const hash = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(raw));
      if (!alive) return;
      window.google.accounts.id.initialize({
        client_id: window.GOOGLE_CLIENT_ID,
        nonce: Array.from(new Uint8Array(hash), b => b.toString(16).padStart(2, '0')).join(''),
        auto_select: false,
        callback: async ({ credential }) => {
          cbs.current.onStart();
          markLinkGoogle(credential);
          const { error } = await sb.auth.signInWithIdToken({ provider: 'google', token: credential, nonce: raw });
          if (!error) window.track('sign_in_done', { method: 'google' });
          cbs.current.onDone(error);
        },
      });
      window.google.accounts.id.renderButton(box.current, {
        type: 'standard', theme: 'filled_black', size: 'large', shape: 'rectangular',
        text: 'continue_with', logo_alignment: 'center', width: Math.min(400, box.current.offsetWidth || 320),
      });
      // Stretch Google's button over ours so every part of ours opens Google.
      const g = box.current.firstElementChild;
      if (g && g.offsetWidth && g.offsetHeight) {
        g.style.transform = `scale(${box.current.offsetWidth / g.offsetWidth}, ${box.current.offsetHeight / g.offsetHeight})`;
      }
      setState('ready');
    };
    if (document.readyState === 'complete') add();
    else window.addEventListener('load', add, { once: true });
    return () => { alive = false; window.removeEventListener('load', add); };
  }, []);

  // Blocked by a privacy setting or extension, or Google is down: the button goes, a toast says why.
  useEffect(() => { if (state === 'failed') sayError('Google sign-in didn’t load. Use your email instead.'); }, [state]);
  if (state === 'failed') return null;
  return (
    <div className="gsi-wrap">
      <div className="login-google" aria-hidden="true"><GoogleMark /> Continue with Google</div>
      <div ref={box} className="gsi-box" />
    </div>
  );
}

/** The bot check (SOLAR-533): Cloudflare Turnstile's box. Supabase refuses sign-in, sign-up,
 *  reset and resend without its token once the check is on. `hold` is a ref; the form calls
 *  `await hold.current?.()` for a token and passes it as `captchaToken`. A token works once,
 *  so each take starts the next one. Cloudflare's script (~1.9 MB with its check) loads once the
 *  page has finished loading, or sooner on a focus or tap of the form (SOLAR-858), so the token is
 *  ready before the button is pressed. The box is out of the layout and unseen; it opens in place
 *  only when Cloudflare needs a tap (SOLAR-974).
 *  No site key (config.js): draws nothing and the take answers undefined. No token in time,
 *  or Cloudflare's script blocked: the take answers undefined too, and Supabase decides. */
function BotCheck({ hold }) {
  const { useEffect, useRef } = React;
  const box = useRef(null);
  const key = window.TURNSTILE_SITE_KEY;
  useEffect(() => {
    if (!key) { hold.current = null; return; }
    let alive = true, id = null, token = null, waiting = null, off = false, s = null, queue = Promise.resolve();
    const got = (t) => { token = t; if (waiting) { waiting(t); waiting = null; } };
    const shut = () => box.current?.classList.remove('open');
    const form = box.current.closest('form');
    const start = () => {
      if (s || !alive) return;
      form?.removeEventListener('focusin', start);
      form?.removeEventListener('pointerdown', start);
      // Cloudflare's script loads only where a check is shown. No integrity hash: Cloudflare updates it in place.
      s = /** @type {HTMLScriptElement} */ (document.getElementById('cf-turnstile'));
      if (!s) {
        s = document.createElement('script');
        s.id = 'cf-turnstile'; s.src = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit'; s.async = true;
        // Blocked (ad blocker, strict network): marked, so no take waits for it (SOLAR-536)
        s.onerror = () => { s.dataset.failed = '1'; };
        document.head.appendChild(s);
      }
      setup();
    };
    const setup = () => {
      if (!alive || id != null) return;
      if (!window.turnstile?.render) {
        if (s.dataset.failed) { off = true; return got(null); }
        // Still loading, however slow: it draws when it arrives; each take waits its own 10 s.
        s.addEventListener('load', setup, { once: true });
        s.addEventListener('error', () => { off = true; got(null); }, { once: true });
        return;
      }
      // Narrower than Cloudflare's 300px flexible box (a 320px phone): its compact box fits.
      const p = box.current.parentElement, cs = getComputedStyle(p);
      const room = p.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
      id = window.turnstile.render(box.current, {
        sitekey: key, size: room < 300 ? 'compact' : 'flexible', appearance: 'interaction-only',
        // Unseen until Cloudflare needs a tap; gone again once it's tapped (SOLAR-974).
        'before-interactive-callback': () => box.current?.classList.add('open'),
        'after-interactive-callback': shut,
        theme: document.documentElement.getAttribute('data-theme') === 'light' ? 'light' : 'dark',
        callback: got,
        'expired-callback': () => { token = null; },
        // Cloudflare retries by itself; a waiting take keeps waiting until its 10 s are up.
        'error-callback': () => { token = null; shut(); return true; },
        // An untapped box that timed out refreshes itself; it opens again if the new check needs a tap.
        'timeout-callback': shut,
      });
    };
    // A form with no fields to fill (the inbox card's button) is one tap: its check starts at once, so the tap has a token.
    // Otherwise it starts once the page has loaded, so it doesn't slow the first paint.
    if (form?.querySelector('input:not([hidden])') && document.readyState !== 'complete') {
      form.addEventListener('focusin', start); form.addEventListener('pointerdown', start);
      window.addEventListener('load', start, { once: true });
    } else start();
    const take = async () => {
      start();
      // Not ready yet (still checking, or waiting for a tap): give it 10 s. No wait when the script never loaded.
      const t = token || (off ? null : await new Promise((done) => { waiting = done; setTimeout(() => done(null), 10000); }));
      // No token: the request goes without one and Supabase decides. It answers
      // captcha_failed when it requires one, and lets the call through when it doesn't (SOLAR-536).
      if (!t) return undefined;
      token = null;
      shut();
      if (id != null) window.turnstile.reset(id);
      return t;
    };
    // One take at a time: a token works once, so two at once (a toast's link button and a submit) each get their own.
    hold.current = () => (queue = queue.then(take, take));
    return () => {
      alive = false; hold.current = null; if (id != null) window.turnstile.remove(id);
      form?.removeEventListener('focusin', start); form?.removeEventListener('pointerdown', start);
      window.removeEventListener('load', start);
    };
  }, []);
  return key ? <div ref={box} className="bot-check" /> : null;
}

/** The product's mark, shared by every gate screen. */
function AuthBrand({ tag = 'Every day of your solar, in one place.' }) {
  return (
    <div className="auth-brand">
      <span className="sun" />
      <div>
        <div className="auth-brand-name">Prince Solar Hub</div>
        <div className="auth-brand-tag">{tag}</div>
      </div>
    </div>
  );
}

/** Every password box in the app: the input and its show button. type="button" on the eye
 *  matters: inside a form a bare <button> submits, so revealing would sign in half-typed.
 *  `aria` is the input's invalid and describedby. */
/** The signed-out card: a form under the brand, with its title and a line under it (sub). */
function AuthCard({ title, sub, tag, onSubmit, busy, noValidate, children }) {
  return (
    <form className="login-card" onSubmit={onSubmit} noValidate={noValidate} aria-busy={!!busy}>
      <AuthBrand tag={tag} />
      <div className="login-title">{title}</div>
      {sub && <div className="login-sub">{sub}</div>}
      {children}
    </form>
  );
}
// Every password field shows the same dots until something is typed (SOLAR-449).
function PasswordInput({ id, value, onChange, placeholder = '••••••••', autoComplete = 'off', className, aria }) {
  const [show, setShow] = React.useState(false);
  return (
    <div className="pw-box">
      <input id={id} className={className} type={show ? 'text' : 'password'} placeholder={placeholder} value={value}
             autoComplete={autoComplete} onChange={(e) => onChange(e.target.value)} {...aria} />
      <button type="button" className="pw-eye" onClick={() => setShow(v => !v)}
              aria-label={show ? 'Hide password' : 'Show password'} aria-pressed={show}>
        {show ? <EyeOffIcon /> : <EyeIcon />}
      </button>
    </div>
  );
}
/** The sign-in card's: PasswordInput under its label line. */
function PasswordField({ id, label, value, onChange, placeholder, autoComplete, error, hint }) {
  return (
    <div className="auth-field">
      <FieldLabel id={id} label={label} error={error} hint={hint} />
      <PasswordInput id={id} value={value} onChange={onChange} placeholder={placeholder} autoComplete={autoComplete}
                     aria={error ? invalidProps(id, error) : hint ? { 'aria-describedby': `${id}-hint` } : {}} />
    </div>
  );
}

/** A form's field errors: field id → its message, every problem at once, each on its own field.
 *  flag(problems) shows them and focuses the first; edited(...ids) clears only those fields'. */
function useFieldErrors() {
  const [bad, setBad] = React.useState({});
  // Focus the first bad field after React commits, so it already reads as invalid. Blur first:
  // re-focusing a field that already has focus is silent to a screen reader.
  const flag = (problems) => {
    setBad(problems);
    setTimeout(() => { const el = document.getElementById(Object.keys(problems)[0]); el?.blur(); el?.focus(); });
  };
  const edited = (...ids) => setBad(b => {
    if (!ids.some(id => b[id])) return b;
    const next = { ...b };
    ids.forEach(id => delete next[id]);
    return next;
  });
  return { bad, setBad, flag, edited };
}

/** Marks a field invalid and ties it to its message (`describedBy` defaults to the label-line one). */
const invalidProps = (id, error, describedBy = `${id}-err`) =>
  error ? { 'aria-invalid': true, 'aria-describedby': describedBy } : {};

/** The label, with the field's error (or, when there is none, a standing hint) on the same
 *  line, so neither ever grows the card. */
const FieldLabel = ({ id, label, error, hint }) => (
  <div className="auth-label-row">
    <label htmlFor={id}>{label}</label>
    {error ? <span id={`${id}-err`} className="field-err">{error}</span>
           : hint && <span id={`${id}-hint`} className="field-hint">{hint}</span>}
  </div>
);

/** Supabase's own error text is written for developers; say it in the household's words.
 *  Returns the message, and the field it belongs to or a follow-up action when there is one. */
function explain(ex) {
  const code = ex?.code;
  if (code === 'invalid_credentials') return { text: 'Check your email and password.' };
  if (code === 'email_not_confirmed') return { text: 'Confirm your email first.', action: 'resend' };
  if (code === 'user_already_exists' || code === 'email_exists') return { text: 'That email already has an account.' };
  if (code === 'weak_password') {
    const reasons = ex.reasons || [];
    if (reasons.includes('pwned')) return { text: 'That password was in a data leak. Choose another.' };
    return { field: 'auth-password', text: reasons.includes('characters') ? 'Mix letters, numbers and symbols' : 'Choose a longer password' };
  }
  if (code === 'same_password') return { field: 'auth-password', text: 'That’s your current password' };
  if (code === 'email_address_invalid') return { field: 'auth-email', text: 'Use a different email' };
  if (code === 'signup_disabled') return { text: 'New accounts are closed right now.' };
  if (code === 'captcha_failed') return { text: 'The security check didn’t finish. Try again.' };
  if (code === 'over_email_send_rate_limit') return { text: 'Too many emails sent. Try again in a few minutes.' };
  if (code === 'over_request_rate_limit' || ex?.status === 429) return { text: 'Too many tries. Try again in a minute.' };
  if (ex?.name === 'AuthRetryableFetchError' || ex instanceof TypeError) return { text: 'Can’t reach Prince Solar Hub. Check your connection.' };
  // A 5xx here is often a sign-in email that failed to send (Infobip, SOLAR-469).
  window.reportServerError?.('auth', ex, ex?.status);
  // Never the server's own words (SOLAR-163).
  return { text: 'Something went wrong. Try again.' };
}

/** A problem that isn't about one field: a red toast at the foot of the screen (SOLAR-163).
 *  `action` is a follow-up link in the toast, e.g. { label: 'Sign in', onClick }. */
const sayError = (text, action) => toast?.(text, { error: true, action });

// Supabase refuses a second email to one address within 60 s.
const RESEND_WAIT = 60;

/** After sign-up (kind 'signup') or a reset request (kind 'reset'), until the emailed link
 *  is tapped. One screen for both (SOLAR-163). Resend waits out the 60 s, so one tap sends
 *  one email; it is green once it can be used. */
function InboxCard({ kind, email, onBack, onSignIn }) {
  const { useState, useEffect } = React;
  const [wait, setWait] = useState(RESEND_WAIT);
  const [busy, setBusy] = useState(false);
  const bot = React.useRef(null);
  useEffect(() => {
    if (wait <= 0) return;
    const t = setTimeout(() => setWait(w => w - 1), 1000);
    return () => clearTimeout(t);
  }, [wait]);
  const resend = async (e) => {
    e.preventDefault();
    if (busy || wait > 0) return;
    setBusy(true);
    const { error } = await (async () => {
      const captchaToken = await bot.current?.();
      return kind === 'reset'
        ? sb.auth.resetPasswordForEmail(email, { redirectTo: RESET_URL, captchaToken })
        : sb.auth.resend({ type: 'signup', email, options: { emailRedirectTo: SITE_URL, captchaToken } });
    })().catch(e => ({ error: e }));
    setBusy(false);
    if (error) sayError(explain(error).text);
    else { window.track('email_resend_done', { kind }); toast?.('Email sent again.'); setWait(RESEND_WAIT); }
  };
  return (
    <AuthCard title={kind === 'reset' ? 'Check your inbox' : 'Check your email'}
      sub={<>We sent a link to <b>{email}</b>. {kind === 'reset' ? 'Tap it to carry on.' : 'Open the link to continue.'}</>} onSubmit={resend} busy={busy}>
      <BotCheck hold={bot} />
      <button type="submit" className="auth-resend" disabled={busy || wait > 0} aria-busy={busy}>
        {busy ? 'Sending…' : wait > 0 ? `Resend in ${wait}s` : 'Resend email'}
      </button>
      <div className="login-links">
        <button type="button" className="login-link quiet" onClick={onBack}>Wrong email?</button>
        {kind === 'reset'
          ? <button type="button" className="login-link quiet" onClick={onSignIn}>Back to sign in</button>
          : <span>Already confirmed? <button type="button" className="login-link" onClick={onSignIn}>Sign in</button></span>}
      </div>
    </AuthCard>
  );
}

// link: a sign-up link that works (plan-link.jsx); what it gives is said over the form.
function AuthScreen({ initialMode = 'signin', onRecovered, link = null }) {
  const { useState, useEffect } = React;
  const [mode, setMode] = useState(initialMode);
  // Kept: pendingLink is cleared at the tap, and the busy label still needs the kind.
  const [linkType] = useState(pendingLink?.type);
  useEffect(() => { window.track('screen_viewed', { stage: 'sign_in', screen: mode }); }, [mode]);
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [password2, setPassword2] = useState('');
  // false, or the button that is waiting ('form' or 'google'); only that one says so.
  const [busy, setBusy] = useState(false);
  // Where the link went and why ('signup' or 'reset'), for Check your inbox.
  const [sent, setSent] = useState(null);
  const bot = React.useRef(null);
  // Signed out, the app frame (and its toast) isn't mounted, so each screen mounts it (SOLAR-163).
  const toastHost = SaveToast ? <SaveToast /> : null;
  const showError = (error) => {
    const e = explain(error);
    if (e.field) flag({ [e.field]: e.text });
    else if (e.action === 'resend') sayError(e.text, { label: 'Send a new link', onClick: () => resend(email.trim()).catch(showError) });
    else sayError(e.text);
  };
  // A new confirmation link, from the expired-link card or the not-confirmed toast (SOLAR-196).
  // Supabase answers the same for unknown and already-confirmed emails, so this always moves on.
  const resend = async (addr) => {
    const captchaToken = await bot.current?.();
    const { error } = await sb.auth.resend({ type: 'signup', email: addr, options: { emailRedirectTo: SITE_URL, captchaToken } });
    if (error) throw error;
    window.track('email_resend_done', { kind: 'signup', from: 'expired_link' });
    setSent({ to: addr, kind: 'signup', from: mode }); go('inbox');
  };

  // A stale email link (confirm, reset) lands here signed out with the reason in the URL.
  // The back button restores the page from cache with `busy` still set, so clear it.
  React.useEffect(() => {
    const params = new URLSearchParams(linkHash || location.search);
    linkHash = '';
    if (params.get('error_description')) {
      // The link carries no email, so the expired card asks for it (SOLAR-196). An expired
      // reset link goes to Forgot password, which already asks for one (SOLAR-198).
      if (params.get('error_code') !== 'otp_expired') sayError('Sign-in didn’t finish. Try again.');
      else if (new URLSearchParams(location.search).get('link') === 'reset') { go('forgot'); sayError('That link has expired.'); }
      else go('expired');
      history.replaceState(null, '', location.pathname);
    }
    const onShow = (e) => { if (e.persisted) setBusy(false); };
    window.addEventListener('pageshow', onShow);
    return () => window.removeEventListener('pageshow', onShow);
  }, []);

  const { bad, setBad, flag, edited } = useFieldErrors();

  const go = (m) => { setMode(m); setBad({}); setPassword(''); setPassword2(''); };

  // Replaces the browser's own bubbles (noValidate), which named one field in a popup.
  const check = () => {
    const newPw = mode === 'signup' || mode === 'recovery';
    const out = {};
    if (mode !== 'recovery') {
      if (!email.trim()) out['auth-email'] = 'Enter your email';
      else if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim())) out['auth-email'] = 'Enter a valid email';
    }
    if (mode !== 'forgot' && mode !== 'expired') {
      if (!password) out['auth-password'] = mode === 'signin' ? 'Enter your password' : 'Choose a password';
      // Matches the minimum set in Supabase (Auth → Email) and supabase/config.toml.
      else if (newPw && password.length < 8) out['auth-password'] = 'Use at least 8 characters';
    }
    if (mode === 'recovery') {
      if (!password2) out['auth-password2'] = 'Confirm your password';
      else if (password !== password2) out['auth-password2'] = 'Passwords don’t match';
    }
    return out;
  };


  // The tap on a confirm or reset link's page. A recovery link fires PASSWORD_RECOVERY,
  // which opens Choose a new password; a sign-up link signs in.
  const useLink = async () => {
    // Cleared first: the sign-in event re-renders AuthGate before verifyOtp returns.
    const link = pendingLink;
    pendingLink = null;
    setBusy('form');
    const { error } = await sb.auth.verifyOtp(link).catch(e => ({ error: e }));
    if (!error) return window.track('email_link_done', { kind: link.type });
    setBusy(false);
    // not spent (offline, busy server): put it back so the button works again
    if (error.code !== 'otp_expired') { pendingLink = link; return showError(error); }
    if (link.type === 'recovery') { go('forgot'); sayError('That link has expired.'); }
    else go('expired');
  };

  const submit = async (e) => {
    e.preventDefault();
    if (mode === 'link') return useLink();
    const problems = check();
    if (Object.keys(problems).length) return flag(problems);
    const addr = email.trim();
    setBusy('form'); setBad({});
    try {
      // recovery has no check: updateUser needs none
      const captchaToken = mode === 'expired' ? undefined : await bot.current?.();
      if (mode === 'signin') {
        const { error } = await sb.auth.signInWithPassword({ email: addr, password, options: { captchaToken } });
        if (error) throw error;
        window.track('sign_in_done', { method: 'password' });
      } else if (mode === 'signup') {
        // the email may be opened on another device: it carries the link, sealed to this address (SOLAR-768)
        const seal = planToken() ? await sealPlanLink(planToken(), addr) : null;
        if (planToken() && !seal) return location.reload();      // it ended meanwhile: its screen says so
        markLinkEmail(seal);
        const { data, error } = await sb.auth.signUp({ email: addr, password, options: { emailRedirectTo: SITE_URL, captchaToken,
          ...(seal ? { data: { plan_link: seal } } : {}) } });
        if (error) throw error;
        // An email that already has an account gets a fake user with no identities and no
        // email, so the inbox card would wait for nothing (SOLAR-266).
        if (data.user?.identities?.length === 0) throw { code: 'user_already_exists' };
        // With email confirmation on, signUp returns a user but no session.
        if (!data.session) { setSent({ to: addr, kind: 'signup', from: mode }); go('inbox'); }
      } else if (mode === 'forgot') {
        const { error } = await sb.auth.resetPasswordForEmail(addr, { redirectTo: RESET_URL, captchaToken });
        if (error) throw error;
        window.track('password_reset_sent_done');
        setSent({ to: addr, kind: 'reset', from: mode }); go('inbox');
      } else if (mode === 'expired') {
        await resend(addr);
      } else if (mode === 'recovery') {
        const { error } = await sb.auth.updateUser({ password });
        if (error) throw error;
        window.track('password_reset_done');
        onRecovered && onRecovered();
      }
    } catch (ex) {
      showError(ex);
    } finally {
      setBusy(false);
    }
  };

  const copy = {
    signin:   { h: 'Sign in',               p: null,                                                   cta: 'Sign in',         busy: 'Signing in…' },
    // when the free week starts and that it needs no card (SOLAR-979); a plan link says its own
    signup:   { h: 'Create your account',   p: link ? null : '7 days free from when you add your plant. No card needed.', cta: 'Create account', busy: 'Creating account…' },
    forgot:   { h: 'Reset your password',   p: 'We’ll email you a link to choose a new one.',          cta: 'Send reset link', busy: 'Sending…' },
    recovery: { h: 'Choose a new password', p: 'Set a new password to continue.',                      cta: 'Save password',   busy: 'Saving…' },
    link:     linkType === 'recovery'
              ? { h: 'Reset your password', p: null, cta: 'Continue', busy: 'Opening…' }
              : { h: 'Confirm your email',  p: null, cta: 'Confirm email', busy: 'Confirming…' },
    expired:  { h: 'That link has expired', p: 'Links last 24 hours. Enter your email and we’ll send a new one.', cta: 'Send a new link', busy: 'Sending…' },
  }[mode];

  if (mode === 'inbox') {
    return (
      <div className="login-wrap">
        <InboxCard kind={sent.kind} email={sent.to} onBack={() => go(sent.from)} onSignIn={() => go('signin')} />
        {toastHost}
      </div>
    );
  }

  // Stays mounted while signing in (only hidden), so Google's button isn't drawn twice.
  const googleButton = (<>
    {busy === 'google' && <div className="auth-wait"><span className="auth-spin" aria-hidden="true" />Signing in with Google…</div>}
    <div hidden={busy === 'google'}>
      <GoogleSignIn
        onStart={() => { setBusy('google'); setBad({}); }}
        onDone={(error) => { if (error) { showError(error); setBusy(false); } }} />
    </div>
  </>);

  return (
    <div className="login-wrap">
      <AuthCard title={copy.h} sub={copy.p} tag={mode === 'signup' ? 'Create your account, then connect your SunSynk system.' : undefined} onSubmit={submit} noValidate busy={busy}>{/* reuse-check: allow: owner-approved wording (SOLAR-997) */}
        {/* Google first on sign-in and sign-up (SOLAR-118): one tap, and no confirmation
            email to wait for. */}
        {link && (mode === 'signup' || mode === 'signin') && <PlanGift link={link} />}
        {(mode === 'signin' || mode === 'signup') && (<>
          {googleButton}
          <div className="login-or"><span>or with email</span></div>
        </>)}

        {mode !== 'recovery' && mode !== 'link' && (
          <div className="auth-field">
            <FieldLabel id="auth-email" label="Email" error={bad['auth-email']} />
            <input id="auth-email" type="email" placeholder="you@example.com" value={email} autoComplete="username"
                   onChange={(e) => { setEmail(e.target.value); edited('auth-email'); }}
                   {...invalidProps('auth-email', bad['auth-email'])} />
          </div>
        )}
        {mode !== 'forgot' && mode !== 'expired' && mode !== 'link' && (
          <PasswordField id="auth-password" label={mode === 'recovery' ? 'New password' : 'Password'}
                         value={password} error={bad['auth-password']}
                         onChange={(v) => { setPassword(v); edited('auth-password', 'auth-password2'); }}
                         hint={mode === 'signin' ? null : '8+ characters'}
                         autoComplete={mode === 'signin' ? 'current-password' : 'new-password'} />
        )}
        {mode === 'recovery' && (
          <PasswordField id="auth-password2" label="Confirm password" value={password2}
                         error={bad['auth-password2']}
                         onChange={(v) => { setPassword2(v); edited('auth-password2'); }}
                         autoComplete="new-password" />
        )}

        {mode !== 'recovery' && mode !== 'link' && <BotCheck hold={bot} />}
        <button type="submit" disabled={!!busy} aria-busy={busy === 'form'}>{busy === 'form' ? copy.busy : copy.cta}</button>
        {/* covers Google above too (SOLAR-91); on sign-in, Google can create an account */}
        {(mode === 'signin' || mode === 'signup') && <div className="login-fine">By continuing, you agree to
          the <a href="terms.html" target="_blank" rel="noopener">Terms</a> and <a href="privacy.html" target="_blank" rel="noopener">Privacy Policy</a>.</div>}

        {/* Grey links that go back on the left, the way forward in green on the right. */}
        {mode !== 'link' && <div className="login-links">
          {mode === 'signin' && (<>
            <button type="button" className="login-link quiet" onClick={() => go('forgot')}>Forgot password?</button>
            <button type="button" className="login-link" onClick={() => go('signup')}>Create an account</button>
          </>)}
          {mode === 'signup' && (
            <span>Already have an account? <button type="button" className="login-link" onClick={() => go('signin')}>Sign in</button></span>
          )}
          {mode === 'forgot' && (
            <button type="button" className="login-link quiet" onClick={() => go('signin')}>Back to sign in</button>
          )}
          {mode === 'expired' && (
            <span>Already confirmed? <button type="button" className="login-link" onClick={() => go('signin')}>Sign in</button></span>
          )}
          {mode === 'recovery' && (
            <SignOutButton className="login-link quiet" busyText="Cancelling…">Cancel</SignOutButton>
          )}
        </div>}
      </AuthCard>
      {toastHost}
    </div>
  );
}

/** Renders children only when signed in and not mid-password-reset. */
export function AuthGate({ children, fallback = null }) {
  const { loading, session, recovering, doneRecovering } = useSession();
  // a sign-up link opened signed out is read first (SOLAR-768)
  const [reset] = React.useState(resetAsked);         // the reset link's visit stays on its form
  const [plain, setPlain] = React.useState(null);   // put aside: the plain sign-in or sign-up
  const asked = !loading && !session && !recovering && !pendingLink && !plain && !reset && !!planToken();
  const plan = usePlanLink(asked);
  // A stored session will almost always come back signed in, so show the dashboard's
  // shape; with none, the sign-in screen is a moment away and a skeleton would mislead.
  if (loading) { try { return localStorage.getItem('synsynk.auth') ? fallback : null; } catch { return null; } }
  // Keyed apart: the two sit in one spot, so React would otherwise keep the recovery
  // card's mode (and its busy Cancel) after Cancel signs out.
  if (recovering) return <AuthScreen key="recovery" initialMode="recovery" onRecovered={doneRecovering} />;
  // ?signup (the showcase's Try it free and plan buttons) opens Create an account
  // A confirm or reset link shows its button even over another signed-in account (SOLAR-586).
  if (asked) {
    if (plan.loading) return <div className="login-wrap" />;
    if (plan.link && plan.link.status !== 'open') return <DeadPlanLink status={plan.link.status} onSignIn={() => setPlain('signin')} onSignUp={() => setPlain('signup')} />;
    return <AuthScreen key="link" initialMode="signup" link={plan.link} />;
  }
  if (!session || pendingLink) return <AuthScreen key={plain || 'signin'} initialMode={pendingLink ? 'link' : plain || (takeResetAsk() ? 'forgot' : new URLSearchParams(location.search).has('signup') ? 'signup' : 'signin')} />;
  return <PlanLinkGate key={session.user.id} user={session.user} fallback={fallback}>
    {typeof children === 'function' ? children(session.user.id) : children}
  </PlanLinkGate>;
};

// Signs out this device only: the wall tablet stays signed in when a phone signs out.
// supabase-js clears the session here even when the server call fails (offline, a 5xx):
// storage, then SIGNED_OUT to every tab. Not when the sign-in has expired and can't be renewed
// (offline, a 5xx, the 5 s renewal cut-off): it gives up before clearing anything. Then the
// stored session is dropped and it is asked again; with nothing stored it ends the session. SIGNED_OUT is what turns
// AuthGate to the sign-in screen, so nothing after this should reload the page: a reload
// blanks it and draws sign-in a second time (SOLAR-98).
async function signOutHere() {
  // pop-ups stop on this browser with the session (SOLAR-244)
  await pushTurnOff?.('sign_out').catch(() => {});
  window.track('sign_out_done');
  const { error } = await sb.auth.signOut({ scope: 'local' }).catch((e) => ({ error: e }));
  if (error) {
    try { localStorage.removeItem(SESSION_KEY); } catch { /* storage blocked: nothing stored */ }
    await sb.auth.signOut({ scope: 'local' }).catch(() => {});
  }
}

// A tab moves to sign-in only when SIGNED_OUT reaches it. A tab asleep when another tab
// signed out or deleted the account can miss it, and a second device is never sent one:
// both stayed on the app (SOLAR-520). So when a tab comes back on screen, and when a
// request fails (must() in data.jsx), look: no stored session means another tab ended it,
// so tell this tab only; an account that is gone ends the session for this browser.
// A failed lookup (no connection) changes nothing.
let signedIn = false, checking = null;
sb.auth.onAuthStateChange((event, session) => { signedIn = !!session; });
function checkSession() {
  if (!signedIn || checking) return checking;
  checking = (async () => {
    const { data, error } = await sb.auth.getSession();
    if (error) return;
    // signOut with no stored session sends this tab SIGNED_OUT; with one, it clears it even
    // when the server refuses the gone user
    if (!data.session) { if (signedIn) await sb.auth.signOut({ scope: 'local' }); }
    else if ((await sb.auth.getUser()).error?.code === 'user_not_found' && signedIn) await sb.auth.signOut({ scope: 'local' });
  })().catch(() => {}).finally(() => { checking = null; });
  return checking;
}
document.addEventListener('visibilitychange', () => { if (!document.hidden) checkSession(); }); // reuse-check: allow (the session, not readings)

// That still waits on a server round trip before the screen changes, so the button says
// it is working. It is never reset: the session ends either way, and that unmounts it.
function SignOutButton({ className, children = 'Sign out', busyText = 'Signing out…' }) {
  const [busy, setBusy] = React.useState(false);
  const click = async () => { setBusy(true); await signOutHere(); };
  return <BusyButton className={className} onClick={click} busy={busy} busyText={busyText}>{children}</BusyButton>;
}
// Shared with the Connect screen so it looks like the same product.
export { EyeIcon, EyeOffIcon, AuthBrand, AuthCard, BotCheck, PasswordInput, PasswordField, FieldLabel, useFieldErrors, invalidProps, SignOutButton, signOutHere, checkSession, explain as explainAuthError };
