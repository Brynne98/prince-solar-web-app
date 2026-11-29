// The screens' data (SOLAR-707): one clock for the page and one store for the plant on screen.
// Every ask (the minute, coming back, going online, a plant switch, a page that needs a period,
// the Refresh button) goes through request(). Asks inside MERGE_MS merge into one update, and an
// ask made while one is running waits for it and goes next. An update commits all its answers
// in one change, so a figure worked out from several of them moves once (SOLAR-694).
// Plain JS with its timers and fetches passed in, so scripts/plant-store-test.mjs runs it in node.
import { minuteMissing, RETRY_MS } from './live-retry.mjs';

export const MERGE_MS = 300;
// The plant's own second past the minute, 12-42 s: every device on one plant asks together,
// different plants ask at different moments (SOLAR-70).
export const plantSecond = (id) => 12000 + ((Number(id) || 0) * 7919 % 31) * 1000;

// What each reason asks for. now: no wait to merge (someone asked).
const WHAT = {
  first: { live: 1, day: 1, notifs: 1, states: 1, spin: 1, now: 1 },
  switch: { live: 1, day: 1, notifs: 1, states: 1, spin: 1, rk: 1, now: 1 },
  manual: { live: 1, day: 1, energy: 1, force: 1, spin: 1, rk: 1, now: 1 },
  // a saved setting or a login change: the readings and every page's own answers again
  reload: { live: 1, day: 1, rk: 1, now: 1 },
  config: { live: 1, rk: 1, now: 1 },
  wake: { live: 1, day: 1, energy: 1, notifs: 1, states: 1, wake: 1 },
  tick: { live: 1, minute: 1 },
  // every 5th minute: today's series, the periods (when the day or 05:00 turned), the alerts
  fifth: { live: 1, minute: 1, day: 1, energy: 1, notifs: 1, states: 1 },
  retry: { live: 1 },
  notifs: { notifs: 1, now: 1 },
  states: { states: 1, now: 1 },
  need: { now: 1 },
};
const join = (a, b) => {
  const o = { ...a };
  for (const k in b) o[k] = k === 'periods' ? [...new Set([...(a.periods || []), ...b.periods])] : a[k] || b[k];
  return o;
};

// The page's one minute timer, at the plant's second, and its one listener for coming back on
// screen or online. A beat is { kind: 'tick' | 'wake', fifth, tick }; a tick and a wake close
// together (a sleeping timer firing as the tablet wakes) are one beat, `tick` true. A hidden page gets none: its wake
// catches up (SOLAR-140).
export function createClock(env) {
  const subs = new Set();
  let second = plantSecond(0), timer = null, merge = null, kind = null, ticked = false, offs = [];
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
  const wake = () => { if (env.visible()) fire('wake'); };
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
  };
}

