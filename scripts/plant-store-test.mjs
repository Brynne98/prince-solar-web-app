#!/usr/bin/env node
// SOLAR-707: the screens' one clock and one store (public/plant-store.mjs), on a fake clock.
// Run by `npm test`; exit 1 on a failure.
import assert from 'node:assert/strict';
import { createClock, createPlantStore, newer, plantSecond, watchRelease, MERGE_MS, WAKE_FRESH_MS, WAKE_HOLD_MS } from '../public/plant-store.mjs';
import { RETRY_MS } from '../public/live-retry.mjs';

// a fake clock: timers run when the test moves time on
function fakeTime(start) {
  let now = start, id = 0;
  const timers = new Map();
  const env = {
    now: () => now,
    setTimeout: (f, ms) => { timers.set(++id, { f, at: now + Math.max(0, ms || 0) }); return id; },
    clearTimeout: (t) => timers.delete(t),
    visible: () => env.shown,
    shown: true,
    handlers: {},
    listen: (ev, fn) => { env.handlers[ev] = fn; return () => delete env.handlers[ev]; },
  };
  const flush = () => new Promise(r => setImmediate(r));
  env.advance = async (ms) => {
    const end = now + ms;
    for (;;) {
      await flush();
      const next = [...timers.entries()].sort((a, b) => a[1].at - b[1].at)[0];
      if (!next || next[1].at > end) break;
      timers.delete(next[0]); now = Math.max(now, next[1].at); next[1].f();
    }
    now = end; await flush();
  };
  return env;
}

// a store whose answers count each ask and say which plant they were for
function setup(start = Date.UTC(2026, 10, 29, 10, 3, 0)) {
  const env = fakeTime(start);
  const asks = { snapshot: 0, day: 0, notifs: 0, states: 0, mark: 0 };
  let mark = 0, hold = null;
  let plantAsked = null, gaps = [], today = '2026-11-29';
  const reading = (t) => ({ state: { status: 'live', figures: { today: { pv: 1 } }, day: today, nextMidnight: null, gaps },
    lastReading: new Date(Math.floor(t / 60000) * 60000), updated: new Date(t), plant: plantAsked });
  const io = {
    snapshot: async () => { asks.snapshot++; const p = plantAsked, h = hold; hold = null; await (h || null); return { ...reading(env.now()), plant: p }; },
    day: async () => { asks.day++; return { date: '2026-11-29', points: [] }; },
    notifs: async () => { asks.notifs++; return { unread: 0, items: [], mark }; },
    // as data.jsx: the lists only when the server's mark differs from the shown lists' mark
    notifsMark: async (snap, have) => { asks.mark++; assert.ok(snap?.lastReading, 'after the minute\'s snapshot'); return have === mark ? null : io.notifs(); },
    states: async () => { asks.states++; return [{ id: 1, state: { status: 'live' } }]; },
    isStale: (e) => !!e?.stale, sending: (s) => !!s?.lastReading && !s.state?.faded,
    thin: () => false, setDay() {}, emptyDay: (d) => ({ date: d, points: [] }), saved() {},
    now: env.now, setTimeout: env.setTimeout, clearTimeout: env.clearTimeout, visible: env.visible,
  };
  const clock = createClock(env);
  const store = createPlantStore(io, clock);
  let commits = 0;
  const seen = [];
  store.subscribe(() => { commits++; seen.push(store.get()); });
  return { env, asks, io, store, clock, commits: () => commits, seen: () => seen, setPlantAsked: (p) => { plantAsked = p; }, setGaps: (g) => { gaps = g; }, setToday: (d) => { today = d; }, moveMark: () => { mark += 1; },
    // the next snapshot waits until the returned function is called
    holdSnap: () => { let go; hold = new Promise(r => { go = r; }); return go; } };
}

let n = 0;
const test = async (name, fn) => { await fn(); n++; console.log('ok   ' + name); };

await test('the plant second stays 12-42 s', () => {
  for (let id = 0; id < 200; id++) { const s = plantSecond(id); assert.ok(s >= 12000 && s <= 42000, String(id)); }
  assert.equal(plantSecond(538820), 12000 + (538820 * 7919 % 31) * 1000);
});

await test('first load: one update with everything; the figures show first', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  const before = t.commits();
  t.store.request('first');
  await t.env.advance(10);
  assert.deepEqual([t.asks.snapshot, t.asks.day, t.asks.notifs, t.asks.states], [1, 1, 1, 1]);
  const s = t.store.get();
  assert.ok(s.snap && s.today && s.notifs && s.states, 'all in');
  // busy up, the figures, the rest, busy down
  assert.equal(t.commits() - before, 4);
});

