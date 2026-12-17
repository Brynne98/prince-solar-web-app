// ============================================================================
// data.jsx — LIVE data layer. Fetches the local Node server (server.js), which
// proxies SunSynk Connect, and maps the responses into the shapes the UI uses.
//   /api/overview          -> snapshot  { updated, plant, aggregate, state }
//   /api/inverters         -> Equipment's inverter list (withInverters)
//   /api/day?date=         -> one day's graph { points:[{t,pv,load,batt,grid,soc}], peak, figures }
// (Field names mirror API.md; the old mock generators were removed.)
// ============================================================================

import { AccountText } from '../supabase/functions/_shared/text.ts';
import { checkSession } from './auth.jsx';
import { reloadAccount, withTimeout } from './link.jsx';
import { plantDateStr, serverClock } from './plant-day.mjs';
import { sb } from './sb.js';
const TYPICAL_DAYS = 7; // Live "usually N%" (SOLAR-905: per quarter hour, median of whole days).
const BATT_MAX_KW = 5.0; // charge/discharge ceiling per inverter (display only)

// ---- transport -------------------------------------------------------------
// The backend is Supabase now: each old Express endpoint is a Postgres function
// returning the SAME JSON shape. Rather than touch 15 call sites, getJSON keeps its
// signature and routes the path to the matching RPC — everything below this line is
// unchanged from the Express version.
//
// The five plant-level endpoints (energy, daily, monthly, compare, earliest) read a
// Postgres cache that History refreshes nightly (history.totals), rather than calling SunSynk
// per request. Same shapes; the browser just never touches the vendor API.
//
// Multi-plant: every RPC takes p_plant. null means "my only/first plant" server-side;
// the header's plant selector sets window.CURRENT_PLANT and everything follows. It stays on
// window because config.js's track() reads it.
window.CURRENT_PLANT = window.CURRENT_PLANT ?? null;
// The plant on screen, for every module. tz: the plant's timezone: every clock time on screen
// is the plant's, as alerts and emails are (SOLAR-445). lastReadDay: the newest reading's day.
// sync: the 60-day fetch's progress, from the snapshot. days: the plant's days with data.
export const plantNow = { plant: null, currency: 'ZAR', tz: null, day: null, dayStart: null, gapDay: null, gaps: [], lastReadDay: null, sync: null, days: null, gridState: null, gridKey: 0 };
// The plant's today: the day on screen (the store's, SOLAR-769); before the plant's answer names
// one, its date at the server's time. Never the viewer's clock.
export const plantToday = (tz = plantNow.tz) => plantNow.day || plantDateStr(tz, new Date(serverClock.now()));
// false until the plant's answer, or its zone and the server's time, is in: a date shows blank then
export const dayKnown = () => !!plantNow.day || (!!plantNow.tz && serverClock.known());
// plantTurn counts plant changes. An answer asked for in an earlier turn is refused, even when
// the plant is the same again (A, B, A): a late reply would overwrite the newer one (SOLAR-646).
let plantTurn = 0;
export const setCurrentPlant = (id, currency, tz) => {
  const next = id == null ? null : Number(id);
  if (next !== window.CURRENT_PLANT) plantTurn += 1;
  window.CURRENT_PLANT = next;
  if (currency) plantNow.currency = currency;
  // a plant list without a zone leaves the one the plant's own answer gave
  plantNow.tz = tz || (next === plantNow.plant ? plantNow.tz : null);
  // the last plant's day and holes are not this one's (D1, D5)
  if (next !== plantNow.plant) Object.assign(plantNow, { plant: next, day: null, dayStart: null, gapDay: null, gaps: [], lastReadDay: null });
};

const ROUTES = {
  '/api/overview':         () => ['api_overview', {}],
  '/api/equipment':        () => ['api_equipment', {}],
  '/api/day':              (q) => ['api_day', { p_date: q.date || null }],
  '/api/history/earliest': () => ['api_history_earliest', {}],
  '/api/data/days':        () => ['api_data_days', {}],
  '/api/history/inverters': (q) => ['api_inverter_history', { p_date: q.date || null }],
  '/api/strings/health':    () => ['api_string_health', {}],
  '/api/grid/today':        (q) => ['api_grid_today', { p_date: q.date || null }],
  '/api/plant/days':       () => ['api_plant_days', {}],
  '/api/trends/by-hour':   (q) => ['api_trends_by_hour', { p_days: Number(q.days) || 14 }],
  '/api/health':           () => ['api_health', {}],
};