// The browser's time and timers, and its clock, shared by the store and the logins' re-read (link.jsx).
export const browser = { now: () => Date.now(), setTimeout: (f, ms) => setTimeout(f, ms), clearTimeout: (t) => clearTimeout(t),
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

// An app left open across a release keeps the old code (SOLAR-709). On coming back and every
// 5th minute (a wall display never goes away) on the page's clock, signed in or not: a newer
// release reloads the page when nothing is open, else the next beat tries again.
// io: version (this page's), live() (the one served now), quiet() (nothing open to lose), reload(live).
export function watchRelease(clock, io) {
  return clock.on(b => {
    if (b.kind === 'wake' || b.fifth) io.live().then(v => { if (newer(v, io.version) && io.quiet()) io.reload(v); }, () => {});
  });
}

// io: snapshot(), day(), energy(period), notifs(), states() (promises); isStale(e); freshMs;
// stamp(state) (when the periods are worth asking again); thin(state) (today has no line yet:
// ask its series each minute); turnDay(day) (the new day's empty series, at the plant's
// midnight, D2); saved(snap); now, setTimeout, clearTimeout, visible.
export function createPlantStore(io, clock) {
  const fresh = () => ({ snap: null, today: null, energy: {}, err: null, turned: null });
  let s = { plant: null, ...fresh(), notifs: null, states: null, busy: 0, rk: 0 };
  const subs = new Set(), updates = new Set(), loading = new Set();
  let want = null, merge = null, running = false, retry = null, midnight = null, midKey = null, offClock = null;
  // gen: plant changes (a late answer is refused); life: sign-outs; turns: plant midnights
  let gen = 0, life = 0, turns = 0, fails = 0, dayTries = 0, stamp = null;
  const set = (patch) => { s = { ...s, ...patch }; subs.forEach(f => f()); };

  function request(reason, extra) {
    const w = { ...WHAT[reason], ...extra };
    want = want ? join(want, w) : w;
    if (!running && !merge) merge = io.setTimeout(run, w.now ? 0 : MERGE_MS);
    else if (!running && w.now) { io.clearTimeout(merge); merge = io.setTimeout(run, 0); }
  }
  const later = (ms) => {
    io.clearTimeout(retry);
    retry = io.setTimeout(() => { if (io.visible()) request('retry'); }, ms);
  };
  const ask = (on, f) => (on ? f().then(v => ({ v }), e => ({ e })) : null);

  async function run() {
    merge = null;
    const w = want; want = null;
    if (!w) return;
    // no plant on screen (setup pages): only the account's answers
    if (s.plant == null) Object.assign(w, { live: 0, day: 0, energy: 0, periods: [], spin: 0 });
    running = true;
    const my = gen, mine = life, turn = turns, t0 = io.now();
    if (w.spin) set({ busy: s.busy + 1 });
    if (w.live) io.clearTimeout(retry);
    // the periods a page asked for, and every loaded one when the day or 05:00 turned (0058)
    let periods = (w.periods || []).filter(p => !s.energy[p] && !loading.has(p));
    if (w.energy || periods.length) {
      const now = io.stamp(s);
      if (stamp == null) stamp = now;
      else if (w.energy && (w.force || now !== stamp)) { stamp = now; periods = [...new Set([...periods, ...Object.keys(s.energy)])]; }
    }
    periods.forEach(p => loading.add(p));
    const [live, day, notifs, states, ...rows] = await Promise.all([ask(w.live, io.snapshot), ask(w.day, io.day),
      ask(w.notifs, io.notifs), ask(w.states, io.states), ...periods.map(p => ask(true, () => io.energy(p)))]);
    if (w.spin) { const el = io.now() - t0; io.setTimeout(() => { if (mine === life) set({ busy: s.busy - 1 }); }, Math.ceil(el / 800) * 800 - el); }
    // the plant changed while it ran: none of it is this plant's, and the new plant's updates
    // did not wait for it
    if (my !== gen) return;
    running = false;
    periods.forEach(p => loading.delete(p));
    const patch = {};
    const failed = live?.e && !io.isStale(live.e);
    if (live?.v) { patch.snap = live.v; patch.err = null; fails = 0; io.saved(live.v); }
    else if (failed) { fails += 1; if (w.spin || fails >= 2) patch.err = live.e.message || 'failed'; }
    // a series asked for before the plant's midnight is yesterday's
    if (day?.v && turn === turns) patch.today = day.v;
    if (notifs?.v) patch.notifs = notifs.v;
    if (states?.v) patch.states = { at: io.now(), ...Object.fromEntries(states.v.map(r => [r.id, r])) };
    rows.forEach((r, i) => { if (r.v) (patch.energy ||= { ...s.energy })[periods[i]] = r.v; });
    if (w.rk) patch.rk = s.rk + 1;
    set(patch);
    if (live?.v) {
      // Just past the plant's midnight the minute's reading can land after this ask, which then
      // has none for today: ask again shortly, a few times, while the plant is still sending
      // (SOLAR-348, SOLAR-648). The day is the server's (D1).
      const st = live.v.state || {};
      const behind = st.today == null && (st.status === 'live' || st.status === 'delayed');
      if (!behind) dayTries = 0;
      else if (dayTries < 3) { dayTries += 1; later(8000); }
      // the minute's ask found the minute before: once more 5 s later, then the next minute (R22)
      if (w.minute && !behind && minuteMissing(live.v.lastReading, live.v.updated, io.freshMs)) later(RETRY_MS);
      armMidnight();
    } else if (failed && fails <= 3) later(10000); // a tablet waking: wifi may still be on its way
    updates.forEach(f => f(w));
    if (want && !merge) merge = io.setTimeout(run, 0);
  }

  // D2: at the plant's midnight (the server's, D1) today's figures turn to a dash and the day
  // graph to an empty 00:00 to 24:00 day at once; the first new-day reading fills them in.
  function armMidnight() {
    const st = s.snap?.state || {}, at = st.nextMidnight, day = st.day;
    if (!at || !day || midKey === at + day) return;
    midKey = at + day;
    io.clearTimeout(midnight);
    midnight = io.setTimeout(() => { turns += 1; set({ turned: at, today: io.turnDay(day) }); request('retry', { now: 1 }); },
      Math.max(0, at * 1000 - io.now()) + 50);
  }
  const forget = () => {
    gen += 1; want = null; running = false; fails = 0; dayTries = 0; stamp = null; midKey = null; loading.clear();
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
    // a page needs a period's rows (Week to Lifetime)
    need(period) { if (!s.energy[period] && !loading.has(period)) request('need', { periods: [period] }); },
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
        // the clock merged its beat already
        if (b.kind === 'wake') request('wake', { now: 1, minute: b.tick ? 1 : 0 });
        else request(b.fifth ? 'fifth' : 'tick', { now: 1, day: b.fifth || io.thin(s) ? 1 : 0 });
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