// SOLAR-722: the overview and power flow wait for no other answer when nothing is on screen;
// a plant already on screen still moves once per update (SOLAR-694).
await test('SOLAR-722: the figures show before a slow day series, once a plant has them it moves once', async () => {
  const t = setup();
  let release;
  t.io.day = () => new Promise(r => { release = () => r({ points: [t.env.now()] }); });
  t.store.setPlant(1); t.store.start();
  t.store.request('first');
  await t.env.advance(10);
  assert.ok(t.store.get().snap, 'figures on screen while the series is on its way');
  assert.equal(t.store.get().today, null, 'the graph waits for its own answer');
  release(); await t.env.advance(10);
  assert.ok(t.store.get().today, 'the graph lands');
  const before = t.store.get(), from = t.seen().length;
  t.store.request('manual');
  await t.env.advance(1000);
  assert.equal(t.store.get().snap, before.snap, 'a refresh keeps the old figures while the series is on its way');
  release(); await t.env.advance(10);
  const after = t.store.get();
  assert.ok(after.snap !== before.snap && after.today !== before.today, 'the refresh landed');
  assert.equal(t.seen().slice(from).filter(x => (x.snap === before.snap) !== (x.today === before.today)).length, 0,
    'never new figures beside the old series, or the reverse');
});

await test('SOLAR-722: figures shown early before midnight still turn at midnight while the series stalls', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 21, 59, 30));
  const midnight = Date.UTC(2026, 10, 29, 22, 0, 0) / 1000;
  t.io.snapshot = async () => ({ state: { status: 'live', figures: { today: { pv: 1 } }, day: '2026-11-29', nextMidnight: midnight },
    lastReading: new Date(t.env.now()), updated: new Date(t.env.now()) });
  t.io.day = () => new Promise(() => {});
  t.store.setPlant(1); t.store.start();
  t.store.request('first');
  await t.env.advance(10);
  assert.ok(t.store.get().snap, 'figures on screen');
  await t.env.advance(31000);
  assert.equal(t.store.get().turned, midnight, 'the day turned at midnight');
});


await test('coming back: visibilitychange, online and the woken timer are one update', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  await t.env.advance(WAKE_FRESH_MS + 1000);
  const a = { ...t.asks }, c = t.commits();
  t.env.handlers.visibilitychange(); t.env.handlers.online();
  await t.env.advance(MERGE_MS + 50);
  assert.equal(t.asks.snapshot - a.snapshot, 1, 'one snapshot');
  assert.equal(t.asks.day - a.day, 1, 'one day');
  assert.equal(t.commits() - c, 1, 'one commit');
  assert.equal(t.store.get().busy, 0, 'no spin for a wake');
  assert.equal(t.asks.states - a.states, 0, 'no plant states: the menu asks them when it opens (SOLAR-885)');
  assert.equal(t.asks.notifs - a.notifs, 0, 'no lists: the mark did not move (SOLAR-885)');
});

await test('coming back soon after the last answer asks nothing (SOLAR-885)', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  await t.env.advance(5000);
  const a = { ...t.asks };
  t.env.handlers.visibilitychange();
  await t.env.advance(MERGE_MS + 50);
  assert.deepEqual(t.asks, a, 'nothing asked');
});

await test('the minute tick lands at the plant second, and a wake beside it merges', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 10, 3, 0));
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  const a = t.asks.snapshot;
  // just before the plant's second, then the page comes back right on it
  await t.env.advance(plantSecond(1) - 200);
  t.env.handlers.visibilitychange();
  await t.env.advance(MERGE_MS + 400);
  assert.equal(t.asks.snapshot - a, 1);
});

await test('a hidden page asks nothing on the tick', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  t.env.shown = false;
  const a = t.asks.snapshot;
  await t.env.advance(5 * 60000);
  assert.equal(t.asks.snapshot, a);
});