// early: the call already made for this answer (askSnapshotEarly), else it is made here
async function getJSON(url, early, signal) {
  const [path, qs] = String(url).split('?');
  const q = Object.fromEntries(new URLSearchParams(qs || ''));

  const route = ROUTES[path];
  if (!route) throw new Error('No RPC mapped for ' + path);

  const [fn, params] = route(q);
  const turn = plantTurn;
  const stale = () => Object.assign(new Error('plant changed'), { stale: true });
  try {
    const call = early || sb.rpc(fn, { ...params, p_plant: window.CURRENT_PLANT });
    const data = await must(call, {}, 'RPC ' + fn + ' failed', signal);
    if (turn !== plantTurn) throw stale();
    return data;
  } catch (e) { throw turn !== plantTurn ? stale() : e; }
}
// An answer for a plant no longer on screen: drop it without a word.
export const isStale = (e) => !!e?.stale;
// A Supabase call's data, or its error thrown. fallback stands in for no data.
// A server or database error also goes to PostHog with the RPC or table name and code,
// since many callers fall back to empty data without a word (SOLAR-243, SOLAR-472).
// reportServerError in config.js leaves out no connection and deliberate refusals.
async function must(call, fallback, failed = 'failed', signal) {
  const name = String(call?.url?.pathname || '').replace(/^.*\/rest\/v1\//, '') || 'supabase';
  const { data, error, status } = await (signal ? call.abortSignal(signal) : call);
  // Supabase can return an intentional cancellation as an error response.
  if (signal?.aborted) throw signal.reason;
  if (error) {
    window.reportServerError?.(name, error, status);
    // the cause may be a session ended elsewhere or a deleted account (SOLAR-520)
    checkSession();
    throw new Error(error.message || failed);
  }
  return fallback !== undefined && !data ? fallback : data;
}

// One answer per plant shared by every caller for `ms`, so pages opened one after another
// do not each ask again (SOLAR-140). `rk` is App's refreshKey: a manual refresh or a plant
// switch bumps it, and a caller holding a newer one asks afresh. A failure is not kept.
const shared = {};
function sharedAsk(name, ms, rk, ask) {
  const k = name + ':' + window.CURRENT_PLANT + ':' + plantTurn;
  const m = shared[k];
  if (m && m.rk >= (rk || 0) && Date.now() - m.at < ms) return m.p;
  const p = ask().catch((e) => { if (shared[k] && shared[k].p === p) delete shared[k]; throw e; });
  shared[k] = { at: Date.now(), rk: rk || 0, p };
  return p;
}
// The plant and the shared answers belong to who was signed in. Without a reload the next
// user's first loads asked for the last user's plant and got 403s (SOLAR-442).
sb.auth.onAuthStateChange((event) => {
  if (event !== 'SIGNED_OUT') return;
  window.CURRENT_PLANT = null; plantTurn += 1; snapEarly = null;
  Object.assign(plantNow, { plant: null, currency: 'ZAR', tz: null, day: null, dayStart: null, gapDay: null, gaps: [], lastReadDay: null });
  for (const k in shared) delete shared[k];
});
const MIN5 = 5 * 60000;

// The plant is sending: its readings not faded by the server (plants.now, SOLAR-806); a quiet one
// is not asked again for each minute (App's timers).
export const plantSending = (snap) => !!snap?.lastReading && !snap.state?.faded;

// ---- /api/overview -> snapshot ---------------------------------------------
// st: the inverter's part of the plant's answer (on_time, late, not_reporting; battery by sign)
function mapInverter(s, st) {
  const out = {
    sn: s.sn,
    alias: s.alias || s.sn,
    name: s.name || null,
    k: s.k ?? null,   // its place in the plant's list, as it is named (private.inv_list)
    model: s.model || '—',
    status: st && st.state !== 'not_reporting' ? 'online' : 'offline',
    late: !!st && st.state === 'late',
    // after a reconnect, no upload yet while another inverter has one (0442, SOLAR-899): online, its figures old
    waiting: !!st && st.state === 'waiting',
    soft: s.soft || '—',
    hmi: s.hmi || '—',
    gsn: s.gsn || '—',
    commissioned: s.commType || '—', // no commissioning date in the API; show link type
    readAt: s.readAt ? s.readAt * 1000 : null, // when this inverter took its reading (ms)
    pvNow: s.pv.power,
    pvToday: s.pv.today,
    pvTotal: s.pv.total,
    output: s.output.power,
    battPower: s.battery.power,
    // the server's word, from SunSynk's sign (B1)
    battState: st ? st.batt : 'unknown',
    battSoc: s.battery.soc,
    battVolt: s.battery.voltage,
    battCurrent: s.battery.current,
    // null when no reading; hot, cold or null: the server's (plants.batt_temp_word, SOLAR-794)
    battTemp: s.battery.temperature,
    battTempWord: s.battery.tempWord ?? null,
    battCap: s.battery.capacity,
    numberOfBatteries: s.battery.numberOfBatteries ?? 1,
    secondBank: false,
    chgToday: s.battery.todayCharged,
    dischgToday: s.battery.todayDischarged,
    chgTotal: s.battery.totalCharged,
    dischgTotal: s.battery.totalDischarged,
    grid: s.grid.power, // signed: + import / − export
    gridFromToday: s.grid.todayImport,
    gridFromTotal: s.grid.totalImport,
    gridToToday: s.grid.todayExport,
    gridToTotal: s.grid.totalExport,
    gridVolt: s.grid.voltage ?? null,
    gridVolts: s.grid.voltages || [],          // one per phase this inverter reports
    gridRelay: s.grid.relay ?? null,
    bank2: s.battery.bank2 || null,            // second battery bank, when the firmware has one
    gridFreq: s.grid.frequency || s.output.frequency || 0,
    gridPf: s.grid.powerFactor || 0,
    load: s.load.power,
    loadToday: s.load.today,
    loadTotal: s.load.total,
    loadFreq: s.load.frequency || s.output.frequency || 0,
    strings: (s.pv.strings || []).map((st, i) => ({
      no: st.no || i + 1, v: st.voltage, i: st.current, p: st.power, today: st.today,
    })),
    // inputs the inverter reports that have never produced; their rows are not stored (0061)
    unusedInputs: Math.max(0, (s.pv.stringSlots || 0) - (s.pv.strings || []).length),
    phases: (s.output.voltages && s.output.voltages.length ? s.output.voltages : [s.output.voltage])
      .map((v, i, arr) => ({ volt: v, current: v ? (s.output.power / arr.length) / v : 0, power: s.output.power / arr.length })),
    ups: { l1: s.load.power, l2: 0, l3: 0 },
  };
  return out;
}

// SOLAR-795: every period's figures, the server's one set (plants.now_figures, answer.figures):
// { today, week, month, year, lifetime, since, days }. Each period has pv, load, imp, exp, chg,
// dischg, flows, saved, independence and its trend; lifetime also counted (the totals from the
// inverters' own counters). Every screen reads them here and nowhere else.
// today: null before the day's first reading (D2); 0 and R0 while a sending plant waits for it, from
// its midnight on (SOLAR-753; waiting: true, no reading behind it; Saved a dash when the server sends
// none, a plant with no rate): the server's (plants.now_build, SOLAR-799; App's dayTurned); none below
// 0 (the server's since SOLAR-715, SOLAR-714).
export function periodFigs(snap) {
  const f = snap?.state?.figures || {};
  return { week: null, month: null, year: null, lifetime: null, since: null, days: null, ...f, today: f.today || null };
}

// Watts and charge now: the server's live sample (SOLAR-716), null when nothing read.
function aggregate(st) {
  const live = st.live || {};
  return {
    pvNow: live.pv ?? null,
    // null when no inverter's battery answered this minute (stored as unknown, SOLAR-231)
    battSoc: live.soc ?? null,
    battPower: live.batt != null ? Math.abs(live.batt) : null,
    // charging, discharging, idle or unknown, and time to empty or full: the server's (B1, B2)
    battState: st.battery ? st.battery.dir : 'unknown',
    battToEmpty: st.battery ? st.battery.toEmpty : null,
    battToFull: st.battery ? st.battery.toFull : null,
    gridPower: live.grid ?? null,
    // the server's grid now (G1): true On, false Off, null not known
    gridPresent: st.grid ? { on: true, off: false }[st.grid.now] ?? null : null,
    loadNow: live.load ?? null,
    // night at the plant (18:00-06:00, no solar over 20 W): the server's (SOLAR-817)
    night: !!st.night,
    // Power flow's share bars, [[part, %], ...] (plants.flow_shares, SOLAR-885)
    shares: live.shares ?? null,
    // the kWh the battery holds at that charge (SOLAR-802)
    battStoredKwh: live.battStoredKwh ?? null,
  };
}

// Equipment's inverter list (api_equipment, SOLAR-716, SOLAR-802): asked only there, laid over the snapshot
// with the figures only Equipment shows; its battery figures (modules, packs, Ah, the hottest
// pack) are the server's too (SOLAR-802)
function withInverters(snap, got) {
  const list = got && got.inverters;
  const st = snap.state || {};
  // past the plant's midnight, a reading from before it has no today counters (D2), as the
  // snapshot's own today turns at once (dayTurned) while this list waits for its next answer
  const from = st.nextMidnight && serverClock.now() >= st.nextMidnight * 1000 ? st.nextMidnight * 1000 : null;
  // each inverter's state from this same answer, so its battery checks agree with who is reporting
  const invs = (list || []).map(s => mapInverter(s, s.state ? { ...(st.inverters || {})[s.sn], state: s.state } : (st.inverters || {})[s.sn]))
    .map(i => from == null || (i.readAt != null && i.readAt >= from) ? i
      : { ...i, pvToday: null, loadToday: null, gridFromToday: null, gridToToday: null, chgToday: null, dischgToday: null,
          strings: i.strings.map(x => ({ ...x, today: null })) });
  // battery volts: the mean of the inverters that read one (SOLAR-788)
  const withVolts = invs.filter((x) => Number(x.battVolt) > 0);
  const sum = (f) => invs.reduce((a, x) => a + (Number(f(x)) || 0), 0);
  const gf = invs.find((x) => x.gridFreq > 0);
  const r1 = (v) => Math.round(v * 10) / 10; // 1-decimal (kills float-sum artifacts like 18.29999)
  // shown in the server's naming order, so Inverter 1 is first: main first when every inverter's parallel
  // role is known (private.inv_list, SOLAR-938, SOLAR-937); the figures above keep the list's order
  const shown = [...invs].sort((x, y) => (x.k ?? Infinity) - (y.k ?? Infinity));
  return { ...snap, inverters: shown, eqBattery: (got && got.battery) || null, aggregate: { ...snap.aggregate,
    battVoltage: withVolts.length ? r1(withVolts.reduce((a, x) => a + Number(x.battVolt), 0) / withVolts.length) : 0,
    battCurrent: r1(sum((x) => x.battCurrent)),
    gridFreq: gf ? gf.gridFreq : (invs[0] ? invs[0].gridFreq : 0),
    gridPf: invs[0] ? invs[0].gridPf : 0,
  } };
}
async function fetchInverters() {
  return getJSON('/api/equipment');
}

// The first load's figures, asked beside api_me for the plant the page will most likely open (the
// address's or the last one here), not after the account's reads (SOLAR-885); the first fetchSnapshot
// for that plant takes it, any other drops it.
let snapEarly = null;
export const askSnapshotEarly = (id) => {
  snapEarly = null;
  if (!id) return;
  const b = sb.rpc('api_overview', { p_plant: id });
  // started now (a builder asks when awaited); its url names it in must's error report; got: when it
  // landed, for the server clock
  const e = { id, sent: Date.now(), got: null };
  e.call = Object.assign(Promise.resolve(b).then(r => { e.got = Date.now(); return r; }), { url: b['url'] });
  snapEarly = e;
};
async function fetchSnapshot() {
  // lastTs is the poller's last reading time (0088; it used to take a second call to
  // api_health); generatedAt only stamps the answer. The header shows the former so a
  // stalled poller is visible.
  const e = snapEarly; snapEarly = null;
  // (an early answer held up over 10 s by the account's reads is too old: asked again)
  const mine = e && e.id === window.CURRENT_PLANT && Date.now() - e.sent < 10000;
  const sent = mine ? e.sent : Date.now();
  const api = await getJSON('/api/overview', mine ? e.call : null);
  serverClock.heard(Date.parse(api.generatedAt), sent, mine ? e.got : Date.now());
  // the plant's one answer (plants.now, SOLAR-705): every state word, the day, today's figures
  const st = api.state || {};
  // Battery capacity and reserve are not derived here (SunSynk under-reports Ah/V) —
  // they come from app_config via api_overview, which is also what the phone alerts
  // read. Pass them straight through; null until the first snapshot lands.
  if (st.tz) plantNow.tz = st.tz; // the answer's own, when the plant list came without one
  if (api.config && api.config.currency) plantNow.currency = api.config.currency;
  const cfg = api.config || {};
  const agg = aggregate(st);
  // today's holes being fetched or lost for good, for the day graph of the answer's day (D5)
  plantNow.dayStart = st.dayStart || null;
  plantNow.gapDay = st.day || null;
  plantNow.gaps = st.gaps || [];
  // the grid's state now: each turn (a cut starting or ending) counts once, so today's grid is asked
  // again (fetchGridToday, SOLAR-770), never served from an answer kept from before the cut. While the
  // grid is off, each new 5-minute block counts too, so the band grows during a long cut
  const off5 = st.grid && st.grid.now === 'off' && api.lastTs ? '|' + Math.floor(api.lastTs / 300) : '';
  const gs = st.grid ? st.grid.now + '|' + st.grid.since + off5 : null;
  if (gs !== plantNow.gridState) { plantNow.gridState = gs; plantNow.gridKey += 1; }
  // a reading's day joins the date bar's list of days (SOLAR-648)
  const readDay = api.lastTs && st.lastTs === api.lastTs && st.figures?.today && !st.figures.today.waiting ? st.day : plantNow.lastReadDay;
  // the day's first reading: today's grid is asked again, as one asked at midnight had no minutes yet
  // and was kept for 5 minutes, so "No outage today" was missing (SOLAR-958)
  if (readDay !== plantNow.lastReadDay) { plantNow.lastReadDay = readDay; plantNow.gridKey += 1; }
  return {
    state: st,
    updated: new Date(api.generatedAt || serverClock.now()),
    lastReading: api.lastTs ? new Date(api.lastTs * 1000) : null,
    // the bell's mark: the minute asks the alert lists only when it moved (SOLAR-867)
    alertsMark: api.alertsMark ?? null,
    plant: api.plant || { id: null, name: 'My plant' },
    aggregate: agg,
    config: api.config || null,
    // Fresh-link sync (0048): pending flags, bookmarks, days of the last 60 with a chart.
    sync: api.sync || null,
    // What this plant has. null (not decided yet) shows everything; false hides it.
    features: {
      // the server's only (plants.now hasBattery, SOLAR-794, SOLAR-819)
      hasBattery: st.hasBattery ?? null,
      // off-grid is the server's: the owner's answer only, and the grid not on now (SOLAR-796, 804)
      hasGrid: st.grid?.kind !== 'off_grid',
      decided: cfg.featuresSource != null && cfg.featuresSource !== 'default',
      banks: cfg.batteryBanks || 'per-inverter',
    },
  };
}

// ---- /api/day -> one day's graph (SOLAR-717) --------------------------------
// The reply's arrays hold one value a 5 minutes from 00:00: null where nothing was read (the
// chart breaks its line there; a 0 would be a lie). est: the slots only SunSynk's cloud filled
// (drawn dotted). approx: no readings that day. peak: the day's top minute per series.
function mapDay(api) {
  const est = new Set(api.est || []);
  const at = (k, i) => (api[k] ? api[k][i] ?? null : null);
  return {
    date: api.date || null, // the day the server answered for: today's turns at the plant's midnight
    // SOLAR-821: the server sends the battery + = charging, as every figure; the graph draws (and its
    // tip and chip say) + = the house is using it. The one place that turns the sign
    points: (api.pv || []).map((pv, i) => ({ t: i * 5, pv, load: at('load', i), batt: at('batt', i) == null ? null : -at('batt', i), grid: at('grid', i), soc: at('soc', i), est: est.has(i) })),
    approx: !!api.approx,
    peak: api.peak || null,
    // a past day's Where it went as every card shows it (public.where_it_went, SOLAR-800); null today
    split: api.split || null,
  };
}
// The one loader for a day. Today (no date) is the store's, asked afresh every time. A past day
// is asked once per plant and kept for every chart and card that shows it, until its day rows
// change (rev, the answer's dayRev: a refill or a rebuild) or a Refresh (rk).
function fetchDay(date, rev, rk) {
  const ask = () => getJSON('/api/day' + (date ? '?date=' + date : '')).then(api => {
    // Reject before sharedAsk caches a different day's answer under this date.
    if (date && api.date && api.date !== date) throw new Error('Wrong day');
    return mapDay(api);
  });
  if (!date) return ask();
  // days kept under another rev are not asked for again: a display left open doesn't pile them up
  for (const k in shared) if (k.startsWith('day:') && k.split(':')[2] !== (rev || '')) delete shared[k];
  return sharedAsk('day:' + date + ':' + (rev || ''), Infinity, rk, ask);
}

// A day series only when it is the day asked for: just past midnight the series on hand can
// still be yesterday's (SOLAR-648). null otherwise.
const dayFor = (day, date) => (day && (!day.date || day.date === date) ? day : null);
// The day's top `key` reading ('pv', 'load' or 'grid') as { t, [key] }, or null: the top minute
// from the server (SOLAR-676). Days past the minute rows (about a month) come with no time: no
// peak, as one without "at" would stand alone (SOLAR-931).
const dayPeak = (day, key) => {
  const s = day && day.peak && day.peak[key];
  if (!s || !s.time) return null;
  const tm = s.time.split(':');
  return { t: tm[0] * 60 + +tm[1], [key]: s.w };
};
// How many buckets of a day series hold a reading; a line needs two.
const realPoints = (day) => ((day && day.points) || []).filter(p => p.pv != null).length;

// Earliest date with data (≈ commission date). Bounds the day picker; null if
// unknown (treated as "no lower limit" by the UI).
// The days that have any data, as a Set of 'YYYY-MM-DD', for the calendar pop-up (0080).
// One ask per plant, shared by every date bar. `fresh` asks again (the calendar opening);
// while history is still being fetched a saved list is old after a minute, as the import
// adds days (SOLAR-175). A failed ask keeps the last good list; null only before any came.
const dataDaysCache = {}, dataDaysGood = {};
function fetchDataDays(fresh) {
  // No plant yet (the empty outlines in Setup): no days to ask about, and the ask would fail.
  if (window.CURRENT_PLANT == null) return Promise.resolve(null);
  const k = window.CURRENT_PLANT, c = dataDaysCache[k], s = plantNow.sync;
  const old = c && s && s.fetching && Date.now() - c.at > 60000;
  // A reading came in on a day the list lacks (the day turned since it was asked): that day
  // has data, so it joins the list here rather than every page asking again at midnight (SOLAR-648)
  const day = plantNow.lastReadDay, had = dataDaysGood[k];
  if (c && !fresh && !old && day && had && !had.has(day)) {
    dataDaysGood[k] = new Set([...had, day]);
    dataDaysCache[k] = { p: Promise.resolve(dataDaysGood[k]), at: c.at };
  }
  if (!c || fresh || old) {
    const p = getJSON('/api/data/days')
      .then(d => (dataDaysGood[k] = new Set(Array.isArray(d) ? d : [])))
      .catch(() => { if (dataDaysCache[k]?.p === p) delete dataDaysCache[k]; return dataDaysGood[k] ?? null; });
    dataDaysCache[k] = { p, at: Date.now() };
  }
  return dataDaysCache[k].p;
}

async function fetchEarliest() {
  // No plant yet (the empty outlines in Setup): there is no first day to ask about.
  if (window.CURRENT_PLANT == null) return null;
  // The first day does not move: one ask per plant and page load. An unknown one is asked again.
  try { return await sharedAsk('earliest', Infinity, 0, () => getJSON('/api/history/earliest').then((api) => api.earliest || Promise.reject(new Error('none')))); }
  catch (e) { return null; }
}

// ---- /api/history/inverters -> per-inverter history, 288 buckets -------------
// AC/DC temperature, AC terminal voltage (min/max/last), AC and grid frequency
// (min/max) per 5-minute bucket. History-only (SunSynk output/day + grid/day,
// fetched by recover every 6 h), so it lags the live numbers; `last` on each
// inverter is the latest bucket with data.
// Equipment draws two charts from one answer, and Grid's outages read it too. outRuns: the slots
// any inverter's output was off, as runs [first, last], the server's (SOLAR-818).
async function fetchInverterHistory(date, rk) {
  const api = await sharedAsk('invhist:' + (date || ''), MIN5, rk, () => getJSON('/api/history/inverters' + (date ? '?date=' + date : '')));
  return { inverters: api.inverters || [], outRuns: api.outRuns || [] };
}

// ---- /api/trends/by-hour -> usual charge per quarter hour (SOLAR-905) -------
// The profile barely moves within the hour; Live asks again when it opens.
async function fetchHourly(days, rk) {
  const n = days || TYPICAL_DAYS;
  const byHour = await sharedAsk('hourly:' + n, 60 * 60000, rk, () => getJSON('/api/trends/by-hour?days=' + n));
  return { days: byHour.days || n, hours: byHour.hours || [] };
}
// Each of the caller's plants: last reading, inverters online, first-load progress (0101).
// For the plant menu; no p_plant, so not through getJSON.
async function fetchPlantStates() {
  return must(sb.rpc('api_plant_states'), [], 'RPC api_plant_states failed');
}
// How many days this plant has logged; drives the "collecting your first day" copy.
async function fetchPlantDays(signal) {
  const api = await getJSON('/api/plant/days', null, signal);
  return api.days ?? null;
}
// each used string's kWh today and its usual share by this time of day (0076, SOLAR-51)
async function fetchStringHealth() {
  return getJSON('/api/strings/health');
}
// a day's grid from our own minute readings, SunSynk's history filling their gaps: volts and off
// per 5-minute step, off minutes (0159, SOLAR-398, 0166). date: a past day; none is today.
// Shared: Equipment's Grid tile and the Grid tab's day chart ask for the same answer (SOLAR-421);
// today's is kept under its day and carries it (day), so the new day never shows yesterday's (SOLAR-769).
// Today's is asked again when the grid turns (plantNow.gridKey: a cut while the page is open, SOLAR-770);
// callers keep plantNow.gridKey among their effect's keys.
async function fetchGridToday(rk, date) {
  const day = date || plantToday();
  const turn = date && date !== plantToday() ? '' : ':' + plantNow.gridKey;
  return sharedAsk('gridtoday:' + day + turn, MIN5, rk, () => getJSON('/api/grid/today?date=' + day).then(r => ({ ...r, day })));
}

// ---- me: plan, preferences, plants -----------------------------------------
// One call on load. `plants[].config` is plant_config (timezone, currency, tariff,
// battery, roof). `prefs` is the per-user display state that used to live in
// localStorage and therefore vanished on a new device.
async function fetchMe() {
  return must(sb.rpc('api_me'), { plan: 'free', freeWeekEndsAt: null, prefs: {}, plants: [] });
}
// ---- the account (SOLAR-641) ------------------------------------------------
// Its state, plans, prices, plants chosen and bills, all worked out on the server
// (api_account_state, 0247). Screens read it through useAccount (link.jsx).
// Its stamp is the first server time the page hears (SOLAR-769), before any plant's answer.
const fetchAccountState = async () => {
  const sent = Date.now();
  const a = await must(sb.rpc('api_account_state'), null, 'RPC api_account_state failed');
  serverClock.heard(Date.parse(a?.at), sent, Date.now());
  return a;
};
// The whole list of chosen plants; the server checks the places, the free week and the plan.
const saveChosenPlants = (ids) => must(sb.rpc('api_choose_plants', { p_plants: ids }), null, 'RPC api_choose_plants failed')
  .then(a => { if (a) reloadAccount(); return a; });
// a sign-up link (SOLAR-768): what it gives and whether it works; claimed for this account
const fetchPlanLink = (token) => must(withTimeout(sb.rpc('api_plan_link', { p_token: token }), 10000), null, 'RPC api_plan_link failed');
const sealPlanLink = (token, email) => must(withTimeout(sb.rpc('api_plan_link_seal', { p_token: token, p_email: email }), 10000), null, 'RPC api_plan_link_seal failed');
// user: the account the screen names; the server refuses another
const claimPlanLink = (token, user) => must(withTimeout(sb.rpc('api_plan_link_claim', { p_token: token, p_user: user }), 15000), null, 'RPC api_plan_link_claim failed');
const planLinkTold = () => must(sb.rpc('api_plan_link_told'), null, 'RPC api_plan_link_told failed');
const saveLinkRemove = (account) => must(sb.rpc('api_link_remove', { p_account: account }), null, 'RPC api_link_remove failed');
// What a plan would charge now and next (a first plan, an upgrade, a booked change).
const fetchPlanQuote = (plan, interval) => must(sb.rpc('api_plan_quote', { p_plan: plan, p_interval: interval }), null, 'RPC api_plan_quote failed');
// SOLAR-428: image is a JPEG as base64, or null. Refusals come back as 22023 (see 0179).
const sendFeedback = (message, page, image) =>
  must(sb.rpc('api_send_feedback', { p_message: message, p_page: page, p_version: window.APP_VERSION, p_image: image }));
async function savePrefs(patch) {
  return must(sb.rpc('api_prefs_set', { p_prefs: patch }), {});
}
async function savePlantConfig(plantId, patch) {
  // through the plants function, not the table (SOLAR-687)
  const data = await must(sb.rpc('api_plant_settings_set', { p_plant: plantId, p_patch: patch }));
  window.track('plant_settings_save_done', { fields: Object.keys(patch) });
  return data;
}
// A user's on/off switches in table, one column per kind. No row yet means all on.
const fetchFlags = (table, kinds, userId) => must(sb.from(table).select(kinds.join(',')).eq('user_id', userId).maybeSingle(),
  Object.fromEntries(kinds.map(k => [k, true])));
// One kind per call, so two quick taps on different rows can't undo each other.
async function saveFlag(table, event, userId, kind, on) {
  await must(sb.from(table).upsert({ user_id: userId, [kind]: on }));
  window.track(event, { kind, on });
}
// Which report and alert emails the user wants (0091, SOLAR-158), and the emails that offer
// a plan (reminders, 0213, SOLAR-569).
const EMAIL_KINDS = ['weekly', 'monthly', 'yearly', 'grid', 'battery', 'panels', 'readings', 'brand', 'reminders'];
const fetchEmailPrefs = (userId) => fetchFlags('email_prefs', EMAIL_KINDS, userId);
const saveEmailPref = (userId, kind, on) => saveFlag('email_prefs', 'email_pref_change_done', userId, kind, on);
// The bell's alerts, {items, unread, mark}: the last 30 days (api_alerts, SOLAR-411); a start and its
// "back" are two rows (0166, SOLAR-431). unread counts rows. The billing notices come from the account state (acctNotices).
async function fetchNotifications() {
  // the server's 30 days, the same as the mark's (SOLAR-867)
  const a = await must(sb.rpc('api_alerts', { p_days: 30 }));
  // api_alerts sends each alert's facts; the words come from the text catalog, as the pop-up's
  // and the email's do (SOLAR-645, 0264).
  // a kind this app has no words for (one renamed after it loaded) is left out, not drawn without a day
  const worded = a.items.flatMap(it => {
    const w = AccountText.alertLine({ kind: it.kind, data: it.data, created: it.created, tz: it.tz });
    return w ? [{ ...it, ...w }] : [];
  });
  // api_alerts sends rows newest-written first; a row shows when it happened (at), which can
  // be earlier (a grid cut found after a gap), so the list sorts by that (SOLAR-617).
  const items = worded.sort((x, y) => (y.at - x.at) || (y.id - x.id));
  // mark: the alerts' mark (api_alerts_mark, SOLAR-867) as api_alerts read it with these rows
  return { items, mark: a.mark ?? null, unread: items.filter(it => !it.read).length };
}
// The minute's ask (SOLAR-867): the lists only when the mark the minute's snapshot brought differs
// from have, the mark of the lists on screen; else null (nothing changed). No snapshot or no mark
// in it: the lists, as before.
async function fetchNotificationsIfChanged(snap, have) {
  const m = snap?.alertsMark;
  return m != null && m === have ? null : fetchNotifications();
}
// ids: alert ids, and billing notices' keys (strings, 0173). null marks every one read.
async function readNotifications(ids) {
  const keys = ids && ids.filter(id => typeof id === 'string');
  const alerts = ids && ids.filter(id => typeof id !== 'string');
  await Promise.all([
    (!ids || alerts.length) && must(sb.rpc('api_notifications_read', { p_ids: alerts })),
    keys?.length && must(sb.rpc('api_notices_read', { p_keys: keys })),
  ]);
}
// Which alerts pop up (push_prefs, 0124).
const PUSH_KINDS = ['grid', 'battery', 'panels', 'readings', 'brand'];
const fetchPushPrefs = (userId) => fetchFlags('push_prefs', PUSH_KINDS, userId);
const savePushPref = (userId, kind, on) => saveFlag('push_prefs', 'push_pref_change_done', userId, kind, on);

// Pop-ups on this browser. 'ok' where it can; 'ios' on an iPhone or iPad outside the
// Home Screen app (Safari has no push there); 'none' elsewhere.
function pushSupport() {
  if ('serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window) return 'ok';
  const ios = /iP(hone|ad|od)/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  return ios ? 'ios' : 'none';
}
async function pushSub() {
  const reg = await navigator.serviceWorker.getRegistration('/');
  return reg ? reg.pushManager.getSubscription() : null;
}
// 'on' | 'off' | 'blocked' | 'ios' | 'none'
async function pushState() {
  const s = pushSupport();
  if (s !== 'ok') return s;
  if (Notification.permission === 'denied') return 'blocked';
  return (await pushSub()) ? 'on' : 'off';
}
// The switch is the ask: the browser's own prompt shows only now, never on load.
async function pushTurnOn() {
  const perm = await Notification.requestPermission();
  if (perm !== 'granted') return perm === 'denied' ? 'blocked' : 'off';
  const reg = await navigator.serviceWorker.register('/sw.js');
  await navigator.serviceWorker.ready;
  const key = Uint8Array.from(atob(window.VAPID_PUBLIC.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0));
  const sub = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: key });
  const j = sub.toJSON();
  const { error } = await sb.rpc('api_push_sub', { p_endpoint: j.endpoint, p_p256dh: j.keys.p256dh, p_auth: j.keys.auth });
  if (error) { await sub.unsubscribe().catch(() => {}); throw new Error(error.message); }
  window.track('push_enabled_done');
  return 'on';
}
// On load: a browser with pop-ups on sends its address again, so it follows whoever is
// signed in now (a session that ended without Sign out left it with the last account).
async function pushResync() {
  if (pushSupport() !== 'ok' || Notification.permission !== 'granted') return;
  const sub = await pushSub();
  if (!sub) return;
  const j = sub.toJSON();
  await sb.rpc('api_push_sub', { p_endpoint: j.endpoint, p_p256dh: j.keys.p256dh, p_auth: j.keys.auth });
}
// Off here, and on sign-out, so a shared computer stops showing the last account's alerts.
// The browser's own subscription goes even if the server call fails: the push service
// then answers "gone" and notify deletes the row.
async function pushTurnOff(reason = 'switch') {
  if (pushSupport() !== 'ok') return 'off';
  const sub = await pushSub();
  if (!sub) return 'off';
  // a supabase query has then but no catch
  try { await sb.rpc('api_push_unsub', { p_endpoint: sub.endpoint }); } catch (e) { /* see above */ }
  await sub.unsubscribe();
  window.track('push_disabled_done', { reason });
  return 'off';
}
async function deleteAccount() {
  const data = await must(sb.rpc('api_account_delete'));
  window.track('account_delete_done');
  return data;
}

