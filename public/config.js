// Deployment config. Plain JS (not JSX) so it loads before anything else and is
// trivial to swap per environment.
//
// The publishable key is PUBLIC by design — it ships inside this bundle and anyone
// can read it. It grants nothing on its own: every table is RLS-protected and every
// api_* function is granted to `authenticated` only, so a signed-in session is
// required to read anything. SunSynk credentials live in Edge Function secrets and
// never reach the browser.
// Shown in Settings -> About. Bumped on every deploy; semver, so patch for fixes,
// minor for features, major for a rewrite. Lives here rather than in the JSX so it sits
// with the other deploy-time config and loads before anything renders.
window.APP_VERSION = 'v0.78.138';
// Shown in Settings → About and on error screens.
window.SUPPORT_EMAIL = 'hello@princesolarhub.co.za';
// Google sign-in client (Google Cloud project prince-solar, "Supabase web"). Public by design.
window.GOOGLE_CLIENT_ID = '357189209576-890oqvan5eeuc2vash5ralv04k0m0pa2.apps.googleusercontent.com';
// Pop-up alerts (SOLAR-244): the VAPID public key. Public by design; its private half is
// the VAPID_KEYS secret on the notify function.
window.VAPID_PUBLIC = 'BJV8XqKj_ZTALuCxzfsKRYSvHZFnauOhVdKzs1njlexSoV8eabU5lgvt6VyL6l_Quoa9QbO3IEnKaKEvQP0aocg';

// Bot check on sign-in, sign-up and reset (SOLAR-533): the Cloudflare Turnstile site key.
// Public by design; its secret half is in Supabase (Authentication > Bot and Abuse Protection).
// Empty: no check is shown and no token is sent. Local runs use Cloudflare's always-pass test key.
window.TURNSTILE_SITE_KEY = /^(localhost|127\.0\.0\.1|)$/.test(location.hostname) ? '1x00000000000000000000AA'
  : location.hostname === 'app.princesolarhub.co.za' ? '0x4AAAAAAF-QtcA91pYqz9Sp' : '';

window.SUNSYNK_CONFIG = (function () {
  var local = {
    url: 'http://127.0.0.1:55321',
    // shared local-dev default printed by `supabase start` — not a secret
    key: 'sb_publishable_ACJWlzQHlZjBrEguHvfOxg_3BJgxAaH',
  };
  var prod = {
    url: 'https://pmakzojwhouamawgszrc.supabase.co',
    key: 'sb_publishable_PTYy9-EiqSFUVaFMLlCMnQ_DejfmixB',
  };
  var host = location.hostname;
  var isLocal = host === 'localhost' || host === '127.0.0.1' || host === '';
  return isLocal ? local : prod;
})();

