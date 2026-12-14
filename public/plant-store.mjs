// The screens' data (SOLAR-707): one clock for the page and one store for the plant on screen.
// Every ask (the minute, coming back, going online, a plant switch, a page that needs a period,
// the Refresh button) goes through request(). Asks inside MERGE_MS merge into one update, and an
// ask made while one is running waits for it and goes next. An update commits all its answers
// in one change, so a figure worked out from several of them moves once (SOLAR-694); only a
// plant with nothing on screen yet shows its figures before the rest land (SOLAR-722).
// Plain JS with its timers and fetches passed in, so scripts/plant-store-test.mjs runs it in node.
import { minuteMissing, RETRY_MS } from './live-retry.mjs';
import { plantDay, serverClock } from './plant-day.mjs';

export const MERGE_MS = 300;
const DAY_CHECK_MS = 10000;
// Coming back this soon after the last answer asks nothing: it is still the minute's (SOLAR-885)
export const WAKE_FRESH_MS = 20000;
// Coming back on screen, the time the screens show stays at the moment the page went away until the
// wake's answer lands, this long at most: no "Updated 4 min ago" for the second before "just now"
export const WAKE_HOLD_MS = 3000;
// The plant's own second past the minute, 12-42 s: every device on one plant asks together,
// different plants ask at different moments (SOLAR-70).
export const plantSecond = (id) => 12000 + ((Number(id) || 0) * 7919 % 31) * 1000;

// What each reason asks for. now: no wait to merge (someone asked).
const WHAT = {
  first: { live: 1, day: 1, notifs: 1, states: 1, spin: 1, now: 1 },
  switch: { live: 1, day: 1, notifs: 1, states: 1, spin: 1, rk: 1, now: 1 },
  manual: { live: 1, day: 1, spin: 1, rk: 1, now: 1 },
  // a saved setting or a login change: the readings and every page's own answers again
  reload: { live: 1, day: 1, rk: 1, now: 1 },
  config: { live: 1, rk: 1, now: 1 },
  // the alerts' mark every minute and on coming back, the alerts only when it changed: one shows
  // the minute after poll sees it (SOLAR-727, SOLAR-867, SOLAR-885). The plant menu's states are
  // asked when it opens, not on these (SOLAR-885)
  wake: { live: 1, day: 1, mark: 1, wake: 1 },
  tick: { live: 1, minute: 1, mark: 1 },
  // every 5th minute: today's series too
  fifth: { live: 1, minute: 1, day: 1, mark: 1 },
  retry: { live: 1 },
  // the series alone: a minute's retry (later) stays as it is
  series: { day: 1, now: 1 },
  notifs: { notifs: 1, now: 1 },
  states: { states: 1, now: 1 },
};
// The answer has no today yet and the plant is sending: its figures are on their way (SOLAR-348)
export const todayBehind = (st) => (st.figures?.today == null || !!st.figures.today.waiting) && (st.status === 'live' || st.status === 'delayed');
// A hole of the last answer's (state.gaps, { from, to } in s) that the new answer's holes no longer cover
const holeFilled = (was, now) => (was || []).some(g => !(now || []).some(h => h.from <= g.from && h.to >= g.to));
const join = (a, b) => {
  const o = { ...a };
  for (const k in b) o[k] = a[k] || b[k];
  return o;
};