// SOLAR-700: back on screen, ages stay at going away until the wake's answer lands, so no
// "Updated 4 min ago" shows for the second before "just now"
await test('coming back holds the shown time until the wake\'s answer, at most WAKE_HOLD_MS', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  t.env.shown = false; t.env.handlers.visibilitychange(); const gone = t.env.now();
  await t.env.advance(4 * 60000);
  const go = t.holdSnap();
  t.env.shown = true; t.env.handlers.visibilitychange();
  assert.equal(t.env.now() - t.clock.lag(), gone, 'held at going away');
  assert.equal(t.clock.left(), WAKE_HOLD_MS);
  await t.env.advance(MERGE_MS + 500);
  assert.equal(t.env.now() - t.clock.lag(), gone, 'still stopped at going away while the answer is on its way (SOLAR-971)');
  assert.equal(t.clock.left(), WAKE_HOLD_MS - MERGE_MS - 500, 'the hold\'s end does not move');
  go(); await t.env.advance(10);
  assert.equal(t.clock.lag(), 0, 'the answer landed: the time moves on');
  // no answer at all (no plant store listening): the hold ends by itself
  const env = fakeTime(Date.UTC(2026, 10, 29, 10, 3, 0)), clock = createClock(env);
  clock.on(() => {});
  env.shown = false; env.handlers.visibilitychange(); await env.advance(60000);
  env.shown = true; env.handlers.visibilitychange();
  assert.equal(clock.lag(), 60000);
  await env.advance(WAKE_HOLD_MS);
  assert.equal(clock.lag(), 0, 'released after WAKE_HOLD_MS');
  env.handlers.online();
  assert.equal(clock.lag(), 0, 'a later online beat while on screen holds nothing');
});

await test('every 5th minute: series too', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 10, 4, 0));
  t.io.sending = () => false; // a sending plant asks it each minute (SOLAR-980)
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  const a = { ...t.asks };
  await t.env.advance(60000 + 50000);
  assert.equal(t.asks.day - a.day, 1);
});

await test('SOLAR-980: today\'s series each minute while sending; a quiet plant waits for the 5th', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 10, 1, 0));
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  let a = t.asks.day;
  await t.env.advance(60000); // minute 2
  await t.env.advance(60000); // minute 3
  assert.equal(t.asks.day - a, 2, 'one series a minute');
  t.io.sending = () => false;
  a = t.asks.day;
  await t.env.advance(60000); // minute 4, quiet
  assert.equal(t.asks.day - a, 0, 'quiet: no series off the 5th');
  await t.env.advance(60000 + 30000); // through minute 5's tick (this plant's second is 26)
  assert.equal(t.asks.day - a, 1, 'quiet: the 5th asks it');
});

await test('SOLAR-980: the minute\'s retry asks the series again with the reading', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 10, 1, 0));
  let late = true;
  const snap = t.io.snapshot;
  t.io.snapshot = async () => { const r = await snap(); if (late) { late = false; return { ...r, lastReading: new Date(r.lastReading - 60000) }; } return r; };
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  late = true;
  const a = { ...t.asks };
  await t.env.advance(60000 + 10000); // minute 2's ask finds minute 1, the retry 5 s on finds minute 2
  assert.equal(t.asks.snapshot - a.snapshot, 2, 'the minute and its retry');
  assert.equal(t.asks.day - a.day, 2, 'the series with each');
});

await test('SOLAR-901: a hole filled in asks today\'s series that minute, not at the 5th', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 10, 1, 0));
  const at = Date.UTC(2026, 10, 29, 9, 0, 0) / 1000;
  t.setGaps([{ from: at, to: at + 600, state: 'fetching' }]);
  t.io.sending = () => false; // a quiet plant: only a filled hole asks the series before the 5th (SOLAR-980)
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  const a = { ...t.asks };
  t.setGaps([{ from: at, to: at + 660, state: 'fetching' }]);
  await t.env.advance(60000); // minute 2: the hole grew, nothing filled
  assert.equal(t.asks.day - a.day, 0, 'a growing hole asks no series');
  t.setGaps([{ from: at + 300, to: at + 660, state: 'fetching' }]);
  await t.env.advance(60000); // minute 3: part of it filled
  assert.equal(t.asks.day - a.day, 1, 'part filled: the series asked');
  t.setGaps([]);
  await t.env.advance(60000); // minute 4: all of it filled
  assert.equal(t.asks.day - a.day, 2, 'all filled: the series asked');
  await t.env.advance(50000); // past minute 4's ask, before the 5th
  assert.equal(t.asks.day - a.day, 2, 'no hole: no more asks');
  assert.equal(t.asks.snapshot - a.snapshot, 4, 'the series alone: one snapshot per minute, none extra');
  t.setGaps([{ from: at, to: at + 300, state: 'lost' }]);
  await t.env.advance(60000);
  const b = t.asks.day;
  t.setGaps([]); t.setToday('2026-11-30');
  await t.env.advance(60000); // the next answer is the next day's: yesterday's hole is not a refill
  assert.equal(t.asks.day - b, 0, 'no series: not a refill');
});