// Usage events and crash reports go to PostHog, EU cloud (SOLAR-85). The project key is
// public by design, like the publishable key above. Nothing is kept in the browser
// (memory persistence: no cookie, so no banner); a signed-in user is known by their
// Supabase user id only. No screen recording, no click capture: only the named events
// sent through window.track, and errors. Empty key: nothing is sent.
window.POSTHOG_KEY = 'phc_nSjRSg8gz7TMY2vis42JcKchyia6FpwYJqFrV5CKSu3v';
// PostHog's script loads after the page shows (SOLAR-858): it no longer holds up the first
// paint. The page names it in config.js's data-posthog, so the build can rename it after its
// content. Until it has loaded, events, sign-ins and errors wait here, in order.
var POSTHOG_SRC = null;
try { POSTHOG_SRC = document.currentScript.dataset.posthog; } catch (e) {}
(function () {
  var ph = null, pending = [];
  // Local runs (localhost, 127.0.0.1) send nothing: their test users are not customers (SOLAR-268).
  var local = /^(localhost|127\.0\.0\.1|)$/.test(location.hostname);
  var on = !!(window.POSTHOG_KEY && (POSTHOG_SRC || window.posthog)) && !local;
  // fn(posthog) now, or once PostHog has loaded, after everything sent before it.
  var send = function (fn) {
    if (!on) return;
    if (ph) { try { fn(ph); } catch (e) {} } else pending.push(fn);
  };
  // Memory persistence mints a new anonymous id each load; start a signed-in user on
  // their user id (from the saved Supabase session) so identify doesn't merge a new id
  // onto them every visit.
  var uid = null;
  // An address keeps its host and path only: a query or #hash can hold a payment reference,
  // a plant id or a sign-in token (SOLAR-533).
  var bare = function (u) { return typeof u === 'string' && /^https?:\/\//i.test(u) ? u.split(/[?#]/)[0] : u; };
  var scrub = function (s) {
    return String(s || '').replace(/[^\s"'<>@]+@[^\s"'<>@]+\.[a-z]{2,}/gi, '[email]')
      .replace(/(https?:\/\/[^\s"'<>?#]+)[?#][^\s"'<>]*/gi, '$1');
  };
  // Database and server error text: quoted values, bracketed values and long numbers out, 80 characters.
  var mask = function (s) { return scrub(s).replace(/"[^"]*"|'[^']*'|\([^)]*\)/g, '…').replace(/\d{4,}/g, '#').slice(0, 80); };
  try { uid = JSON.parse(localStorage.getItem('synsynk.auth')).user.id; } catch (e) {}
  // Where a new owner came from (SOLAR-861). The website keeps the first page of the visit,
  // the site that sent them (host only) and the link's utm_* tags for the open tab, with an
  // anonymous id of its own, and welcome-track.js adds them to every link into the app. The
  // app keeps them once, signed out, until the first payment; sign_up_done and plan_start_done
  // carry them. Both start PostHog on that id, so signing up joins the visit to the user.
  var SOURCE = 'synsynk.source', TAGS = ['utm_source', 'utm_medium', 'utm_campaign', 'utm_content', 'utm_term'];
  var CARRY = TAGS.concat(['land', 'ref', 'aid']);
  // The app is the page with #root (config.js runs after it is parsed); any other page is the website.
  var app = false, source = null;
  // The app reads the store each time: another tab may have claimed or dropped it since.
  var readSource = function () { try { return JSON.parse((app ? localStorage : sessionStorage).getItem(SOURCE) || 'null'); } catch (e) { return null; } };
  var saveSource = function (s) { try { if (s) localStorage.setItem(SOURCE, JSON.stringify(s)); else localStorage.removeItem(SOURCE); } catch (e) {} };
  var myId = function () { try { return JSON.parse(localStorage.getItem('synsynk.auth')).user.id; } catch (e) { return null; } };
  try {
    app = !!document.getElementById('root');
    var q = new URLSearchParams(location.search), got = {};
    // The website takes only the tags from its address. Never an email address (a mailer can
    // put one in a tag); the id only in its own shape.
    (app ? CARRY : TAGS).forEach(function (k) {
      var v = q.get(k);
      if (v && v.indexOf('@') < 0 && (k !== 'aid' || /^[0-9a-f-]{36}$/.test(v))) got[k] = v.slice(0, 100);
    });
    source = readSource();
    if (!source && !app) {
      var from = document.referrer ? new URL(document.referrer).hostname : '';
      source = Object.assign(got, { land: location.pathname, aid: crypto.randomUUID() },
        from && !/(^|\.)princesolarhub\.co(m|\.za)$/.test(from) ? { ref: from } : {});
      sessionStorage.setItem(SOURCE, JSON.stringify(source));
    } else if (app && !uid && Object.keys(got).length) saveSource(source = got);   // signed out: the newest arrival wins
    if (app && CARRY.some(function (k) { return q.has(k); })) {   // read: the address drops them, so a copied link doesn't carry them on
      var u = new URL(location.href);
      CARRY.forEach(function (k) { u.searchParams.delete(k); });
      history.replaceState(history.state, '', u.pathname + u.search + u.hash);
    }
  } catch (e) {}
  window.siteSource = function () { return source; };
  // Read now: identifyUser takes aid out of the store, maybe before PostHog has loaded.
  var bootAid = source && source.aid;
  // The props sign_up_done and plan_start_done carry, and sign-up sets once on the person.
  // Sign-up (claim = the new user id) makes the source that user's; a payment gets it only
  // for that same user, so a second account on this browser never takes the first one's.
  window.signupSource = function (claim) {
    var s = app && readSource(), who = claim || myId();
    if (!s || !who || (s.user ? s.user !== who : !claim)) return {};
    if (claim && !s.user) { s.user = claim; saveSource(s); }
    var o = { landing_page: s.land || null, referrer_domain: s.ref || null }, first = {};
    TAGS.forEach(function (k) { o[k] = s[k] || null; });
    for (var k in o) first['first_' + k] = o[k];
    return Object.assign(o, { $set_once: first });
  };
  // After the first payment: drops this user's source. unclaimed: after a sign-in that wasn't
  // a sign-up, drops a source nobody claimed, so the next new account can't take it.
  window.dropSignupSource = function (unclaimed) {
    var s = app && readSource();
    if (s && (unclaimed ? !s.user : s.user === myId())) saveSource(null);
  };
  var start = function () {
    var p = window.posthog;
    if (ph || !p || !p.init) return;
    p.init(window.POSTHOG_KEY, {
      bootstrap: uid ? { distinctID: uid, isIdentifiedID: true } : bootAid ? { distinctID: bootAid } : {},
      api_host: 'https://eu.i.posthog.com',
      persistence: 'memory',
      autocapture: false, rageclick: false, capture_pageview: false, capture_pageleave: false,
      capture_heatmaps: false, capture_dead_clicks: false, capture_performance: false,
      disable_session_recording: true, disable_surveys: true, disable_web_experiments: true,
      advanced_disable_flags: true, disable_external_dependency_loading: true,
      // Before anything leaves the browser: every address loses its query and #hash (SOLAR-533),
      // and an email in an error message is masked (SOLAR-423).
      before_send: function (ev) {
        try {
          var p = ev.properties || {};
          // an email anywhere in a text value is masked too: PostHog copies utm_* from the address (SOLAR-861)
          [p, p.$set, p.$set_once, ev.$set, ev.$set_once].forEach(function (o) { for (var k in o) if (typeof o[k] === 'string') o[k] = scrub(bare(o[k])); });
          if (ev.event === '$exception') p.$exception_list.forEach(function (x) { x.value = scrub(x.value); });
        } catch (e) {}
        return ev;
      },
    });
    // The project is shared with the phone apps: filter on app = prince-solar-hub, split by
    // platform (web, ios, android, edge). app_version is the release on events and errors
    // alike. ANALYTICS.md has the full list (SOLAR-423).
    p.register({ app: 'prince-solar-hub', platform: 'web', app_version: window.APP_VERSION });
    ph = p;
    pending.splice(0).forEach(function (fn) { try { fn(p); } catch (e) {} });
  };
  // a page that still loads the script itself, before config.js (a queued stub, an array, is not PostHog)
  if (on && window.posthog && !Array.isArray(window.posthog)) start();
  else if (on) {
    var load = function () {
      var el = document.createElement('script');
      el.src = POSTHOG_SRC; el.async = true; el.onload = start;
      // blocked (ad blocker) or offline: nothing will send, so nothing more waits
      el.onerror = function () { on = false; pending = []; };
      document.head.appendChild(el);
    };
    if (document.readyState === 'complete') setTimeout(load);
    else window.addEventListener('load', function () { setTimeout(load); });
  }
  window.track = function (name, props) {
    try {
      var all = Object.assign({ plant_id: window.CURRENT_PLANT ?? null }, props);
      send(function (p) { p.capture(name, all); });
    } catch (e) {}
  };
  window.identifyUser = function (id) {
    // that anonymous id now belongs to this user: a later visitor on this device gets a new one
    var s = id && app && readSource();
    if (s && s.aid) { delete s.aid; saveSource(s); }
    send(function (p) { if (!id) p.reset(); else if (id !== p.get_distinct_id()) p.identify(id); });
  };
  // A crash in someone's browser is otherwise invisible. Each message once per page
  // load, at most 20, so a render loop can't flood the project. Returns the PostHog event
  // id, and keeps the last one in window.lastErrorId for error_toast_shown (SOLAR-588).
  var seen = {}, count = 0;
  var report = function (err, props) {
    try {
      var key = String((err && err.message) || err).slice(0, 200);
      if (!on) return null;
      if (seen[key] || count >= 20) {
        var old = typeof seen[key] === 'string' ? seen[key] : null;
        if (old) window.lastErrorId = { id: old, at: Date.now() };
        return old;
      }
      count++;
      // No code location (a thrown string, "Script error." from another site's script, an
      // Error with no stack): PostHog would group them all under one old issue, so a new one
      // sends no "new error" email. Group these by their message instead (SOLAR-472).
      var stackless = !(err instanceof Error) || !/:\d+:\d+/.test(err.stack || '');
      var ex = err instanceof Error ? err : new Error(key);
      var all = Object.assign({ page: location.pathname },
        stackless ? { $exception_fingerprint: 'message:' + scrub(key).slice(0, 120) } : {}, props);
      // Before PostHog has loaded the report waits and has no event id yet; a repeat after it
      // has gone gets the id.
      var r = ph ? ph.captureException(ex, all) : (send(function (p) {
        var later = p.captureException(ex, all);
        if (later && later.uuid) { seen[key] = later.uuid; window.lastErrorId = { id: later.uuid, at: Date.now() }; }
      }), null);
      seen[key] = (r && r.uuid) || true;
      if (r && r.uuid) window.lastErrorId = { id: r.uuid, at: Date.now() };
      return (r && r.uuid) || null;
    } catch (e) { return null; }
  };
  // Code run in the page from outside (the console, a test tool, an extension): every frame of
  // its stack is "<anonymous>" or another site's script, none ours. Not our fault (SOLAR-741).
  // Chrome's stack starts with "Name: message", which can hold anything: cut it. A frame is ours
  // when its line names this site anywhere (Firefox: "@https://host/build/app.js line 5 > eval:1:8").
  var notOurs = function (err) {
    try {
      var s = String(err.stack || ''), head = String(err);
      if (s.indexOf(head) === 0) s = s.slice(head.length);
      var frames = s.split('\n').filter(function (l) { return /:\d+:\d+\)?\s*$/.test(l); });
      return frames.length > 0 && !frames.some(function (l) { return l.indexOf(location.origin + '/') >= 0; });
    } catch (e) { return false; }
  };
  var reportPage = function (err, props) { return notOurs(err) ? null : report(err, props); };
  window.addEventListener('error', function (e) { reportPage(e.error || e.message); });
  window.addEventListener('unhandledrejection', function (e) { reportPage(e.reason); });
  window.reportClientError = reportPage;
  // A Supabase call the server or database failed (SOLAR-472): a 5xx, or a Postgres error
  // that isn't a deliberate refusal (22: bad value such as 22023, 23: constraint, 28 and
  // 42501: not allowed, P0: raised by our own code). Not sent: offline (status 0) and other
  // 4xx. 42501 is sent when Postgres itself says "permission denied ..." to a signed-in user
  // (403): a table or function right is missing, which is our mistake, not a refusal. Signed
  // out (401, a session that ended) it is expected and stays unsent (SOLAR-536).
  // Each RPC and code is its own issue; at most 5 per page load.
  var serverErrors = 0;
  window.reportServerError = function (name, error, status) {
    var code = String((error && error.code) || '');
    var dbFault = /^[0-9A-Z]{5}$/.test(code) && !/^(22|23|28|P0)|^42501$/.test(code)
      || code === '42501' && status !== 401 && /^permission denied/.test((error && error.message) || '');
    if (!(status >= 500 || dbFault || code === 'PGRST202') || serverErrors >= 5) return null;
    serverErrors++;
    return report(new Error(name + ': ' + (code || status) + ' ' + mask(error && error.message)), {
      $exception_fingerprint: 'rpc:' + name + ':' + (code || status), rpc: name, code: code || null, status: status || null,
    });
  };
})();