// The page's one minute timer, at the plant's second, and its one listener for coming back on
// screen or online. A beat is { kind: 'tick' | 'wake', fifth, tick }; a tick and a wake close
// together (a sleeping timer firing as the tablet wakes) are one beat, `tick` true. A hidden page gets none: its wake
// catches up (SOLAR-140).
export function createClock(env) {
  const subs = new Set();
  let second = plantSecond(0), timer = null, merge = null, kind = null, ticked = false, offs = [], away = null, since = 0, holdTill = 0;
  const fire = (k) => {
    kind = kind === 'wake' || k === 'wake' ? 'wake' : 'tick';
    ticked = ticked || k === 'tick';
    if (merge) return;
    merge = env.setTimeout(() => {
      merge = null;
      const beat = { kind, fifth: new Date(env.now()).getMinutes() % 5 === 0, tick: ticked };
      kind = null; ticked = false;
      if (env.visible()) subs.forEach(f => f(beat));
    }, MERGE_MS);
  };
  const arm = () => {
    env.clearTimeout(timer);
    const ms = 60000 - (env.now() - second) % 60000;
    timer = env.setTimeout(() => { fire('tick'); arm(); }, ms < 1000 ? ms + 60000 : ms);
  };
  const wake = () => {
    if (!env.visible()) { away ??= env.now(); return; }
    if (away != null) { since = away; holdTill = env.now() + WAKE_HOLD_MS; away = null; }
    fire('wake');
  };
  return {
    on(fn) {
      subs.add(fn);
      if (subs.size === 1) { arm(); offs = [env.listen('visibilitychange', wake), env.listen('online', wake)]; }
      return () => {
        subs.delete(fn);
        if (subs.size) return;
        env.clearTimeout(timer); env.clearTimeout(merge); merge = null; kind = null;
        offs.forEach(off => off()); offs = [];
      };
    },
    setSecond(ms) { second = ms; if (subs.size) arm(); },
    // how far behind the screens' time runs (useNow): stopped at going away while the wake's answer is on its way
    // (SOLAR-971: the time going away, not an offset from now, so an age can't tick over during the hold)
    lag() { return env.now() < holdTill ? env.now() - since : 0; },
    // how long the hold has left, so a redraw lands as it ends
    left() { return Math.max(0, holdTill - env.now()); },
    release() { holdTill = 0; },
  };
}

// The time (the server's, SOLAR-769: the plant's day and the minute's ask follow it, not the device's
// clock) and the browser's timers and clock, shared by the store and the logins' re-read (link.jsx).
export const browser = { now: serverClock.now, setTimeout: (f, ms) => setTimeout(f, ms), clearTimeout: (t) => clearTimeout(t),
  visible: () => document.visibilityState === 'visible' };
export const pageClock = createClock({ ...browser, listen: (ev, fn) => {
  const at = ev === 'online' ? window : document;
  at.addEventListener(ev, fn);
  return () => at.removeEventListener(ev, fn);
} });

// SOLAR-709: true when the live version (`v1.2.3`) is past this page's. Anything unreadable is not.
export function newer(live, mine) {
  const parts = (v) => /^v?\d+\.\d+\.\d+$/.test(v || '') ? v.replace(/^v/, '').split('.').map(Number) : null;
  const a = parts(live), b = parts(mine);
  if (!a || !b) return false;
  const i = a.findIndex((x, k) => x !== b[k]);
  return i >= 0 && a[i] > b[i];
}

// An app left open across a release keeps the old code (SOLAR-709). As the page opens (Chrome
// restoring its tabs at start-up can open the browser's own old copy, SOLAR-721), on coming back
// and every 5th minute (a wall display never goes away) on the page's clock, signed in or not: a
// newer release reloads the page when nothing is open, else the next beat tries again.
// io: version (this page's), live() (the one served now), quiet() (nothing open to lose), reload(live).
export function watchRelease(clock, io) {
  const check = () => io.live().then(v => { if (newer(v, io.version) && io.quiet()) io.reload(v); }, () => {});
  check();
  return clock.on(b => { if (b.kind === 'wake' || b.fifth) check(); });
}