await test('every minute: the alerts\' mark, the alerts only when it moved (SOLAR-727, SOLAR-867)', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 10, 1, 0));
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  const a = { ...t.asks };
  await t.env.advance(60000); // one tick, at minute 1: nothing new
  assert.equal(t.asks.day - a.day, 1, 'a sending plant: today\'s series each minute (SOLAR-980)');
  assert.equal(t.asks.mark - a.mark, 1, 'the mark asked');
  assert.equal(t.asks.notifs - a.notifs, 0, 'no lists: the mark did not move');
  const kept = t.store.get().notifs;
  assert.ok(kept, 'the lists on screen stay');
  t.moveMark();
  await t.env.advance(60000); // minute 2: a new alert
  assert.equal(t.asks.mark - a.mark, 2);
  assert.equal(t.asks.notifs - a.notifs, 1, 'the lists the minute the mark moved');
  assert.notEqual(t.store.get().notifs, kept, 'the new lists shown');
  await t.env.advance(3 * 60000); // minutes 3, 4, 5: the mark only, the 5th minute too (SOLAR-885)
  assert.equal(t.asks.notifs - a.notifs, 1, 'no lists on the 5th minute when the mark did not move');
  assert.equal(t.asks.states - a.states, 0, 'no plant states on the 5th minute (SOLAR-885)');
});

await test('a dropped answer does not count as the lists shown (SOLAR-867)', async () => {
  const t = setup();
  t.setPlantAsked(1); t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  const go = t.holdSnap();
  await t.env.advance(60000); // the minute's ask waits on its snapshot
  t.setPlantAsked(2); t.store.setPlant(2); t.store.request('switch');
  await t.env.advance(10); // the switch's lists, from before the new alert
  t.moveMark(); go(); await t.env.advance(10); // the old ask reads the new alert, then is dropped
  const a = { ...t.asks };
  await t.env.advance(60000);
  assert.equal(t.asks.notifs - a.notifs, 1, 'the next minute asks the lists: the screen never had them');
  assert.equal(t.store.get().notifs.mark, 1);
});

await test('a plant switch drops the last plant\'s late answer', async () => {
  const t = setup();
  t.setPlantAsked(1); t.store.setPlant(1); t.store.start();
  t.store.request('first');
  await t.env.advance(0); // the ask is on its way
  t.setPlantAsked(2); t.store.setPlant(2); t.store.request('switch');
  await t.env.advance(10);
  assert.equal(t.store.get().snap.plant, 2);
});

await test('Refresh bumps the pages\' key', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  const rk = t.store.get().rk;
  t.store.request('manual'); await t.env.advance(10);
  assert.equal(t.store.get().rk, rk + 1);
});

await test('two failures in a row raise the error; one does not', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  t.io.snapshot = async () => { throw new Error('down'); };
  t.store.request('retry'); await t.env.advance(MERGE_MS + 10);
  assert.equal(t.store.get().err, null, 'one failure is quiet');
  await t.env.advance(10000 + MERGE_MS + 10); // its retry
  assert.equal(t.store.get().err, 'down');
});

await test('midnight: today empties at once, then the snapshot is asked', async () => {
  const start = Date.UTC(2026, 10, 29, 21, 59, 50); // 23:59:50 SAST
  const t = setup(start);
  const mid = Math.floor(start / 1000) + 10;
  const snap = t.io.snapshot;
  t.io.snapshot = async () => ({ ...(await snap()), state: { status: 'live', figures: { today: { pv: 1 } }, day: '2026-11-29', nextMidnight: mid } });
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  const a = t.asks.snapshot;
  await t.env.advance(10000 + 100);
  assert.equal(t.store.get().turned, mid);
  assert.equal(t.store.get().today.date, '2026-11-30');
  await t.env.advance(50);
  assert.equal(t.asks.snapshot - a, 1);
});

await test('signed out: the clock stops and nothing is kept', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  t.store.stop();
  assert.equal(t.store.get().snap, null);
  assert.equal(t.env.handlers.visibilitychange, undefined);
});

await test('a switch does not wait for the last plant\'s slow answer', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  const day = t.io.day;
  t.io.day = () => new Promise(() => {}); // never answers
  t.store.request('first'); await t.env.advance(10);
  t.io.day = day;
  t.setPlantAsked(2); t.store.setPlant(2); t.store.request('switch');
  await t.env.advance(10);
  assert.equal(t.store.get().snap?.plant, 2);
});

await test('signed out mid-spin: busy never goes below zero', async () => {
  const t = setup();
  t.store.setPlant(1); t.store.start();
  t.store.request('manual'); await t.env.advance(0);
  t.store.stop();
  await t.env.advance(2000);
  assert.equal(t.store.get().busy, 0);
});