// How far a history import has got, 0..1, or null when none runs (SOLAR-176). History counts
// it (history.progress, SOLAR-686): the import's minute days and temperature days together, since
// the 60-days email waits for both. A link, a switch back and a restart show; hole refills do not.
function syncProgress(sync) {
  if (!sync || !sync.fetching) return null;
  return Math.min(0.99, (sync.percent || 0) / 100);
}

// What an empty chart should say. A plant with under a day of history is new, and
// "collecting your first day" is the honest message; anything older is a real gap.
// While the last 60 days are still being fetched (plantNow.sync, from the snapshot)
// a thin log is not a gap either, and says so.
function emptyText(days, fallback) {
  const sync = plantNow.sync;
  const fetching = !!(sync && sync.fetching);
  if (days != null && days < 1) return fetching
    ? 'Loading the last 60 days.'
    : 'Collecting your first day. Check back tomorrow.';
  if (fetching) return (days != null ? days + ' day' + (days === 1 ? '' : 's') + ' so far. ' : '')
    + 'Loading the last 60 days.';
  if (days != null && days < 3) return days + ' day' + (days === 1 ? '' : 's') + ' so far. This fills in as history builds.';
  return fallback || 'No data for this range yet.';
}

export { mapDay, aggregate, withInverters, fetchInverters, fetchSnapshot, fetchDay, dayFor, dayPeak, realPoints, fetchEarliest, fetchDataDays, fetchInverterHistory, fetchHourly, fetchPlantDays, fetchPlantStates, fetchStringHealth, fetchGridToday, fetchMe, fetchAccountState, saveChosenPlants, fetchPlanLink, sealPlanLink, claimPlanLink, planLinkTold, saveLinkRemove, fetchPlanQuote, savePrefs, sendFeedback, savePlantConfig, fetchEmailPrefs, saveEmailPref, deleteAccount, fetchNotifications, fetchNotificationsIfChanged, readNotifications, fetchPushPrefs, savePushPref, EMAIL_KINDS, PUSH_KINDS, pushSupport, pushState, pushTurnOn, pushTurnOff, pushResync, emptyText, syncProgress, BATT_MAX_KW, TYPICAL_DAYS };