// io: snapshot(), day(), notifs(), states() (promises); notifsMark(snap, have) (the alerts if the mark
// the minute's snapshot brought differs from have, the shown list's mark, else null); isStale(e); sending(snap) (readings not faded);
// thin(state) (today has no line yet:
// ask its series each minute); setDay(day) (the plant's day, told as the page turns to it);
// emptyDay(day) (that day's empty series, D2); saved(snap); now (the server's time), setTimeout,
// clearTimeout, visible.
export function createPlantStore(io, clock) {
  const fresh = () => ({ snap: null, today: null, err: null, turned: null });
  let s = { plant: null, ...fresh(), notifs: null, states: null, busy: 0, rk: 0 };
  const subs = new Set(), updates = new Set();
  let want = null, merge = null, running = false, retry = null, midnight = null, shown = null, offClock = null;
  // gen: plant changes (a late answer is refused); life: sign-outs; turns: plant midnights
  let gen = 0, life = 0, turns = 0, fails = 0, dayTries = 0, heard = -Infinity;
  const set = (patch) => { s = { ...s, ...patch }; subs.forEach(f => f()); };

  function request(reason, extra) {
    const w = { ...WHAT[reason], ...extra };
    want = want ? join(want, w) : w;
    if (!running && !merge) merge = io.setTimeout(run, w.now ? 0 : MERGE_MS);
    else if (!running && w.now) { io.clearTimeout(merge); merge = io.setTimeout(run, 0); }
  }
  const later = (ms, extra) => {
    io.clearTimeout(retry);
    retry = io.setTimeout(() => { if (io.visible()) request('retry', extra); }, ms);
  };
  const ask = (on, f) => (on ? f().then(v => ({ v }), e => ({ e })) : null);

  async function run() {
    merge = null;
    const w = want; want = null;
    if (!w) return;
    // no plant on screen (setup pages): only the account's answers
    if (s.plant == null) Object.assign(w, { live: 0, day: 0, spin: 0 });
    running = true;
    const my = gen, mine = life, turn = turns, t0 = io.now();
    if (w.spin) set({ busy: s.busy + 1 });
    if (w.live) io.clearTimeout(retry);
    const liveAsk = ask(w.live, io.snapshot);
    // Nothing on screen yet (the first load, a plant switch): the figures and the power flow show
    // as their answer lands, and the graph and the rest follow in the update's one commit (SOLAR-722).
    let early = false;
    if (liveAsk && !s.snap) liveAsk.then(r => {
      if (!r.v || my !== gen || s.snap) return;
      early = true; io.saved(r.v); clock.release?.();
      set({ snap: r.v, err: null, ...dayPatch(r.v), ...(w.rk ? { rk: s.rk + 1 } : {}) });
      checkDay();
    });
    const [live, day, notifs, states] = await Promise.all([liveAsk, ask(w.day, io.day),
      w.notifs ? ask(1, io.notifs) : ask(w.mark, () => (liveAsk || Promise.resolve({})).then(r => (my !== gen || mine !== life ? null : io.notifsMark(r.v, s.notifs?.mark)))),
      ask(w.states, io.states)]);
    if (w.spin) { const el = io.now() - t0; io.setTimeout(() => { if (mine === life) set({ busy: s.busy - 1 }); }, Math.ceil(el / 800) * 800 - el); }
    // the plant changed while it ran: none of it is this plant's, and the new plant's updates
    // did not wait for it
    if (my !== gen) return;
    running = false;
    const patch = {};
    // SOLAR-901: a hole of today's no longer all there (a refill filled it): today's series again now,
    // not at the 5th minute, even after one asked beside this snapshot (it may have read before the
    // refill landed). A hole that only grew asks nothing, nor does the plant's midnight
    const was = s.snap?.state;
    const filled = live?.v && was?.day === live.v.state?.day && holeFilled(was?.gaps, live.v.state?.gaps);
    const failed = live?.e && !io.isStale(live.e);
    if (live?.v) { patch.snap = live.v; patch.err = null; fails = 0; heard = io.now(); io.saved(live.v); }
    else if (failed) { fails += 1; if (w.spin || fails >= 2) patch.err = live.e.message || 'failed'; }
    // a series shows only on its own day (dayPatch); one with no date, only with no midnight since its ask
    const series = day?.v && (day.v.date || turn === turns) ? day.v : null;
    if (live?.v || s.snap) Object.assign(patch, dayPatch(live?.v || s.snap, series));
    else if (series) patch.today = series;
    if (notifs?.v) patch.notifs = notifs.v;
    if (states?.v) patch.states = { at: io.now(), ...Object.fromEntries(states.v.map(r => [r.id, r])) };
    if (w.rk && !early) patch.rk = s.rk + 1;
    // the wake's answer (or its failure), or any new reading, is in: the screens' time moves on with this commit
    if (w.wake || live?.v) clock.release?.();
    set(patch);
    if (live?.v) {
      // Just past the plant's midnight the minute's reading can land after this ask, which then
      // has none for today: ask again shortly, a few times, while the plant is still sending
      // (SOLAR-348, SOLAR-648). The day is the server's (D1).
      const st = live.v.state || {};
      const behind = todayBehind(st);
      if (!behind) dayTries = 0;
      else if (dayTries < 3) { dayTries += 1; later(8000, { day: 1 }); } // the series too (SOLAR-980)
      // the minute's ask found the minute before: once more 5 s later, then the next minute (R22); the
      // series with it, so the graph ends at the same minute as Power flow (SOLAR-980)
      if (w.minute && !behind && minuteMissing(live.v.lastReading, live.v.updated, io.sending(live.v))) later(RETRY_MS, { day: 1 });
      checkDay();
    } else if (failed && fails <= 3) later(10000); // a tablet waking: wifi may still be on its way
    updates.forEach(f => f(w));
    if (filled) request('series');
    if (want && !merge) merge = io.setTimeout(run, 0);
  }

  // The day on screen and what goes with it, for an answer about to show (SOLAR-769): every commit
  // goes through here, so the day, today's figures and the graph turn together on every device. The
  // graph is that day's series, or at the turn and while a sending plant has no reading yet the
  // empty 00:00 to 24:00 day (D2), never a skeleton and never yesterday's. null: the first load's.
  function dayPatch(snap, series) {
    const st = snap.state || {}, now = io.now(), day = plantDay(st, now);
    const past = !!st.nextMidnight && now >= st.nextMidnight * 1000;
    const fit = [series, s.today].find(d => d && (!day || !d.date || d.date === day));
    const empty = day && (series || s.today || past || todayBehind(st));
    if (day !== shown) { shown = day; io.setDay(day); }
    return { turned: past ? st.nextMidnight : null, today: fit || (empty ? io.emptyDay(day) : null) };
  }
  // The plant's midnight: looked at again every 10 s, as a timer stops while the device sleeps and
  // its clock can be moved, and at the midnight itself.
  function checkDay() {
    io.clearTimeout(midnight);
    const st = s.snap?.state || {}, now = io.now();
    if (!st.day || !st.nextMidnight) return;
    const left = st.nextMidnight * 1000 - now;
    midnight = io.setTimeout(checkDay, left > 0 ? Math.min(left, DAY_CHECK_MS) : DAY_CHECK_MS);
    if (plantDay(st, now) === shown) return;
    turns += 1;
    set(dayPatch(s.snap));
    request('retry', { now: 1 });
  }
  const forget = () => {
    gen += 1; want = null; running = false; fails = 0; dayTries = 0; shown = null; heard = -Infinity;
    [merge, retry, midnight].forEach(t => io.clearTimeout(t)); merge = null;
  };

  return {
    get: () => s,
    subscribe(fn) { subs.add(fn); return () => subs.delete(fn); },
    // after each update, with what it asked for (pages with answers of their own follow it)
    onUpdate(fn) { updates.add(fn); return () => updates.delete(fn); },
    request,
    // a change the page makes itself before the server's answer (alerts read)
    edit(patch) { set(patch); },
    // the plant on screen; a new one starts empty and the last one's answers are refused
    setPlant(id) {
      if (id === s.plant) return;
      forget();
      clock.setSecond(plantSecond(id));
      set({ plant: id, ...fresh() });
    },
    start() {
      if (offClock) return;
      offClock = clock.on(b => {
        if (s.plant == null) return;
        checkDay(); // asleep over the plant's midnight: the day turns before the ask
        // the clock merged its beat already; a wake with no tick in it, soon after the last answer: nothing
        const age = io.now() - heard; // (below 0: the clock moved back, so ask)
        if (b.kind === 'wake' && !b.tick && age >= 0 && age < WAKE_FRESH_MS) { clock.release?.(); return; }
        if (b.kind === 'wake') request('wake', { now: 1, minute: b.tick ? 1 : 0 });
        // today's series each minute while the plant sends: its newest 5 minutes fill minute by minute
        // on the server, so the graph and its legend keep up with Power flow (SOLAR-980). A quiet plant: the 5th
        else request(b.fifth ? 'fifth' : 'tick', { now: 1, day: b.fifth || io.thin(s) || (s.snap && io.sending(s.snap)) ? 1 : 0 });
      });
    },
    // signed out: nothing kept for the next user
    stop() {
      offClock?.(); offClock = null;
      forget();
      life += 1;
      s = { plant: null, ...fresh(), notifs: null, states: null, busy: 0, rk: s.rk };
      subs.forEach(f => f());
    },
  };
}