await test('a series asked before midnight that lands after it is dropped', async () => {
  const start = Date.UTC(2026, 10, 29, 21, 59, 59);
  const t = setup(start);
  const mid = Math.floor(start / 1000) + 1;
  const snap = t.io.snapshot;
  t.io.snapshot = async () => ({ ...(await snap()), state: { status: 'live', figures: { today: { pv: 1 } }, day: '2026-11-29', nextMidnight: mid } });
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  let answer;
  t.io.day = () => new Promise(r => { answer = r; });
  t.store.request('manual'); await t.env.advance(0);
  await t.env.advance(1200); // midnight passes
  answer({ points: [1], old: true }); await t.env.advance(10);
  assert.equal(t.store.get().today.old, undefined, 'the new day stays empty');
});

await test('a wake that swallows the minute tick keeps its 5 s retry', async () => {
  const t = setup(Date.UTC(2026, 10, 29, 10, 3, 0));
  // the reading is from the minute before the answer's
  t.io.snapshot = async () => (t.asks.snapshot++, { state: { status: 'live', figures: { today: { pv: 1 } } }, lastReading: new Date(t.env.now() - 60000), updated: new Date(t.env.now()) });
  t.store.setPlant(1); t.store.start();
  t.store.request('first'); await t.env.advance(10);
  await t.env.advance(plantSecond(1) - 100);
  t.env.handlers.visibilitychange();
  await t.env.advance(400);
  const a = t.asks.snapshot;
  await t.env.advance(RETRY_MS + MERGE_MS + 300);
  assert.ok(t.asks.snapshot > a, 'asked again 5 s later');
});

await test('SOLAR-709: newer() compares releases', async () => {
  assert.equal(newer('v0.69.0', 'v0.68.0'), true);
  assert.equal(newer('v0.68.10', 'v0.68.9'), true);
  assert.equal(newer('v1.0.0', 'v0.99.99'), true);
  assert.equal(newer('v0.68.0', 'v0.68.0'), false);
  assert.equal(newer('v0.67.9', 'v0.68.0'), false, 'an older one (a rollback) does not reload');
  assert.equal(newer(undefined, 'v0.68.0'), false);
  assert.equal(newer('<html>', 'v0.68.0'), false);
});

await test('SOLAR-709: a newer release reloads on coming back and on the 5th minute, only when quiet', async () => {
  const env = fakeTime(Date.UTC(2026, 10, 29, 10, 3, 0));
  const clock = createClock(env);
  clock.setSecond(plantSecond(1));
  let live = 'v0.68.0', quiet = true, checks = 0;
  const reloads = [];
  watchRelease(clock, { version: 'v0.68.0', live: async () => (checks++, live), quiet: () => quiet, reload: (v) => reloads.push(v) });
  await env.advance(0);
  assert.equal(checks, 1, 'checked as the page opens');
  env.handlers.visibilitychange(); await env.advance(MERGE_MS + 10);
  assert.equal(checks, 2, 'checked on coming back, with no plant store running');
  assert.equal(reloads.length, 0, 'same version: no reload');
  live = 'v0.69.0'; quiet = false;
  env.handlers.online(); await env.advance(MERGE_MS + 10);
  assert.equal(reloads.length, 0, 'a pop-up or form is open: no reload');
  await env.advance(plantSecond(1) + 100);
  await env.advance(60000);
  assert.equal(checks, 3, 'plain minutes (10:03, 10:04) do not check');
  quiet = true;
  await env.advance(60000);
  assert.equal(checks, 4, 'the 5th minute checks');
  assert.deepEqual(reloads, ['v0.69.0'], 'reloads into the new version');
});

// SOLAR-721: Chrome restoring its tabs at start-up can open the page from its own copy, without
// asking the server: the code from before the last release, reading the new release's answers.
// That page neither comes back on screen nor waits for a 5th minute: it checks as it opens.
await test('SOLAR-721: a page opened from an old copy reloads into the new release at once', async () => {
  const env = fakeTime(Date.UTC(2026, 11, 1, 7, 20, 5));
  const clock = createClock(env);
  clock.setSecond(plantSecond(538820));
  const reloads = [];
  watchRelease(clock, { version: 'v0.74.0', live: async () => 'v0.74.2', quiet: () => true, reload: (v) => reloads.push(v) });
  await env.advance(1000);
  assert.deepEqual(reloads, ['v0.74.2'], 'reloaded in the first second, not at 07:25');
});

console.log('plant store: ' + n + ' checks passed');
