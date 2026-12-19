// ============================================================================
// app.jsx — shell + live data owner: header, tab bar, fetch/refresh, persistence
// The plant's answers come from one store with one clock (plant-store.mjs, SOLAR-707).
// ============================================================================
import React from 'react';
import { createRoot } from 'react-dom/client';
import { AuthGate, FieldLabel, SignOutButton, invalidProps, resetAsked, useFieldErrors } from './auth.jsx';
import { BusyButton, LockIcon, Meter, Segmented, Skeleton, SkelLine, Switch, Tip, dayText, fmtTime, moneySymbol, plantLabel, shiftDate } from './components.jsx';
import { askSnapshotEarly, dayFor, fetchDay, fetchMe, planLinkTold, fetchNotifications, fetchNotificationsIfChanged, fetchPlantDays, fetchPlantStates, fetchSnapshot, isStale, plantNow, plantSending, plantToday, pushResync, readNotifications, realPoints, savePlantConfig, savePrefs, sendFeedback, setCurrentPlant, syncProgress } from './data.jsx';
import { plantDateStr, plantTime, serverClock } from './plant-day.mjs';
import { PlanLinkCard, clearPageHash } from './plan-link.jsx';
import { AT, Dialog, LinkDialog, LinkForm, LinkGate, accountNow, addAsked, askReconnect, reconnectAsked, reconnectDone, billingReturn, checkReturn, hasActivePlant, mayPick, mountNode, reloadAccount, settlePayment, takeAddAsk, useAccount, useAccountWatch } from './link.jsx';
import { housePicture } from './house.js';
import { sb } from './sb.js';
import { browser, createPlantStore, pageClock, watchRelease } from './plant-store.mjs';
const { useState, useEffect, useRef, useCallback } = React;

export const TrashIcon = () => <svg className="ico ico-sm" viewBox="0 0 16 16" aria-hidden="true"><path d="M2.5 4.5h11M6.5 4.5v-2h3v2M4 4.5l.6 9h6.8l.6-9M6.75 7v4M9.25 7v4" /></svg>;

// Every page always shows and battery power always reads + = the house is using it; the
// old per-user switches for both are gone (SOLAR-71), so drop what they left behind.
try { localStorage.removeItem('synsynk.settings'); } catch (e) {}

// "2 min ago" for the header; ticks with useNow so it stays honest between refreshes.
// The time ages are counted to: back on screen it stays at going away until the wake's answer lands
// (or WAKE_HOLD_MS, plant-store.mjs), so no "Updated 4 min ago" shows for the second before "just now" (SOLAR-700)
const shownNow = () => serverClock.now() - pageClock.lag();
function fmtAgo(d, now = shownNow(), tz = plantNow.tz) {
  const s = Math.max(0, Math.round((now - d.getTime()) / 1000));
  if (s < 45) return 'just now';
  const m = Math.round(s / 60);
  if (m < 90) return m + ' min ago';
  const h = Math.round(m / 60);
  if (h < 36) return h + 'h ago';
  return readAgo(d.getTime(), now, tz); // older than a day and a half: the date and time
}
// When a reading was, the way the cards say it: the time today, "yesterday" and the time on the plant's
// day before, the date and time before that (SOLAR-874; was a date only past 36 h, so 30 h ago read as today).
// The server's time and the plant's zone, as everything that says when a reading was (SOLAR-769).
const readAgo = (t, now = shownNow(), tz = plantNow.tz) => {
  const time = fmtTime(new Date(t), tz);
  if (time === '—') return time; // no zone, or one the browser can't read: a dash, never a day guessed in UTC
  const day = plantDateStr(tz, new Date(t)), today = plantDateStr(tz, new Date(now));
  return (day === today ? '' : day === shiftDate(today, -1) ? 'yesterday '
    : plantTime(new Date(t), tz, { day: 'numeric', month: 'short' }) + ', ') + time;
};
function useNow(ms) {
  const [n, tick] = useState(0);
  useEffect(() => { const t = setInterval(() => tick(n => n + 1), ms); return () => clearInterval(t); }, [ms]);
  // back on screen: draw now, so the hold's timer below is set even while the wake's answer is slow (SOLAR-971)
  useEffect(() => pageClock.on(b => { if (b.kind === 'wake') tick(k => k + 1); }), []);
  const lag = pageClock.lag(); // held after coming back: draw again when the hold ends
  useEffect(() => { if (!lag) return; const t = setTimeout(() => tick(k => k + 1), pageClock.left() + 1); return () => clearTimeout(t); }, [lag, n]);
  return shownNow(); // read at each draw: the first is before the server's time is known (SOLAR-769)
}
export { fmtAgo, readAgo, useNow, plantStatus, REASON_WORD }; // Equipment's reading ages; Solar and Grid's silent plant

// Header status: one word, coloured, as the server decided it (plants.now, SOLAR-705 R2, R3):
// Live; Delayed = an inverter with no new reading for 15 min; Offline = every inverter 60 min
// (plants.quiet, SOLAR-806); what it adds (detail) and the faded watts are the server's too; Setting up or No reading yet before the first reading; Paused when unpaid. With
// Delayed and Offline (and every refused login), the reason in its place when it says more: the sign-in stopped, the plant
// gone from the brand, the brand down, our side failing, or the login just reconnected. Settings' login
// line takes the same words (LOGIN_REASON in tabs.jsx; signed 2 Dec, SOLAR-697).
// The browser's own failed ask is the one thing worked out here (Couldn't refresh).
const STATUS_WORD = { live: 'Live', delayed: 'Delayed', offline: 'Offline', setting_up: 'Setting up', no_reading: 'Waiting for first reading', paused: 'Paused' };
const REASON_WORD = (st) => ({
  login_refused: 'Disconnected', // SOLAR-893: one pair everywhere, Disconnected / Reconnect
  reconnected: 'Reconnecting', // SOLAR-899: with the spinner and 'First reading in about a minute'
  plant_gone: 'Removed from ' + (st.brand || 'inverter cloud'), // says where it went (SOLAR-700 header words, 13 Dec)
  brand_down: (st.brand || 'Inverter cloud') + ' down',
  our_side: 'Couldn’t refresh',
})[st.reason];
// the tone (colour class) for each status; Setting up and Paused read grey
const STATUS_TONE = { live: 'live', delayed: 'delayed', offline: 'offline', setting_up: 'loading', no_reading: 'loading', paused: 'loading' };
function plantStatus(snap, now = shownNow(), fallbackZone = plantNow.tz) {
  const st = snap.state || {};
  const code = st.status || 'no_reading';
  const cut = st.reason === 'login_refused';
  // no reading yet; a stopped login still has its last answer's time (SOLAR-385)
  const none = !snap.lastReading && !cut;
  // every inverter quiet: the newest upload's own time from the server, not the poller's newest
  // row, which moves every minute while an old upload is read again (SOLAR-707 R3, SOLAR-806)
  const d = st.detail || {};
  const last = d.lastAt ? new Date(d.lastAt * 1000) : snap.lastReading || snap.updated;
  // a failed ask says Couldn't refresh, not a reading in a minute (SOLAR-899)
  const waiting = st.reason === 'reconnected' && !snap.fetchFailed;
  // the last ask failed: said on every status line, the header's and fullscreen's (SOLAR-603)
  const failed = !!snap.fetchFailed && !cut && !waiting;
  const status = code === 'setting_up' || code === 'no_reading' ? 'loading' : code;
  // the server gives a reason only when it says more; a refused login even while Live (SOLAR-736)
  const reason = st.reason ? REASON_WORD(st) : null;
  // the status line's second part (SOLAR-872, words signed 9 Dec): how old, which inverters, what is shown
  // times at the plant's own zone: Plants lists other plants than the one on screen (SOLAR-954)
  const tz = st.tz || fallbackZone;
  const age = (t) => fmtAgo(t, now, tz).replace(' ago', '');
  // per-inverter reading times (seconds) are in the plant state; snap.inverters is Equipment's
  const shown = (failed || st.reason === 'our_side') && last ? readAgo(last.getTime(), now, tz) : '—';
  const quiet = Object.values(st.inverters || {}).filter(i => i && i.state === 'not_reporting' && i.readAt);
  const detail = cut ? null
    : waiting ? 'First reading in about a minute'
    : none || st.reason === 'plant_gone' || code === 'paused' ? null
    // our side failing says what is on screen, as a failed ask does; an older day keeps its date
    : failed || st.reason === 'our_side' ? (shown === '—' ? null : 'Showing ' + shown)
    : code === 'offline' && !reason ? 'Last reading ' + readAgo(last.getTime(), now, tz)
    : code === 'delayed' && !reason && d.notReporting > 0 && d.total > 1
      ? d.notReporting + ' of ' + d.total + ' inverters' + (quiet.length ? ', ' + age(new Date(Math.min(...quiet.map(i => i.readAt)) * 1000)) : '')
    : code === 'live' && !reason ? 'Updated ' + fmtAgo(last, now, tz)
    : status === 'loading' ? null
    : age(last);
  return {
    status, last: none ? null : last, none, waiting, old: status !== 'live' && status !== 'loading' && !none,
    // a reason while Live (our side failing) reads amber, never green (SOLAR-954)
    tone: cut || st.reason === 'plant_gone' ? 'offline' : waiting ? 'loading' : (failed || reason) && status === 'live' ? 'delayed' : STATUS_TONE[code] || 'loading',
    // today's figures are not now: greyed when every reading is quiet or the login stopped (SOLAR-386, SOLAR-806)
    faded: !!st.faded,
    word: failed ? 'Couldn’t refresh' : reason || STATUS_WORD[code] || STATUS_WORD.no_reading,
    named: false,
    detail,
    // the time behind "Showing", for a list that shows no readings (Settings > Plants)
    shown: shown === '—' ? null : shown,
  };
}

// The status pill's word, then what it adds (children). No dot: the word says it (SOLAR-556).
const StatusBits = ({ word, children }) => <><span className="status-word">{word}</span>{children}</>;

// The same status on the fullscreen flow, which covers the header. Its own clock, so
// the tick re-renders this line and not the Live tab.
function WallStatus({ snap }) {
  const s = plantStatus(snap, useNow(15000));
  return (
    <div className={'wall-status status-' + s.tone}>
      {/* the word already names the silent inverter: no detail to repeat it */}
      {s.waiting && <span className="sync-arc" aria-hidden="true" />}
      <StatusBits word={s.word}>{!s.named && s.detail && <span className="status-detail">{s.detail}</span>}</StatusBits>
    </div>
  );
}
export { WallStatus };

// ---- the frame (SOLAR-13) ---------------------------------------------------
// A sidebar of pages with the account at its foot, a header with the plant and its
// status, and on a phone a bottom bar instead of the sidebar. Tablet (600–1023 px)
// narrows the sidebar to an icon rail in CSS; nothing here knows the width.

const NAV_ICONS = {
  add: '<path d="M12 5v14M5 12h14"/>',
  tick: '<polyline points="20 6 9 17 4 12"/>',
  live: '<path d="M22 12h-4l-3 9L9 3l-3 9H2"/>',
  solar: '<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>',
  battery: '<rect x="2" y="7" width="16" height="10" rx="2"/><path d="M22 11v2M6 11v2M10 11v2"/>',
  home: '<path d="M3 11 12 3l9 8"/><path d="M5 9.5V21h14V9.5"/><path d="M10 21v-6h4v6"/>',
  homes: '<path d="M1.5 13 6.5 8.5l5 4.5"/><path d="M3 11.7V20h7v-8.3"/><path d="M10 8.5 16.5 3 23 8.5"/><path d="M12 6.8V20h9V6.8"/><path d="M15 20v-4h3v4"/>',
  grid: '<path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/>',
  inverters: '<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M7 12h4"/><circle cx="16" cy="12" r="2"/>',
  settings: '<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/>',
  system: '<path d="M4 6h9M17 6h3M4 12h3M11 12h9M4 18h11M19 18h1"/><circle cx="15" cy="6" r="2"/><circle cx="9" cy="12" r="2"/><circle cx="17" cy="18" r="2"/>',
  more: '<circle cx="5" cy="12" r="1.6"/><circle cx="12" cy="12" r="1.6"/><circle cx="19" cy="12" r="1.6"/>',
  account: '<circle cx="12" cy="8" r="4"/><path d="M4 21a8 8 0 0 1 16 0"/>',
  feedback: '<path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/>',
  signout: '<path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><path d="m16 17 5-5-5-5"/><path d="M21 12H9"/>',
  chevron: '<path d="m6 9 6 6 6-6"/>',
  close: '<path d="M6 6l12 12M18 6 6 18"/>',
  back: '<path d="m15 6-6 6 6 6"/>',
  plug: '<path d="M9 2v6M15 2v6M6 8h12v4a6 6 0 0 1-12 0V8zM12 18v4"/>',
  plugOff: '<path d="M9 2v6M15 2v6M6 8h12v4a6 6 0 0 1-12 0V8zM12 18v4M3 3l18 18"/>',
  alert: '<circle cx="12" cy="12" r="9"/><path d="M12 7v6M12 16.5v.5"/>',
  power: '<path d="M12 2v9"/><path d="M6.3 6.3a8 8 0 1 0 11.4 0"/>',
  bell: '<path d="M6 8a6 6 0 0 1 12 0c0 7 3 9 3 9H3s3-2 3-9"/><path d="M10.3 21a1.94 1.94 0 0 0 3.4 0"/>',
  next: '<path d="m9 6 6 6-6 6"/>',
  plants: '<path d="m12 3 10 5-10 5L2 8zM2 12l10 5 10-5M2 16l10 5 10-5"/>',
  card: '<rect x="2.5" y="5" width="19" height="14" rx="2"/><path d="M2.5 10h19M6.5 15h4"/>',
  trash: '<path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3"/>',
  clock: '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
  calendar: '<rect x="3.5" y="5" width="17" height="15" rx="2"/><path d="M3.5 10h17M8 3v4M16 3v4"/>',
  panel: '<path d="M5 4h14l2 11H3z"/><path d="M4 9.5h16M9.7 4l-.7 11M14.3 4l.7 11M12 15v5M8 20h8"/>',
};
// fixed strings from the table above, never data
export const Icon = ({ id, className }) => <svg className={'ico' + (className ? ' ' + className : '')} viewBox="0 0 24 24" aria-hidden="true" dangerouslySetInnerHTML={{ __html: NAV_ICONS[id] }} />;

// While on, Escape anywhere on the page calls onEscape (the latest one passed).
function useEscape(on, onEscape) {
  const fn = useRef(onEscape);
  fn.current = onEscape;
  useEffect(() => {
    if (!on) return;
    const key = e => { if (e.key === 'Escape') fn.current(e); };
    document.addEventListener('keydown', key);
    return () => document.removeEventListener('keydown', key);
  }, [on]);
}

// A motion step from :root in ms (SOLAR-351); 0 under reduced motion.
const motionMs = (name) => parseFloat(getComputedStyle(document.documentElement).getPropertyValue(name)) || 0;
export { motionMs };
// [shown, leaving] for a pop-up that is `on`: once off it stays shown for --dur-fast with
// leaving true, so its CSS can play it out (pop-out, sheet-out).
function useExit(on) {
  const [shown, setShown] = useState(on);
  useEffect(() => {
    if (on) { setShown(true); return; }
    const t = setTimeout(() => setShown(false), motionMs('--dur-fast'));
    return () => clearTimeout(t);
  }, [on]);
  return [on || shown, !on && shown];
}

// An open menu closes on a click elsewhere or Escape (focus goes back to its button), and
// takes the arrow keys while focus is inside it. No keyboard shortcuts beyond that, by decision.
// The open state it hands back stays true while the menu leaves; its box gets [data-leaving].
export function usePopover() {
  const [open, setOpen] = useState(false);
  const ref = useRef(null);
  useEffect(() => {
    if (!open) return;
    const away = e => { if (ref.current && !ref.current.contains(e.target)) setOpen(false); };
    document.addEventListener('pointerdown', away);
    return () => document.removeEventListener('pointerdown', away);
  }, [open]);
  useEscape(open, () => { setOpen(false); ref.current?.querySelector('button')?.focus(); });
  const [shown, leaving] = useExit(open);
  React.useLayoutEffect(() => { ref.current?.toggleAttribute('data-leaving', leaving); }, [leaving]);
  return [shown, setOpen, ref];
}
export function MenuList({ className, label, children }) {
  const ref = useRef(null);
  // focus lands on the picked row; its ring only when the menu was opened from the keyboard (SOLAR-874)
  useEffect(() => {
    const kb = !!document.activeElement?.matches?.(':focus-visible');
    (ref.current.querySelector('[aria-checked="true"]') || ref.current.querySelector('button'))?.focus({ focusVisible: kb });
  }, []);
  const keys = e => {
    if (!['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(e.key)) return;
    const items = [...ref.current.querySelectorAll('button:not(:disabled)')], i = items.indexOf(document.activeElement);
    const n = e.key === 'Home' ? 0 : e.key === 'End' ? items.length - 1 : (i + (e.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length;
    items[n]?.focus(); e.preventDefault();
  };
  return <div className={'menu ' + className} role="menu" aria-label={label} ref={ref} onKeyDown={keys}>{children}</div>;
}
// A choice in a form: a field-sized button that opens a MenuList, the chosen row ticked.
// The app's own, never the browser's <select>, so it looks the same everywhere. disabled: greyed, won't open.
export function PickMenu({ id, label, value, options, onPick, disabled }) {
  const [open, setOpen, ref] = usePopover();
  const cur = options.find(o => o.value === value);
  return (
    <div className="pick" ref={ref}>
      <button type="button" id={id} className="fs-in pick-btn" aria-label={label + ': ' + (cur ? cur.label : '')} aria-haspopup="menu" aria-expanded={open} disabled={disabled} onClick={() => setOpen(o => !o)}>
        <span className="pick-val">{cur ? cur.label : ''}</span><Icon id="chevron" />
      </button>
      {open && !disabled && (
        <MenuList className="pick-menu" label={label}>
          {options.map(o => (
            <button key={o.value} type="button" role="menuitemradio" aria-checked={o.value === value}
                    onClick={() => { setOpen(false); ref.current.querySelector('button').focus(); if (o.value !== value) onPick(o.value); }}>
              <span aria-hidden="true">{o.value === value ? '✓' : ''}</span><span className="nm">{o.label}</span>
            </button>
          ))}
        </MenuList>
      )}
    </div>
  );
}

// A plant's status in a word, as the header words it (SOLAR-697): the plant menu's rows and
// Settings > Plants. The plant on screen reads its snapshot, with the header's failed refresh
// (SOLAR-625); the others the store's plant states, asked on coming back, every 5th minute and
// when the menu opens.
// quiet (Settings > Plants, SOLAR-954): Live says nothing, the detail goes under the word, and a
// reason its login's line already says (skip) is not said again on the plant.
export function StatusPill({ id, quiet, skip }) {
  const ds = usePlantStore();
  const row = ds.states?.[id];
  const mine = !!ds.snap && String(ds.plant) === String(id);
  // a plant before its first reading has no state yet, but may be fetching its history
  const a = mine ? ds.snap.state : row && (row.state || {});
  // the plant on screen's failed refresh is its own news, never the login's (skip)
  if (!a || (skip && a.reason === skip && !(mine && ds.err))) return null;
  const now = mine ? ds.snap.updated.getTime() : ds.states.at;
  const s = plantStatus({ state: a, lastReading: a.lastTs ? new Date(a.lastTs * 1000) : null, updated: new Date(now),
    fetchFailed: mine && !!ds.err }, now);
  // a refused login fetches nothing: no history progress beside "Sign-in stopped" (SOLAR-736)
  const p = a.reason === 'login_refused' ? null : syncProgress(mine ? ds.snap.sync : row?.sync);
  // loading history: said in words, so the % is not read as the battery's; a problem's word wins
  const loading = p != null && (s.status === 'live' || s.status === 'loading');
  if (quiet && !loading) {
    if (s.word === STATUS_WORD.live) return null;
    // a list row shows no readings: "Last reading", not "Showing"
    const more = s.shown ? 'Last reading ' + s.shown : s.detail;
    return <span className={'pm-state pm-quiet status-' + s.tone}>{s.word}{more && <small>{more}</small>}</span>;
  }
  return (
    // a stopped login reads red here too: another plant's is seen only in this menu (SOLAR-899)
    <span className={'pm-state status-' + (loading ? 'loading' : s.tone)}>
      {loading ? <><span className="sync-arc" aria-hidden="true" />Loading history<span className="mono pm-pct">{Math.round(100 * p)}%</span></> : s.word}
      {/* the last reading's time only when it is old (SOLAR-558) */}
      {s.status === 'delayed' && s.tone === 'delayed' && s.old && s.last && <span className="mono pm-pct">{fmtTime(s.last, a.tz || (mine ? plantNow.tz : null))}</span>}
    </span>
  );
}

// The plant last on screen in this browser, by name: the header shows it while the server can't be
// reached, never an endless grey bar; none yet, the app's name (SOLAR-874). Sign-out clears it (auth.jsx).
// Kept with the signed-in user's id, so another account opened here never shows it.
const NAME_KEY = 'ps.plantName';
const sessionUid = () => { try { return JSON.parse(localStorage.getItem('synsynk.auth')).user.id; } catch (e) { return null; } };
// (and its id: the first load asks its figures early, SOLAR-885)
const savePlantName = (name, id) => { try { localStorage.setItem(NAME_KEY, JSON.stringify({ u: sessionUid(), n: name, i: id })); } catch (e) {} };
const lastPlant = () => {
  try { const v = JSON.parse(localStorage.getItem(NAME_KEY)); if (v && v.u && v.u === sessionUid()) return v; } catch (e) {}
  return {};
};
const lastPlantName = () => lastPlant().n || 'Prince Solar Hub';
// True once a wait has lasted 10 s: the first answer is that late, so the header says so (SOLAR-874).
// since: when the wait began (the page's start for the first load, so App picks up where BootShell
// left off); none, from when `waiting` turned true.
const BOOT_AT = Date.now();
function useSlow(waiting, since) {
  const from = useRef(null), [, tick] = useState(0);
  if (!waiting) from.current = null; else if (from.current == null) from.current = since ?? Date.now();
  const left = waiting ? from.current + 10000 - Date.now() : 1;
  useEffect(() => { if (!waiting || left <= 0) return; const t = setTimeout(() => tick(n => n + 1), left); return () => clearTimeout(t); }, [waiting, left <= 0]);
  return waiting && left <= 0;
}
// A plant's setup still to do, under its name in the plant menu (SOLAR-963): "Setup 1 of 4"
const setupLine = (me, p) => {
  const fs = p.view ? null : firstSteps(me, p.id);
  if (!fs || !fs.left.length || stepMarks(me, p).hidden) return null;
  return <small className="pm-setup">Setup {fs.steps.length - fs.left.length} of {fs.steps.length}</small>;
};
function PlantMenu({ me, plantId, onPlant, fallback, accounts, onStopped, onManage, deleting = [], snap, idleWord, err }) {
  const plants = me?.plants || [];
  const current = plants.find(p => p.id === plantId);
  const name = current ? plantLabel(current) : (fallback || '');
  useEffect(() => { if (current) savePlantName(plantLabel(current), current.id); }, [current && plantLabel(current), current?.id]);
  const [open, setOpen, ref] = usePopover();
  // Each plant once, under the first login that brings it.
  const seen = new Set();
  const groups = [];
  let shared;
  for (const a of accounts || []) {
    if (a.status === 'disabled') continue;
    const rows = (a.plants || []).filter(p => !seen.has(p.plant_id) && seen.add(p.plant_id));
    if (!rows.length) continue;
    // Never expose the service login. All shares belong under one heading.
    if (a.kind === 'share') {
      if (!shared) {
        shared = { login: 'Shared plants', plants: [] };
        groups.push(shared);
      }
      shared.plants.push(...rows);
    } else groups.push({ login: a.username, plants: rows });
  }
  // an admin's view of other people's plants (SOLAR-425): api_me's, under their own heading
  const viewed = plants.filter(p => p.view && !seen.has(p.id)).map(p => ({ plant_id: p.id }));
  if (!groups.length) {
    const own = plants.filter(p => !p.view).map(p => ({ plant_id: p.id }));
    if (own.length) groups.push({ login: null, plants: own });
  }
  if (viewed.length) groups.push({ login: AT.viewPlantsHeading, plants: viewed });
  const total = groups.reduce((n, g) => n + g.plants.length, 0);
  const multi = Math.max(total, plants.length) > 1;
  // A single plant already has its header status. Open it for Manage plants only.
  useEffect(() => { if (open && multi) store.request('states'); }, [open, multi]);
  const canOpen = multi ? onPlant : onManage && current && groups[0]?.plants[0].plant_id === plantId;
  if (!canOpen) return <div className="plant"><span className="plant-btn static"><span className="plant-name">{name}</span></span></div>;
  return (
    <div className="plant" ref={ref}>
      <button type="button" className="plant-btn" aria-haspopup="menu" aria-expanded={open} aria-label={'Plant: ' + name + (multi ? '. Switch plant' : '. Manage plants')} onClick={() => setOpen(o => !o)}>
        <span className="plant-name">{name}</span><Icon id="chevron" />
      </button>
      {open && (
        <MenuList className="plant-menu" label="Plants">
          <PlantMenuRows {...{ groups, me, plants, plantId, snap, idleWord, err, deleting, onPlant, onStopped, setOpen }} />
          {onManage && <button type="button" role="menuitem" className="pm-manage" onClick={() => { setOpen(false); onManage(); }}>
            <Icon id="settings" /><span className="nm">Manage plants</span></button>}
        </MenuList>
      )}
    </div>
  );
}

// The open menu shares one clock. Only the selected plant gets the header's
// snapshot and connection errors. Other readings come from api_plant_states.
function PlantMenuRows({ groups, me, plants, plantId, snap, idleWord, err, deleting, onPlant, onStopped, setOpen }) {
  const { states } = usePlantStore();
  const now = useNow(15000);
  const status = p => {
    if (p.id === plantId) return <StatusLine menu now={now} snap={snap} idleWord={idleWord} err={err} />;
    const row = states?.[p.id];
    if (!row) return null;
    const state = row.state || {};
    const other = {
      state, lastReading: state.lastTs ? new Date(state.lastTs * 1000) : null,
      updated: new Date(states.at), sync: state.reason === 'login_refused' ? null : row.sync,
    };
    return <StatusLine menu now={now} snap={other} fallbackZone={p.config?.timezone || null} />;
  };
  return (
    <div className="pm-list" role="none">
      {groups.map(g => (
        <div key={g.plants[0].plant_id} role="group" aria-label={groups.length > 1 && g.login ? g.login : 'Plants'}>
          {groups.length > 1 && g.login && <div className="pm-login" aria-hidden="true">{g.login}</div>}
          {g.plants.map(row => {
            const p = plants.find(x => x.id === row.plant_id);
            if (!p) {
              return (
                <button key={row.plant_id} type="button" role="menuitem" className="pm-stopped"
                        onClick={() => { setOpen(false); onStopped && onStopped(); }}>
                  <span className="tick" aria-hidden="true" /><span className="nm">{plantLabel(row)}</span>
                  <span className="pm-state">{deleting.includes(row.plant_id) ? AT.deletingWord : <><LockIcon />{AT.lockedWord}</>}</span>
                </button>
              );
            }
            return (
              <button key={p.id} type="button" role="menuitemradio" aria-checked={p.id === plantId}
                      onClick={() => { setOpen(false); if (p.id !== plantId) onPlant(p.id); }}>
                <span className="tick" aria-hidden="true">{p.id === plantId ? '✓' : ''}</span><span className="nm">{plantLabel(p)}{setupLine(me, p)}</span>
                {status(p)}
              </button>
            );
          })}
        </div>
      ))}
    </div>
  );
}

// The person: avatar, name and plant count in the sidebar; the avatar alone in a phone's
// header. A dead SunSynk login or a payment to make puts a red dot on the avatar and on
// Settings. alert: what needs doing, in words (AccountText.accountAlert), or null.
function AccountMenu({ user, plantCount, paused, alert, onSettings, active, variant }) {
  const [open, setOpen, ref] = usePopover();
  // plantCount is null while the plants load: the row shows, its count shimmers
  const sub = alert ? alert : plantCount == null ? '' : plantCount + (plantCount === 1 ? ' plant' : ' plants') + (paused ? ', paused' : '');
  return (
    <div className={'acct acct-' + variant} ref={ref}>
      <button type="button" className={'acct-btn' + (alert ? ' needs' : '')} aria-haspopup="menu" aria-expanded={open}
              aria-current={active ? 'page' : undefined} onClick={() => setOpen(o => !o)}
              aria-label={'Account menu' + (alert ? '. ' + alert : '')}>
        <span className="avatar" aria-hidden="true">{user.initials}</span>
        {variant === 'rail' && <span className="who" aria-hidden="true"><b>{user.name}</b><span className={alert ? 'bad' : ''} style={sub ? undefined : { position: 'relative' }}>{sub || <>{'\u00a0'}<Skeleton as="span" w={52} h={11} r={6} style={{ position: 'absolute', left: 0, top: 2 }} /></>}</span></span>}
      </button>
      {open && (
        <MenuList className="acct-menu" label="Account">
          <div className="menu-email">{user.email}</div>
          {/* Settings left the page list for here (SOLAR-224); Account, Billing and Plant are
              one Settings area since SOLAR-250 */}
          <button type="button" onClick={() => { setOpen(false); onSettings(); }}>
            <Icon id="settings" />Settings
            {alert && <span className="dot" aria-label={alert} />}
          </button>
          <button type="button" onClick={() => { setOpen(false); openFeedback(); }}>
            <Icon id="feedback" />Send feedback
          </button>
          <hr />
          <SignOutButton className="menu-signout"><Icon id="signout" />Sign out</SignOutButton>
        </MenuList>
      )}
    </div>
  );
}

// "Send feedback" (SOLAR-428): a message and an optional screenshot, emailed to hello@ with
// reply-to the user (0179). The screenshot is shrunk here to a JPEG under 1 MB, so a phone's
// full-size photo still goes; it travels only in the email, never stored.
const openFeedback = () => { const close = mountNode(<FeedbackDialog onClose={() => close()} />); };
// The PostHog id of a browser error reported in the last 2 minutes (config.js), if any.
const recentErrorId = () => (window.lastErrorId && Date.now() - window.lastErrorId.at < 120000 ? window.lastErrorId.id : null);
async function shrinkShot(file) {
  const img = await createImageBitmap(file);
  const s = Math.min(1, 1600 / Math.max(img.width, img.height));
  const c = document.createElement('canvas');
  c.width = Math.round(img.width * s); c.height = Math.round(img.height * s);
  c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
  for (const q of [0.85, 0.7, 0.5]) {
    const blob = await new Promise((r) => c.toBlob(r, 'image/jpeg', q));
    if (blob && blob.size < 1e6) return await new Promise((ok, no) => {
      const fr = new FileReader();
      fr.onload = () => ok(String(fr.result).split(',')[1]); fr.onerror = no; fr.readAsDataURL(blob);
    });
  }
  throw new Error('too big');
}
function FeedbackDialog({ onClose }) {
  const { useState } = React;
  const [msg, setMsg] = useState('');
  const [shot, setShot] = useState(null); // { name, data }
  const [busy, setBusy] = useState(false);
  const fileRef = React.useRef(null);
  const { bad, flag, edited } = useFieldErrors();
  const pick = async (e) => {
    const f = e.target.files?.[0];
    e.target.value = '';
    if (!f) return;
    try { setShot({ name: f.name, data: await shrinkShot(f) }); edited('fb-shot'); }
    catch { flag({ 'fb-shot': 'Couldn’t read that image' }); }
  };
  const submit = async (e) => {
    e.preventDefault();
    if (!msg.trim()) return flag({ 'fb-msg': 'Write a message' });
    setBusy(true);
    try {
      const page = new URLSearchParams(location.search).get('tab') || 'home';
      await sendFeedback(msg, page, shot?.data ?? null);
      window.track('feedback_sent_done', { page, image: !!shot });
      onClose();
      toast('Feedback sent');
    } catch (ex) {
      toast(/feedback limit/.test(ex.message) ? 'You’ve sent 10 today. Try again tomorrow.' : 'Not sent. Try again.', { error: true });
    } finally {
      setBusy(false);
    }
  };
  return (
    <Dialog keep busy={busy} label="Send feedback" onClose={onClose}>
      <div className="confirm-title">Send feedback</div>
      <form className="conn-form link-form" onSubmit={submit} noValidate aria-busy={busy}>
        <div className="field">
          <FieldLabel id="fb-msg" label="Message" error={bad['fb-msg']} />
          <textarea id="fb-msg" className="input fb-msg" rows={5} maxLength={4000} autoFocus value={msg}
                    onChange={(e) => { setMsg(e.target.value); edited('fb-msg'); }} {...invalidProps('fb-msg', bad['fb-msg'])} />
        </div>
        <div className="field fb-shot">
          {shot
            ? <><span className="fb-shot-name">{shot.name}</span><button type="button" className="ghost-btn" onClick={() => setShot(null)} disabled={busy}>Remove</button></>
            : <button type="button" className="ghost-btn" onClick={() => fileRef.current.click()} disabled={busy}>Add screenshot</button>}
          <input ref={fileRef} type="file" accept="image/*" hidden onChange={pick} />
          {bad['fb-shot'] && <span className="field-err" role="alert">{bad['fb-shot']}</span>}
        </div>
        <div className="conn-form-actions">
          <button type="button" className="ghost-btn" onClick={onClose} disabled={busy}>Cancel</button>
          <BusyButton type="submit" className="save-btn" busy={busy} busyText="Sending…">Send</BusyButton>
        </div>
      </form>
    </Dialog>
  );
}

function Sidebar({ tabs, tab, onTab, account, steps }) {
  return (
    <aside className="rail">
      <div className="rail-logo"><span className="sun" aria-hidden="true" /><span className="app-name">Prince Solar Hub</span></div>
      <nav className="nav" aria-label="Pages">
        {tabs.map(t => (
          <button key={t.id} type="button" aria-current={tab === t.id ? 'page' : undefined}
                  onClick={onTab && (() => onTab(t.id))} disabled={!onTab}>
            <Icon id={t.id} /><span className="t">{t.label}</span>
          </button>
        ))}
        {steps && steps('rail')}
      </nav>
      {account && <AccountMenu {...account} variant="rail" />}
    </aside>
  );
}

// A sheet up from the bottom of a phone. A tap on the dimmed page or Escape closes it; focus
// goes into it on open, unless something inside took it first, and back to `opener` (a
// selector) on Escape. `label` makes the panel the dialog; leave it out when the content is one.
function Sheet({ label, onClose, opener, className = '', children }) {
  const ref = useRef(null);
  useEffect(() => { if (!ref.current.contains(document.activeElement)) ref.current.querySelector('button')?.focus(); }, []);
  useEscape(true, () => { onClose(); opener && document.querySelector(opener)?.focus(); });
  return (
    <div className={'sheet' + (className ? ' ' + className : '')} onClick={e => { if (e.target === e.currentTarget) onClose(); }}>
      <div className="sheet-panel" ref={ref} {...(label ? { role: 'dialog', 'aria-label': label } : {})}>
        <div className="sheet-grip" aria-hidden="true" />
        {children}
      </div>
    </div>
  );
}

// Phone: at most five slots. Settings opens from the account menu (SOLAR-224). More than
// five pages (App's six, with Plant settings): the first four, then More, which opens a
// sheet with the rest.
function PhoneBar({ tabs, tab, onTab }) {
  const [more, setMore] = useState(false);
  const [moreShown, moreLeaving] = useExit(more);
  const split = tabs.length > 5;
  const bar = split ? tabs.slice(0, 4) : tabs;
  const rest = split ? tabs.slice(4) : [];
  const go = (id) => { setMore(false); onTab && onTab(id); };
  const slot = (t) => (
    <button key={t.id} type="button" aria-current={tab === t.id ? 'page' : undefined} onClick={() => go(t.id)} disabled={!onTab}>
      <Icon id={t.id} /><span>{t.label}</span>
    </button>
  );
  return (
    <>
      <nav className="phonebar" aria-label="Pages">
        {bar.map(slot)}
        {split && (
          <button type="button" className={'bar-more' + (rest.some(t => t.id === tab) ? ' on' : '')} aria-expanded={more} aria-haspopup="dialog"
                  onClick={() => setMore(m => !m)} disabled={!onTab}>
            <Icon id="more" /><span>More</span>
          </button>
        )}
      </nav>
      {moreShown && <Sheet label="More pages" className={moreLeaving ? 'leaving' : ''} onClose={() => setMore(false)} opener=".phonebar .bar-more">{rest.map(slot)}</Sheet>}
    </>
  );
}

// ---- Notifications (SOLAR-244, SOLAR-327) ------------------------------------
// A bell in the header with the unread count. It opens the alerts of the last 30 days
// (api_alerts): a panel under the bell, a full page on a phone. Closing it marks what it
// showed as read. One row per event, opening nothing (SOLAR-727). The full page (SOLAR-327) went
// in SOLAR-598.

function notifDay(day) {
  const today = plantToday();
  if (day === today) return 'Today';
  if (day === shiftDate(today, -1)) return 'Yesterday';
  return dayText(day);
}

// Account notices (SOLAR-641): AccountText.notices from the account's state, the same words as
// its emails: a failed payment, plants to choose, the free week's price and its last days, a
// booked cancel's last days. Each leads the bell's Today and is a card on Live. act: { pay,
// plans, choose, billing } from App. The icon is the kind's.
const NOTICE_ICON = { past_due: 'card', must_choose: 'power', trial: 'clock', trial_ends_soon: 'clock', cancel_soon: 'calendar', free_ends_soon: 'clock' };

// Use the catalog unchanged for complete payments, including dispute details.
// If a field is absent, keep the action and say only what the account confirms.
function livePayment(n, acct) {
  const bill = acct.due_bill;
  if (n.kind === 'owed') return bill?.amount_minor != null ? n.body
    : 'Your bank took back a payment in a dispute. Pay it before you choose a plan.';
  const minor = bill?.amount_minor ?? acct.amount_due_minor;
  if (minor != null && acct.plan_ends_at) return n.body;
  const amount = AT.money(minor, bill?.currency ?? acct.currency, acct.locale);
  const by = AT.day(acct, acct.plan_ends_at);
  const dispute = bill?.kind === 'owed' ? `Your bank took back ${amount || 'a payment'} in a dispute. ` : '';
  return dispute + ['Pay', amount, by && 'by ' + by, 'to keep your readings.'].filter(Boolean).join(' ');
}

// Only Live uses the shorter wording. Keep cancellation exceptions (continued
// free coverage or retained history) and the account's actual monthly price.
function liveBanner(n, acct, phone = false) {
  let title = n.short || n.title, button = n.button;
  const icon = { must_choose: 'plants', free_ends_soon: 'calendar', owed: 'card' }[n.kind];
  let body = n.body;
  if (n.kind === 'past_due' || n.kind === 'owed') body = livePayment(n, acct);
  if (n.kind === 'must_choose') {
    body = phone ? 'Readings are paused until you choose.' : 'Nothing is read until you choose.';
    if (phone && acct.places === 1) button = 'Choose plant';
  }
  if (phone && n.kind === 'cancel_soon') {
    button = 'Manage plan';
    if (!acct.free_after && acct.if_cancelled_delete_at && acct.cancel_at) {
      body = 'Readings stop then.';
      if (Number.isInteger(acct.retention_days) && acct.retention_days > 0) {
        const days = AT.forms(acct.retention_days, { one: '1 day', many: '{n} days' });
        body += ` We keep your history for ${days}.`;
      }
    }
  }
  if (['trial', 'trial_ends_soon', 'free_ends_soon'].includes(n.kind)) {
    const price = acct.prices.find(p => p.plan === acct.fit_all_plan && p.interval === 'month');
    const fit = price?.name && price.currency && price.amount_minor != null ? AT.fitLine(acct) : null;
    if (phone) button = 'View plans';
    const end = phone && n.kind !== 'free_ends_soon' && AT.weekday(acct, acct.trial_ends_at).replace(/^([A-Za-z]+) /, '$1, ');
    if (n.kind === 'trial') {
      const count = Number.isInteger(acct.places) && acct.places > 0
        ? AT.forms(acct.places, { one: '1 plant', many: '{n} plants' }) : null;
      body = count && `Your free week covers ${count}.`;
      if (end && count) {
        title = `Free for ${count}`;
        body = `Your trial ends ${end}.`;
      }
    } else if (n.kind === 'trial_ends_soon') {
      if (end) title = `Free week ends ${end}`;
      body = 'Choose a plan to keep your readings.';
    } else body = 'Readings, alerts and reports stop then.';
    body = [body, fit && fit + '.'].filter(Boolean).join(' ');
  }
  if (phone) {
    const reminder = ['trial', 'trial_ends_soon', 'must_choose'].includes(n.kind);
    return { icon: reminder ? 'clock' : 'alert', tone: reminder ? 'info' : n.tone, title, body, button };
  }
  return { icon: icon || NOTICE_ICON[n.kind] || 'calendar', title, body, button };
}

function acctNotices(acct, act) {
  if (!acct) return [];
  return AT.notices(acct).map(n => ({ ...n, id: n.kind, read: true, banner: true, icon: NOTICE_ICON[n.kind] || 'calendar',
    live: liveBanner(n, acct), phone: () => liveBanner(n, acct, true),
    act: (where) => { window.track('notice_action_done', { kind: n.kind, where }); act[n.action](); } }));
}

// A notice to act on (SOLAR-384, SOLAR-878): one look for every notice in the page column,
// the strip's and billing's alike. A round tinted icon, the title and one muted line, the
// buttons on the right (under the words on a narrow card). tone: bad, warn or info. short: the
// title on a narrow card, bodyShort its line. acts: [[label, onClick]], the last one the solid
// neutral button, so a fault never wears the solar green. No body: a slim one-line note.
// onClose: the ×, kept by the caller.
function NoticeCard({ tone, icon, title, short, body, bodyShort, acts = [], onClose }) {
  const two = (long, brief) => brief ? <><span className="nc-long">{long}</span><span className="nc-short">{brief}</span></> : long;
  return (
    <div className={'notice-card ' + tone + (body ? '' : ' slim') + (onClose ? ' closable' : '')} role={tone === 'bad' ? 'alert' : 'status'}>
      {icon && <span className="nc-badge"><Icon id={icon} /></span>}
      <div className="nc-text">
        <b>{two(title, short)}</b>
        {body && <p>{two(body, bodyShort)}</p>}
      </div>
      {acts.length > 0 && <span className="nc-acts">{acts.map(([label, fn], i) =>
        <button key={label} type="button" className={i === acts.length - 1 ? 'nc-main' : 'ghost-btn'} onClick={fn}>{label}</button>)}</span>}
      {onClose && <button type="button" className="notice-x" aria-label="Close" onClick={onClose}><Icon id="close" /></button>}
    </div>
  );
}
export { NoticeCard };

// The billing cards, at the top of Live (SOLAR-212, SOLAR-577); a red one (a payment to make) on
// every page (SOLAR-878). The bell lists them all on every page. A card's close is kept on this device, for that one deletion date.
const NOTICE_CLOSED = 'synsynk.noticeClosed';
const WEEK_CARDS = { trial: 'price', trial_ends_soon: 'ends_soon' };
const weekCardsSeen = new Set();
function usePhoneLive(tab) {
  const [media] = useState(() => window.matchMedia('(max-width: 599px)'));
  const [phone, setPhone] = useState(media.matches);
  useEffect(() => {
    const update = () => setPhone(media.matches);
    media.addEventListener('change', update);
    update();
    return () => media.removeEventListener('change', update);
  }, [media]);
  return phone && tab === 'live';
}

// One record per kind. null means resolved, undefined means no reliable update.
// Keep a session fallback when browser storage is unavailable or full.
const localOverrides = new Map();
function readDismissal(key) {
  if (localOverrides.has(key)) return localOverrides.get(key);
  try { return localStorage.getItem(key); } catch { return null; }
}
function writeDismissal(key, value) {
  try {
    if (value === null) localStorage.removeItem(key);
    else localStorage.setItem(key, value);
    if (localStorage.getItem(key) === value) localOverrides.delete(key);
    else localOverrides.set(key, value);
  } catch { localOverrides.set(key, value); }
}
function useDismissals(userId, plantId, events) {
  const [, refresh] = useState(0);
  const temporary = useRef(new Map());
  const scoped = !!userId && plantId !== undefined;
  const read = key => scoped ? readDismissal(key) : temporary.current.get(key);
  const write = (key, value) => scoped ? writeDismissal(key, value) : temporary.current.set(key, value);
  const key = kind => 'synsynk.live.' + JSON.stringify([userId, plantId, kind]);
  const hidden = kind => !!events[kind] && read(key(kind)) === events[kind];
  useEffect(() => {
    for (const [kind, event] of Object.entries(events)) {
      if (event === undefined) continue;
      const saved = read(key(kind));
      if (saved && saved !== event) write(key(kind), null);
    }
  });
  return { hidden, dismiss: kind => {
    write(key(kind), events[kind]);
    refresh(n => n + 1);
    window.track('notice_closed', { kind });
  } };
}

function BillCards({ notices, tab, userId, acct }) {
  const mobileLive = usePhoneLive(tab);
  // A retry, countdown or price change is still the same bill. Keep a dismissal
  // while payment is being checked even if the notice temporarily disappears.
  const payment = String(acct?.due_bill?.id || acct?.due_bill?.taken_at || acct?.past_due_since || acct?.plan_ends_at || 'due');
  const events = acct?.state ? {
    trial: null, trial_ends_soon: null, free_ends_soon: null, cancel_soon: null, must_choose: null,
    past_due: acct.state === 'past_due' ? undefined : null,
    owed: acct.owed_minor > 0 ? undefined : null,
  } : {};
  const identity = {
    trial: acct?.trial_ends_at, trial_ends_soon: acct?.trial_ends_at,
    free_ends_soon: acct?.free_until, cancel_soon: acct?.cancel_at,
    past_due: payment, owed: payment,
    must_choose: acct?.plants?.map(p => p.plant).sort().join(','),
  };
  for (const { kind } of notices) events[kind] = String(identity[kind] || kind);
  const { hidden, dismiss } = useDismissals(userId, null, events);
  const [closed, setClosed] = useState(() => { try { return localStorage.getItem(NOTICE_CLOSED); } catch (e) { return null; } });
  const close = (n) => {
    window.track('notice_closed', { kind: n.kind });
    try { localStorage.setItem(NOTICE_CLOSED, n.closable); } catch (e) { /* private mode: closed until reload */ }
    setClosed(n.closable);
  };
  const shown = notices.filter(n => n.banner && (tab === 'live' || n.tone === 'bad') &&
    (mobileLive ? !hidden(n.kind) : !n.closable || n.closable !== closed));
  // once a session for each free-week card
  useEffect(() => { shown.forEach(n => { if (WEEK_CARDS[n.kind] && !weekCardsSeen.has(n.kind)) {
    weekCardsSeen.add(n.kind); window.track('free_week_card_shown', { stage: WEEK_CARDS[n.kind] }); } }); });
  if (!shown.length) return null;
  return (
    <div className={'notice-cards bill' + (tab === 'live' ? ' live-notices' : '')}>
      {shown.map(n => {
        const card = mobileLive ? n.phone() : tab === 'live' ? n.live : n;
        return <NoticeCard key={n.kind} {...card} tone={card.tone || n.tone}
          acts={[[card.button, () => n.act('banner')]]} onClose={mobileLive ? () => dismiss(n.kind) : n.closable ? () => close(n) : undefined} />;
      })}
    </div>
  );
}

// The strip (SOLAR-872): a NoticeCard at the top of the page column (SOLAR-878), something the
// owner must act on, or the grid off, on every page. One at a time, the first that applies: the sign-in stopped (Reconnect), the plant
// gone from the brand (Open Plants), the server's two grid questions (plants.now_build), then an
// outage. A viewing admin (view) gets the words without the buttons. The questions show on data
// pages only (ask): answering reloads the plant, which would wipe unsaved Plant settings edits.
// G3: the grid on for 7 days straight while "Uses the grid" is off: Turn on sets the setting,
// Keep off keeps it off and the question does not come back.
// SOLAR-796: the grid off for a day: I switched it off (Uses the grid off, off-grid at once) or
// Power cut (it stays Grid off until the server asks again).
function HeadStrip({ userId, tab, snap, plantId, view, ask, ownCut, onDone, onReconnect, onPlants }) {
  const mobileLive = usePhoneLive(tab);
  const st = snap?.state || {}, g = st.grid || {};
  const outage = String(g.since || 'outage');
  const question = g.askOff ? 'askOff' : g.askBack && g.askBackDays != null ? 'askBack' : null;
  const fault = ['login_refused', 'plant_gone'].includes(st.reason) ? st.reason : null;
  // Missing snapshots and unknown grid readings do not end an incident.
  const gridKnown = g.now === 'on' || g.now === 'off' || g.kind === 'off_grid';
  const recovered = !snap?.fetchFailed && !st.fetching && (st.status === 'live' || st.reason === 'reconnected');
  // Never use snap.updated (the refresh time) to identify a disconnection.
  const last = String(st.detail?.lastAt || st.lastTs || snap?.lastReading?.getTime() / 1000 || 'unknown');
  const { hidden, dismiss } = useDismissals(userId, plantId ?? undefined, snap?.state ? {
    login_refused: fault === 'login_refused' ? last : recovered ? null : undefined,
    plant_gone: fault === 'plant_gone' ? last : recovered ? null : undefined,
    askOff: g.askOff ? outage : gridKnown ? null : undefined,
    askBack: g.askBack ? String(g.since || 'back') : gridKnown ? null : undefined,
    gridOff: g.gridOff ? outage : gridKnown ? null : undefined,
  } : {});
  // A late save must not hide, reload or report errors for a different question.
  const scope = JSON.stringify([userId, plantId, question, question && outage]);
  const [gone, setGone] = useState(null);
  const pending = useRef(null);
  React.useLayoutEffect(() => {
    setGone(null);
    return () => { pending.current = null; };
  }, [scope]);
  if (!snap) return null;
  const answer = (patch, props) => {
    const request = {};
    pending.current = request;
    setGone(scope);
    savePlantConfig(plantId, patch)
      .then(() => {
        if (pending.current !== request) return;
        window.track('grid_ask_answered_done', props);
        onDone();
      })
      .catch(() => {
        if (pending.current !== request) return;
        setGone(null);
        toast('Couldn’t save. Try again.', { error: true });
      });
  };
  const later = (props) => answer({ grid_ask_at: new Date().toISOString() }, props);
  const go = (kind, fn) => () => { window.track('head_strip_action_done', { kind }); fn(); };
  const brand = st.brand || 'Your inverter cloud';
  // SOLAR-893: when it stopped and that the gap gets filled: "at 12:58", "yesterday 12:58", "on 8 Dec, 12:58";
  // no zone ("—"): no time
  const cutLast = st.reason === 'login_refused' ? plantStatus(snap).last : null;
  const cutAt = cutLast && readAgo(cutLast.getTime()) !== '—' ? readAgo(cutLast.getTime()) : null;
  const asking = ask && gone !== scope && question;
  const kind = fault || asking || (g.gridOff && 'gridOff');
  // Only actionable questions bypass saved dismissals, including after a role change.
  const decision = !view && (kind === 'askOff' || kind === 'askBack');
  const closable = mobileLive && !decision;
  if (!kind || (closable && hidden(kind))) return null;
  const s = st.reason === 'login_refused'
    ? { tone: 'bad', icon: 'alert', title: `${brand} disconnected` + (cutAt ? (/^\d\d:\d\d$/.test(cutAt) ? ' at ' : cutAt.startsWith('yesterday') ? ' ' : ' on ') + cutAt : ''),
        // SOLAR-925: Reconnect only for an own login Settings can reconnect; a shared plant comes through
        // our own login, so the owner has nothing to do (words as the share_down email's, text.ts)
        body: ownCut ? 'Reconnect to restart readings. We\'ll add back missed readings where we can.' : 'Readings start again on their own. We\'ll add back missed readings where we can.',
        acts: ownCut ? [['Reconnect', go('reconnect', onReconnect)]] : [] }
    : st.reason === 'plant_gone'
    ? { tone: 'bad', icon: 'alert', title: `This plant is no longer on your ${st.brand || 'inverter cloud'} account`, body: 'Readings stopped.', acts: [['Open Plants', go('plants', onPlants)]] }
    : asking === 'askOff'
    ? { tone: 'warn', icon: 'plugOff', title: 'The grid has been off for a day', body: 'Did you switch it off, or is it a power cut?',
        acts: [['Power cut', () => later({ ask: 'off', on: true })], ['I switched it off', () => answer({ has_grid: false }, { ask: 'off', on: false })]] }
    : asking === 'askBack'
    ? { tone: 'info', icon: 'plug', title: `The grid has been on for ${g.askBackDays} days`, body: 'Set Connected to the grid back to Yes? Grid emails start again.',
        acts: [['Keep off', () => later({ ask: 'back', on: false })], ['Turn on', () => answer({ has_grid: true }, { ask: 'back', on: true })]] }
    : g.gridOff
    ? { tone: 'warn', icon: 'plugOff', title: g.since ? 'Grid off since ' + readAgo(g.since * 1000) : 'Grid off' }
    : null;
  if (!s) return null;
  return (
    <div className={'notice-cards strip' + (tab === 'live' ? ' live-notices' : '')}>
      <NoticeCard tone={s.tone} icon={s.icon} title={s.title} body={s.body} acts={view ? [] : s.acts}
        onClose={closable ? () => dismiss(kind) : undefined} />
    </div>
  );
}

// disabled: the loading header holds its place, dimmed (SOLAR-248)
function NotifBell({ data, pinned = [], multi, onOpen, onSeen, onSettings, disabled }) {
  const [open, setOpen, ref] = usePopover();
  const [onlyUnread, setOnlyUnread] = useState(false);
  const shown = useRef(null);
  useEffect(() => { if (open) onOpen(); }, [open]);
  // what the open list showed unread, billing notices too (SOLAR-465); read once it closes,
  // so the dots stay while it's open
  useEffect(() => { if (open) shown.current = pinned.filter(n => !n.read).map(n => n.id)
    .concat((data?.items || []).filter(it => !it.read).flatMap(it => it.ids || [it.id])); }, [open, data]);
  useEffect(() => {
    if (open || !shown.current) return;
    if (shown.current.length) onSeen(shown.current);
    shown.current = null;
  }, [open]);
  // a billing notice counts until it's seen (SOLAR-465)
  const unread = data?.unread || 0;
  const close = () => setOpen(false);
  const items = data?.items;
  return (
    <div className="bell" ref={ref}>
      <button type="button" className="bell-btn" aria-haspopup="dialog" aria-expanded={open} onClick={() => setOpen(o => !o)} disabled={disabled}
              aria-label={'Notifications' + (unread ? ', ' + unread + ' unread' : '')}>
        <Icon id="bell" />{unread > 0 && <span className="bell-count mono" aria-hidden="true">{unread > 99 ? '99+' : unread}</span>}
      </button>
      {open && (
        <div className="notif-panel" role="dialog" aria-label="Notifications">
          <div className="nl-head">
            <button type="button" className="nl-back" aria-label="Back" onClick={close}><Icon id="back" /></button>
            <h2>Notifications{unread > 0 && <span className="nl-count mono">{unread > 99 ? '99+' : unread}</span>}</h2>
            <label className="nl-only">Unread
              <Switch on={onlyUnread} label="Unread only" onChange={(on) => { setOnlyUnread(on); window.track('alerts_unread_filter_done', { on }); }} />
            </label>
            <button type="button" className="nl-gear" aria-label="Notification settings" onClick={() => { close(); onSettings(); }}><Icon id="settings" /></button>
          </div>
          {/* only the list scrolls: the head stays, so the scroll bar runs between them (SOLAR-390) */}
          <div className="nl-scroll">
          {/* one list (SOLAR-353): billing notices lead Today, above its alerts */}
          {shownItems(pinned, onlyUnread).length > 0 && <div className="nl-day">Today</div>}
          {shownItems(pinned, onlyUnread).length > 0 && <div className="nl-list"><NoticeRows pinned={shownItems(pinned, onlyUnread)} onAct={n => { close(); n.act('list'); }} /></div>}
          {items && !shownItems(items, onlyUnread).length && !shownItems(pinned, onlyUnread).length && (
            <div className="nl-empty">
              <span className="nl-glyph g-readings"><Icon id="bell" /></span>
              <b>{onlyUnread && items.length ? 'No unread notifications' : 'No notifications'}</b>
            </div>
          )}
          {items && shownItems(items, onlyUnread).length > 0 && <NotifRows items={shownItems(items, onlyUnread)} multi={multi} from={shownItems(pinned, onlyUnread).length ? plantToday() : null} />}
          </div>
        </div>
      )}
    </div>
  );
}

// Billing notices (SOLAR-212) with their buttons, as the bell list shows them.
function NoticeRows({ pinned, onAct }) {
  return pinned.map(n => (
    <div key={n.kind} className={'nl-card nl-pin' + (n.read ? '' : ' unread')}>
      <span className={'nl-glyph g-' + (n.tone || 'readings')}><Icon id={n.icon} />{!n.read && <span className="nl-dot" aria-label="Unread" />}</span>
      <span className="nl-title">{n.title}</span>
      {n.body && <span className="nl-body">{n.body}</span>}
      <span className="nl-act-wrap"><button type="button" className="nl-act" onClick={() => onAct(n)}>{n.button}</button></span>
    </div>
  ));
}

// The bell's alerts under day headings, one row per event (SOLAR-727): the part's icon in a round
// tile, with a tick when something came back or ended and a cross when it stopped or started; the
// plant on a small line of its own above the title (two or more plants, not on brand-down and
// sign-in alerts, which are not one plant), the time right; the title, then what happened.
// Unread: the row shaded and the title bold. A row opens nothing.
// from: the day whose heading is already above (the bell's Today over its notices).
const ACCOUNT_ALERT = /^(brand_|needs_relink|relinked)/;
const ALERT_ICON = (it) => it.kind.startsWith('grid_') ? 'grid'
  : it.kind.startsWith('string_') ? 'panel'
  : /^(batt_|bank_|battery_)/.test(it.kind) ? 'battery'
  : ACCOUNT_ALERT.test(it.kind) ? 'plug'
  : it.data?.inverter ? 'inverters' : 'live';
const alertEnded = (kind) => kind === 'relinked' || kind.endsWith('_back');
const shownItems = (items, onlyUnread) => onlyUnread ? items.filter(it => !it.read) : items;
function NotifRows({ items, multi, from = null }) {
  const groups = [];
  items.forEach(it => {
    if (!groups.length || it.day !== groups[groups.length - 1].day) groups.push({ day: it.day, rows: [] });
    groups[groups.length - 1].rows.push(it);
  });
  return groups.map((g, gi) => (
    <React.Fragment key={g.day + gi}>
      {g.day !== from && <div className="nl-day">{notifDay(g.day)}</div>}
      <ul className="nl-rows">{g.rows.map(it => {
        const ended = alertEnded(it.kind);
        const plant = multi && !ACCOUNT_ALERT.test(it.kind) ? (it.plantName || 'Plant ' + it.plant) : null;
        // unread: a dot before the time, so every time keeps the right edge (SOLAR-944)
        const time = <span className="nl-time mono">{!it.read && <i className="nl-new" role="img" aria-label="Unread" />}{it.time}</span>;
        return (
          <li key={it.id} className={'nl-row' + (it.read ? '' : ' unread')}>
            <span className="nl-icon"><Icon id={ALERT_ICON(it)} />
              <span className={'nl-badge ' + (ended ? 'ended' : 'started')} role="img" aria-label={ended ? 'Ended' : 'Started'}><Icon id={ended ? 'tick' : 'close'} /></span>
            </span>
            <span className="nl-text">
              {plant && <span className="nl-top"><span className="nl-plant">{plant}</span>{time}</span>}
              <span className="nl-top"><span className="nl-title">{it.title}</span>{!plant && time}</span>
              {it.body && <span className="nl-body">{it.body}</span>}
            </span>
          </li>
        );
      })}</ul>
    </React.Fragment>
  ));
}

// The plant's state on one small line under its name (SOLAR-872): the word, coloured, then what it
// adds after a dot: how old, which inverters, or what is being fetched. Only that second part
// shortens with "…". No connection, couldn't refresh and reconnected are said here too; a stopped
// sign-in, a removed plant and the grid off are the strip's (HeadStrip).
function HeaderStatus({ snap, idleWord, err }) {
  return <StatusLine snap={snap} idleWord={idleWord} err={err} now={useNow(15000)} />;
}

// Inside a menu button use plain text spans, without extra live regions or focus stops.
function StatusLine({ snap, idleWord, err, now, menu = false, fallbackZone = plantNow.tz }) {
  const Tag = menu ? 'span' : 'div';
  const role = menu ? undefined : 'status';
  if (!snap) {
    // the server isn't answering: say so plainly, not the Postgres or JWT string behind it
    const tone = err ? 'offline' : 'idle';
    return (
      <Tip as={Tag} className={'status below status-' + tone} text={err && !menu ? 'Can’t reach the server. Retrying every minute.' : null} role={role}>
        {!err && <span className="sync-arc" aria-hidden="true" />}
        <StatusBits word={err ? 'No connection' : idleWord + '…'} />
        {err && <span className="status-age"><span className="status-sep" aria-hidden="true">·</span>Retrying</span>}
      </Tip>
    );
  }
  const s = plantStatus(snap, now, fallbackZone);
  const sync = syncProgress(snap.sync), pct = sync == null ? null : Math.round(100 * sync);
  // Reconnected, Couldn't refresh and Sign-in stopped come from plantStatus, so fullscreen and the menu say the same
  const { tone, word } = s;
  const st = snap.state || {};
  // a refill queued or running (D5); the first 60 days' import says Loading history instead
  const refill = sync == null && !!st.fetching;
  // a fresh reconnect's first reading comes first; history and gap fills wait for it (SOLAR-899)
  const more = s.waiting ? s.detail : sync != null ? <><span className="sync-arc" aria-hidden="true" />Loading history <span className="mono">{pct}%</span></>
    : refill ? <><span className="sync-arc" aria-hidden="true" />Filling in gaps</>
    : s.detail;
  // no hover box: the line already says how old the reading is (SOLAR-876)
  return (
    <Tag className={'status status-' + tone} role={role}>
      {(s.none || s.waiting) && <span className="sync-arc" aria-hidden="true" />}
      <StatusBits word={word} />
      {more && <span className="status-age"><span className="status-sep" aria-hidden="true">·</span>{more}</span>}
    </Tag>
  );
}


// First steps (SOLAR-170): a new plant's rate, grid and battery, one at a time, from a
// card in the sidebar (docked above the bottom bar on a phone). A step is done once its
// setting is in plant_config, the same columns Settings edits. The reserve starts at 20, so
// it counts once confirmed here or changed; the confirmation is on the plant too
// (battery_reserve_confirmed, SOLAR-247). Hidden is the user's, kept in prefs per plant,
// so it follows the user to every device; no step means no card.
// why: the line under each question in the pop-up, what the value shows (SOLAR-962, words signed 13 Dec)
// q: the setup pop-up's question (SOLAR-963); order: the pop-up's
const STEPS = {
  grid: { title: 'Grid connection', q: 'Are you connected to the grid?', how: 'Choose No only if you have no grid supply.' },
  rate: { title: 'Electricity rate', q: 'What do you pay per unit?', how: 'What you pay per unit.', ph: '0.00' },
  // the Exported tiles' switch (show_export, empty until answered); Yes asks the export rate next (Brynne, 19 Dec)
  exports: { title: 'Export', q: 'Do you export to the grid?', how: '' },
  // what the grid pays for power sent to it (Brynne, 19 Dec)
  export: { title: 'Export rate', q: 'What are you paid per unit you export?', how: 'What you’re paid per unit.', ph: '0.00' },
  // asked of everyone until answered; No skips size and reserve (SOLAR-1057)
  battery: { title: 'Battery', q: 'Do you have a battery?', how: '' },
  size: { title: 'Battery size', q: 'How big is your battery?', how: 'On the battery’s label.' },
  reserve: { title: 'Battery reserve', q: 'Where does your battery stop?', how: 'The % your battery stops at.', ph: '0' },
  // the panel size (system_kwp) is the answer: empty not asked, 0 none; Yes asks the size next (Brynne, 19 Dec)
  solar: { title: 'Solar panels', q: 'Do you have solar panels?', how: '' },
  panels: { title: 'Panel size', q: 'How many solar panels do you have?', how: 'On the panel’s label.' },
};
// Settings shows the same titles and lines; empty boxes show the number's shape, not a sample (SOLAR-400)
export { STEPS };
// The marks hold the plant's linkedAt (0097): a plant removed and added again keeps its id
// but gets a new link, so marks from before the re-add are dropped and it starts fresh.
const stepMarks = (me, plant) => {
  const raw = (me?.prefs?.firstSteps || {})[plant.id] || {};
  return raw.at === (plant.linkedAt ?? undefined) ? raw : {};
};
// on the grid: the owner's answer once given, else what the readings say (api_me's usesGrid)
const usesGrid = (c) => c.features_source === 'user' ? c.has_grid !== false : c.usesGrid !== false;
function firstSteps(me, plantId) {
  const plant = (me?.plants || []).find(p => p.id === plantId);
  // an admin's view of another person's plant (SOLAR-425): its setup is its owner's
  if (!plant || plant.view) return null;
  const c = plant.config || {};
  const mine = stepMarks(me, plant);
  // finished once, finished for good: clearing a setting later does not bring the card back;
  // only the battery and export questions, added later (SOLAR-1057), are still asked once
  if (mine.done) {
    const steps = [!c.battery_by_owner && { id: 'battery', done: false },
      usesGrid(c) && c.show_export == null && { id: 'exports', done: false }].filter(Boolean);
    return { cfg: c, mine, steps, left: steps };
  }
  const batt = c.has_battery !== false;   // not yet detected or answered counts as a battery
  const steps = [
    // answered once by the owner (SOLAR-705 G3); until then the 24 h rule decides
    { id: 'grid', done: c.features_source === 'user' },
    // off-grid buys no power: no rate to ask (SOLAR-963)
    usesGrid(c) && { id: 'rate', done: c.tariff_import > 0 },
    // the owner's Yes or No; the rate is asked only after Yes
    usesGrid(c) && { id: 'exports', done: c.show_export != null },
    usesGrid(c) && c.show_export === true && { id: 'export', done: c.tariff_export > 0 },
    // the owner's answer, kept from detection (battery_by_owner, SOLAR-1057)
    { id: 'battery', done: !!c.battery_by_owner },
    batt && { id: 'size', done: c.battery_kwh > 0 },
    batt && { id: 'reserve', done: !!c.battery_reserve_confirmed || (c.battery_reserve_pct ?? 20) !== 20 },
    // the panel size, kept for figures to come (SOLAR-963; left out in SOLAR-962)
    { id: 'solar', done: c.system_kwp != null },
  ].filter(Boolean);
  return { cfg: c, mine, steps, left: steps.filter(s => !s.done) };
}
export { firstSteps };
const YES_NO = [{ value: true, label: 'Yes' }, { value: false, label: 'No' }];
export { YES_NO };
// prefs merge one key deep, so the whole firstSteps object goes back with this plant's change
const saveFirstSteps = (me, plantId, patch) => {
  const plant = (me.plants || []).find(p => p.id === plantId) || { id: plantId };
  return savePrefs({
    firstSteps: { ...(me.prefs?.firstSteps || {}), [plantId]: { ...stepMarks(me, plant), ...patch, at: plant.linkedAt ?? undefined } },
  });
};
export { saveFirstSteps };

// Battery size and panels share one box (SumBox): a total, or count × size rows that add up.
const STEP_SUMS = {
  size: { total: 'battery_kwh', list: 'battery_groups', key: 'kwh', unit: 'kWh', each: 'kWh', per: 1, ph: '0.00', totPh: '0.0', add: 'Add battery size', sizeLabel: 'kWh each', ok: (e) => e > 0 && e <= 1000 && +e.toFixed(2) === e },
  panels: { total: 'system_kwp', list: 'panel_groups', key: 'watts', unit: 'kW', each: 'W', per: 1000, ph: '0', totPh: '0.0', add: 'Add panel size', sizeLabel: 'Watts each', ok: (e) => Number.isInteger(e) && e >= 50 && e <= 1000 },
};
// typed as text, so a comma keyboard's 5,12 reads as 5.12
const stepNum = (v) => { const x = (v ?? '') === '' ? NaN : Number(String(v).replace(',', '.')); return Number.isFinite(x) ? x : NaN; };
const stepFix = (x) => String(+x.toFixed(2));
const wholeNum = (x, lo, hi) => Number.isInteger(stepNum(x)) && stepNum(x) >= lo && stepNum(x) <= hi;
// A plant's saved settings as the boxes show them, by step id; groups / bGroups: its panel
// and battery rows, if saved. The total box keeps the figure either way, so a switch to
// Total at the same figure needs no retyping.
const listOf = (g) => Array.isArray(g) && g.length ? g : null;
const cfgFields = (c) => {
  const groups = listOf(c?.panel_groups), bGroups = listOf(c?.battery_groups);
  // the reserve's stored 20 is only a stand-in until the owner says, so it opens empty
  const standIn = !c?.battery_reserve_confirmed && (c?.battery_reserve_pct ?? 20) === 20;
  return { groups, bGroups, rate: c?.tariff_import > 0 ? String(c.tariff_import) : '', reserve: standIn ? '' : String(c.battery_reserve_pct),
    size: c?.battery_kwh > 0 ? String(c.battery_kwh) : '', panels: c?.system_kwp > 0 ? String(c.system_kwp) : '' };
};
// What saving the battery or panels sends: the way on screen (sumOf's answer), empty meaning
// none. Total clears the rows, so a switch at the same figure is still a change (SOLAR-401).
const sumPatch = (kind, now, mode) => {
  const s = STEP_SUMS[kind];
  if (now.empty) return { [s.total]: null, [s.list]: null };
  return { [s.total]: kind === 'size' ? +now.value.toFixed(3) : now.value,
    [s.list]: mode === 'total' ? null : now.filled.map(r => ({ count: stepNum(r.c), [s.key]: stepNum(r.e) })) };
};
export { stepNum, stepFix, STEP_SUMS, wholeNum, cfgFields, sumPatch };

// What a sum box holds now: its value, whether it can be saved, and (By size) the rows
// typed. A row counts once its size is typed; a fresh "1 ×" row on its own changes nothing.
function sumOf(kind, mode, tot, rows) {
  const sum = STEP_SUMS[kind];
  if (mode === 'total') {
    const v = stepNum(tot);
    return { empty: (tot ?? '') === '', ok: (tot ?? '') === '' || v > 0, value: v > 0 ? v : NaN, filled: [] };
  }
  const filled = rows.filter(r => r.e !== '');
  const ok = filled.every(r => wholeNum(r.c, 1, 2000) && sum.ok(stepNum(r.e)));
  // whole products added first, then divided once: 20 × 450 + 6 × 550 is 12.3 kW exactly,
  // which the database checks panel_groups against (0053)
  const value = filled.length && ok ? filled.reduce((t, r) => t + stepNum(r.c) * stepNum(r.e), 0) / sum.per : NaN;
  return { empty: !filled.length, ok, value, filled };
}
export { sumOf };
// The large field the steps use: a unit before or after, a numeric keyboard, typed as text.
function StepField({ id, value, onChange, label, pre, unit, inputMode, ph, invalid, describedBy }) {
  return (
    <div className={'fs-in' + (invalid ? ' bad' : '')}>
      {pre && <span className="fs-unit">{pre}</span>}
      <input id={id} type="text" inputMode={inputMode} autoComplete="off" aria-label={label} aria-invalid={invalid || undefined}
             aria-describedby={describedBy} placeholder={ph} value={value} onChange={e => onChange(e.target.value)} />
      {unit && <span className="fs-unit">{unit}</span>}
    </div>
  );
}
export { StepField };
// Battery size and panels: Total or By size, the value on the switch's line in its own place,
// so nothing moves as it changes. Controlled: the caller holds mode, total and rows.
const SUM_MODES = [{ value: 'total', label: 'Total' }, { value: 'rows', label: 'By size' }];
export { SUM_MODES };
function SumBox({ kind, mode, onMode, tot, onTot, rows, onRows, label }) {
  const sum = STEP_SUMS[kind];
  const now = sumOf(kind, mode, tot, rows);
  const setRow = (i, k, x) => onRows(rows.map((r, j) => j === i ? { ...r, [k]: x } : r));
  return (
    <div className="fs-sum">
      <div className="fs-sumhead">
        <Segmented size="sm" label="How to enter it" value={mode} onChange={onMode} options={SUM_MODES} />
        <b className={'fs-val mono' + (now.value > 0 ? ' ' + kind : '')} aria-live="polite">{now.value > 0 ? stepFix(now.value) : '—'}<small>{sum.unit}</small></b>
      </div>
      {mode === 'total' ? <StepField value={tot} onChange={onTot} label={label + ' in total'} unit={sum.unit} inputMode="decimal" ph={sum.totPh} invalid={!now.ok} /> : (
        <div className="fs-rows">
          {rows.map((r, i) => (
            <div key={i} className={'fs-row' + (rows.length === 1 ? ' solo' : '')}>
              <input className="fs-cnt mono" type="text" inputMode="numeric" autoComplete="off" aria-label={'How many, size ' + (i + 1)}
                     value={r.c} onChange={e => setRow(i, 'c', e.target.value)} />
              <span className="fs-times" aria-hidden="true">×</span>
              <StepField value={r.e} onChange={x => setRow(i, 'e', x)} label={sum.sizeLabel + ', size ' + (i + 1)} unit={sum.each}
                         inputMode={kind === 'panels' ? 'numeric' : 'decimal'} ph={sum.ph} />
              {/* one size has nothing to remove: no button, and its box takes the room */}
              {rows.length > 1 && <button type="button" className="fs-rm" aria-label={'Remove size ' + (i + 1)}
                      onClick={() => onRows(rows.filter((_, j) => j !== i))}><TrashIcon /></button>}
            </div>
          ))}
          <button type="button" className="fs-add" aria-label={sum.add} onClick={() => onRows([...rows, { c: '1', e: '' }])}><Icon id="add" />Add another</button>
        </div>
      )}
    </div>
  );
}
export { SumBox };
// the rows a saved plant opens on: its panel groups, or one empty row
const rowsFrom = (groups, key = 'watts') => Array.isArray(groups) && groups.length ? groups.map(g => ({ c: String(g.count), e: String(g[key]) })) : [{ c: '1', e: '' }];
export { rowsFrom };

// One question's boxes in the setup pop-up. Next stays off until the value is one the database
// takes. A question opened again (Back) starts from what is saved.
// Battery and panel rows are saved (battery_groups, panel_groups), as Settings saves them.
// onDraft: what is typed so far, for the picture (house.js); null where nothing usable is.
function StepForm({ id, cfg, onSave, onSkip, last, onDraft }) {
  const sum = STEP_SUMS[id];
  const [saved] = useState(() => cfgFields(cfg));
  // grid and battery: Yes or No answers it and moves on, no Next or Skip (SOLAR-1056, SOLAR-1057)
  const tap = id === 'grid' || id === 'battery' || id === 'exports' || id === 'solar';
  // grid and battery: nothing picked until the owner has answered (Brynne, 19 Dec); the picture keeps what was detected
  const [v, setV] = useState(id === 'grid' ? (cfg.features_source === 'user' ? usesGrid(cfg) : null)
    : id === 'battery' ? (cfg.battery_by_owner ? cfg.has_battery !== false : null)
    : id === 'exports' ? (cfg.show_export ?? null)
    : id === 'solar' ? (cfg.system_kwp == null ? null : cfg.system_kwp > 0)
    : id === 'export' ? (cfg.tariff_export > 0 ? String(cfg.tariff_export) : '') : saved[id]);
  const list = id === 'size' ? saved.bGroups : id === 'panels' ? saved.groups : null;
  // panels with nothing saved open on By size: the label gives watts per panel, not the total kW
  const [mode, setMode] = useState(list || (id === 'panels' && !saved.panels) ? 'rows' : 'total');
  const [rows, setRows] = useState(() => rowsFrom(list, sum?.key));
  const box = useRef(null);
  useEffect(() => { box.current?.querySelector('input')?.focus(); }, [mode]);
  const now = sum ? sumOf(id, mode, v, rows) : null;
  const ok = tap ? true : id === 'rate' || id === 'export' ? stepNum(v) > 0 : id === 'reserve' ? wholeNum(v, 0, 100) : now.value > 0;
  const draft = tap ? (v == null ? {} : { [id]: v }) : id === 'rate' || id === 'export' ? { [id]: ok ? stepNum(v) : null } : id === 'reserve' ? { reserve: ok ? stepNum(v) : null }
    : id === 'size' ? { size: ok ? now.value : null }
    : { kw: ok ? now.value : null, count: ok && mode === 'rows' ? now.filled.reduce((t, r) => t + stepNum(r.c), 0) : null };
  const drawn = JSON.stringify(draft);
  useEffect(() => { onDraft(draft); }, [drawn]);
  const save = (e) => {
    e.preventDefault();
    if (!ok) return;
    // the way on screen is the one saved; the other is only kept to switch back to
    onSave(id === 'grid' ? { has_grid: v } : id === 'rate' ? { tariff_import: stepNum(v) } : id === 'export' ? { tariff_export: stepNum(v) } : id === 'reserve' ? { battery_reserve_pct: stepNum(v) }
      : sumPatch(id, now, mode));
  };
  const sym = moneySymbol ? moneySymbol() : 'R';
  return (
    <form className="fs-form" onSubmit={save} ref={box}>
      {(id === 'rate' || id === 'export') && <StepField value={v} onChange={setV} label={STEPS[id].title} pre={sym} unit="/unit" inputMode="decimal" ph={STEPS[id].ph} />}
      {tap && <Segmented block label={STEPS[id].title} value={v}
        onChange={g => { setV(g); onSave(id === 'grid' ? { has_grid: g } : id === 'battery' ? { has_battery: g } : id === 'exports' ? { show_export: g }
          // panels: No saves none (0); Yes saves nothing until the size, or clears a saved none
          : g ? (cfg.system_kwp === 0 ? { system_kwp: null } : {}) : { system_kwp: 0, panel_groups: null }, g); }} options={YES_NO} />}
      {id === 'reserve' && <StepField value={v} onChange={setV} label={STEPS.reserve.title} unit="%" inputMode="numeric" ph={STEPS.reserve.ph} />}
      {sum && <SumBox kind={id} mode={mode} onMode={setMode} tot={v} onTot={setV} rows={rows} onRows={setRows} label={STEPS[id].title} />}
      {!tap && <div className="fs-actions">
        <button type="button" className="ghost-btn setup-skip" onClick={onSkip}>Skip</button>
        <button type="submit" className="save-btn" disabled={!ok}>{last ? 'Finish' : 'Next'}</button>
      </div>}
    </form>
  );
}

// The setup pop-up (SOLAR-963): a plant's questions one at a time over a picture of the home,
// from a welcome to the last question. Opens by itself once per plant on its first reading (App), and from
// the Finish setup card at a question. queue: the plants this run sets up, for "plant 1 of 2".
// at: 'welcome', 'first' (the first question) or a question's id. Each answer is saved on Next,
// like Settings; Skip leaves it for the card.
function SetupDialog({ me, plantId, at: start, queue, onClose, onSaved, onNext }) {
  const [at, setAt] = useState(start);
  const [after, setAfter] = useState(null);   // moved on from this question
  const chain = useRef(Promise.resolve());     // answers save one after another behind the pop-up
  const [draft, setDraft] = useState({});
  const [kept, setKept] = useState({});       // answers saved in this run, until the reload after them is in
  const shown = useRef(1);                    // battery modules drawn last time: added ones drop in
  const fs = firstSteps(me, plantId);
  const plant = (me?.plants || []).find(p => p.id === plantId);
  const order = Object.keys(STEPS);
  // the rate is asked only on the grid: the answer on screen counts before it is saved
  const c = fs?.cfg || {};
  const base = (fs?.steps || []).map(s => s.id), left = (fs?.left || []).map(s => s.id);
  const gridOn = draft.grid ?? kept.grid ?? usesGrid(c);
  // size and reserve follow the battery answer on screen, not the saved list, so Yes after No adds them at once; a finished plant
  // asked only the battery question (one step) isn't asked them again
  const battOn = kept.battery ?? c.has_battery !== false;
  // export: its rate only after Yes, the answer on screen counting before it is saved (Brynne, 19 Dec)
  const expOn = kept.exports ?? c.show_export === true;
  const panelsOn = kept.solar ?? c.system_kwp !== 0;   // the size only with panels
  const ids = order.filter(x => x === 'rate' ? gridOn && base.length > 0
    : x === 'exports' ? gridOn && (base.includes(x) || base.length > 1)
    : x === 'export' ? gridOn && expOn && (base.includes(x) || base.includes('exports') || base.length > 1) : x === 'size' || x === 'reserve' ? battOn && (base.includes(x) || base.length > 1)
    : x === 'panels' ? panelsOn && base.includes('solar') : base.includes(x));
  // the first open question starts the run; Next and Back then walk every question in order (Brynne, 19 Dec)
  const open = ids.filter(x => x === 'rate' ? !(c.tariff_import > 0) : x === 'export' ? !(c.tariff_export > 0) : left.includes(x));
  const cur = after ? (ids.find(x => order.indexOf(x) > order.indexOf(after)) || 'end') : at === 'first' ? (open[0] || 'end') : at;
  const asking = !!STEPS[cur];
  const groups = listOf(c.panel_groups);
  const pic = housePicture(asking ? cur : '', {
    grid: usesGrid(c), battery: c.has_battery !== false, rate: c.tariff_import > 0 ? c.tariff_import : null, export: c.tariff_export > 0 ? c.tariff_export : null, size: c.battery_kwh > 0 ? c.battery_kwh : null,
    reserve: cfgFields(c).reserve === '' ? null : c.battery_reserve_pct, kw: c.system_kwp > 0 ? c.system_kwp : null,
    count: groups ? groups.reduce((t, g) => t + g.count, 0) : null, solar: c.system_kwp === 0 ? false : null, sym: moneySymbol(), ...kept, ...draft }, shown.current);
  useEffect(() => { shown.current = pic.mods; });
  // a new screen takes focus to its question, unless its box already has it (StepForm)
  const root = useRef(null);
  useEffect(() => { if (!root.current?.contains(document.activeElement)) root.current?.querySelector('.setup-q')?.focus(); }, [cur]);
  // past the last question: the next plant in the run, or the pop-up closes; no end screen (Brynne, 19 Dec)
  const finish = useRef(null);
  useEffect(() => { if (cur === 'end') finish.current?.(); }, [cur]);
  if (!fs || !plant) return null;
  const name = plantLabel(plant);
  const own = (me.plants || []).filter(p => !p.view);
  const next = queue.slice(queue.indexOf(plantId) + 1).map(id => own.find(p => p.id === id)).find(p => p && firstSteps(me, p.id)?.left.length);
  const of = queue.length > 1 ? 'Plant ' + (queue.indexOf(plantId) + 1) + ' of ' + queue.length : null;
  const go = (id) => { setDraft({}); setAfter(null); setAt(id); };
  finish.current = () => next ? onNext(next.id) : onClose();
  // a saved No keeps the rate question out even if the reload after it fails
  const on = (id, keep = {}) => { setKept(k => ({ ...k, ...keep })); setDraft({}); setAfter(id); };
  // moves on at once and saves behind; a failed save brings its question back (Brynne, 19 Dec)
  // answer: a Yes / No tap's choice, for a question whose Yes saves nothing (solar)
  const save = (patch, answer) => {
    const q = cur;
    // the reserve's Next confirms it for everyone on the plant (SOLAR-247)
    const full = q === 'reserve' ? { ...patch, battery_reserve_confirmed: true } : patch;
    on(q, { ...draft, ...(q === 'grid' ? { grid: patch.has_grid } : q === 'battery' ? { battery: patch.has_battery } : q === 'exports' ? { exports: patch.show_export } : q === 'solar' ? { solar: answer } : {}) });
    if (!Object.keys(full).length) return;
    chain.current = chain.current.then(() => savePlantConfig(plantId, full))
      .then(() => onSaved(), () => { toast('Couldn’t save. Try again.', { error: true }); go(q); }).catch(() => {});
  };
  const picture = <div dangerouslySetInnerHTML={{ __html: pic.svg }} />;
  return (
    <Dialog keep label={'Set up ' + name} onClose={onClose}>
      <div className="setup" ref={root}>
        {cur === 'welcome' ? (
          <div className="setup-step setup-centre" key="welcome">
            {/* the same rows above the picture as a question has, unseen, so the house stays put (Brynne, 13 Dec) */}
            <span className="setup-of">{of}</span>
            {picture}
            <h2 className="setup-q" tabIndex={-1}>Set up {name}</h2>
            <p className="setup-why">A few quick questions so your numbers are right. Skip any you don’t know.</p>
            <div className="fs-actions"><button type="button" className="ghost-btn" onClick={onClose}>Later</button>
              <button type="button" className="save-btn" onClick={() => go('first')}>Start</button></div>
          </div>
        ) : (
          <div className="setup-step" key={cur}>
            {/* the plant, the count, and a piece per question (Brynne, 13 Dec, pick 3); "plant 1 of 2" is the welcome's and the end's */}
            {/* Back and the plant name are one control (Brynne, 19 Dec); the bar below gives the count */}
            <div className="setup-of">{ids.indexOf(cur) > 0
              ? <button type="button" className="setup-back" aria-label={'Back, ' + name} onClick={() => go(ids[ids.indexOf(cur) - 1])}><Icon id="back" /><b>{name}</b></button>
              : <b>{name}</b>}
              {/* a ring and the count on the right (Brynne, 19 Dec) */}
              <span className="setup-n" role="img" aria-label={'Question ' + (ids.indexOf(cur) + 1) + ' of ' + ids.length}>
                <svg viewBox="0 0 20 20" strokeWidth="2.5" aria-hidden="true">{/* reuse-check: allow: a progress ring, not an icon */}<circle cx="10" cy="10" r="8" /><circle className="on" cx="10" cy="10" r="8" pathLength="1"
                  strokeDasharray={(ids.indexOf(cur) + 1) / ids.length + ' 1'} /></svg>{ids.indexOf(cur) + 1} of {ids.length}</span></div>
            {picture}
            <h2 className="setup-q" tabIndex={-1}>{STEPS[cur].q}</h2>
            <StepForm key={cur} id={cur} cfg={c} onSave={save} onSkip={() => on(cur)} onDraft={setDraft} last={cur === ids[ids.length - 1]} />
          </div>
        )}
      </div>
    </Dialog>
  );
}

// The Finish setup card (SOLAR-170, SOLAR-962): a bar, "1 of 4" and the next question with
// what it shows, in the sidebar (docked above the bottom bar on a phone). A tap on the header
// unfolds every question, done ones too; a tap on one opens the setup pop-up there (onOpen).
function FirstSteps({ me, plantId, onSaved, onOpen, variant }) {
  const [gone, setGone] = useState(false);   // Hide pressed, until prefs come back
  const [fold, setFold] = useState(true);   // folded to the next question: a small card
  useEffect(() => { setGone(false); }, [plantId]);
  const fs = firstSteps(me, plantId);
  // Every step done, here or in Settings: marked done, so it stays away. Both copies of the
  // card (sidebar and phone) see it; the ref keeps each to one write.
  const marked = useRef(null);
  const finished = !!fs && fs.steps.length > 0 && !fs.left.length && !fs.mine.done;
  useEffect(() => {
    if (!finished || marked.current === plantId) return;
    marked.current = plantId;
    saveFirstSteps(me, plantId, { done: true }).then(() => { window.track('first_steps_finished_done'); return onSaved(); }).catch(() => { marked.current = null; });
  }, [finished, plantId]);
  if (!fs || !fs.left.length || fs.mine.hidden || gone) return null;
  const n = fs.steps.length, done = n - fs.left.length;
  const count = done + ' of ' + n;
  const nextId = fs.left[0].id;
  const hide = () => {
    setGone(true);
    // A failed hide brings the card back, and the red toast says so (SOLAR-166)
    saveFirstSteps(me, plantId, { hidden: true }).then(() => { window.track('first_steps_hidden_done'); return onSaved(); })
      .catch(() => { setGone(false); toast('Couldn’t hide First steps. Try again.', { error: true }); });
  };
  return (
    <div className={'fs-wrap fs-' + variant}>
      <section className="fs-card" aria-label="Finish setup">
        <div className="fs-top">
          <button type="button" className="fs-fold" aria-expanded={!fold} onClick={() => setFold(f => !f)}>
            <span className="fs-lbl">Finish setup</span><Icon id="chevron" /></button>
          <button type="button" className="fs-x" aria-label="Hide" onClick={hide}><Icon id="close" /></button></div>
        <div className="fs-prog"><Meter pct={100 * done / n} color="var(--accent)" /><span className="fs-n mono">{count}</span></div>
        <ul className="fs-list">
          {fs.steps.map(s => {
            const here = s.id === nextId;
            if (fold && !here) return null;
            return (
              <li key={s.id}>
                <button type="button" className={'fs-item' + (s.done ? ' done' : '') + (here ? ' cur' : '')} onClick={() => onOpen(s.id)}>
                  <span className="fs-tick">{s.done && <Icon id="tick" />}</span>
                  {/* the why line is the pop-up's, under its question: said once (Brynne: the card didn't fit, 13 Dec) */}
                  <span className="fs-name"><span>{STEPS[s.id].title}</span></span>
                  <Icon id="next" />
                </button>
              </li>
            );
          })}
        </ul>
      </section>
      {/* the tablet's narrow sidebar: a ring and the count, opening the next question */}
      {variant === 'rail' && (
        <button type="button" className="fs-mini" aria-label={'Finish setup, ' + count + ' done'} onClick={() => onOpen(nextId)}>
          <svg viewBox="0 0 18 18" aria-hidden="true"><circle cx="9" cy="9" r="7" className="track" /><circle cx="9" cy="9" r="7" className="fill" strokeDasharray={(44 * done / n) + ' 44'} transform="rotate(-90 9 9)" /></svg>
          <span className="mono">{count}</span>
        </button>
      )}
    </div>
  );
}

const TABS = [
  { id: 'live', label: 'Live' },
  { id: 'solar', label: 'Solar' },
  { id: 'home', label: 'Home' },
  { id: 'grid', label: 'Grid' },
  { id: 'inverters', label: 'Equipment' },
  { id: 'system', label: 'Plant settings' },
];
// The Settings area's pages (SOLAR-250, SOLAR-513), reached from the account menu rather than the page
// list: the phone's menu list, Account, Notifications, Plants, Billing and Adjust plan. All of them are the
// account's; the plant's own settings are a page in the list ('system').
const SETTINGS_PAGES = ['prefs', 'account', 'notifications', 'plants', 'billing', 'plans'];
const isSettings = (id) => SETTINGS_PAGES.includes(id);
const pageOk = (tabs, id) => isSettings(id) || tabs.some(t => t.id === id);
// A section a link or a button opens, and the page that holds it. The plant's fields are
// one page since SOLAR-250, so the old ids land on it; battery on its own group (SOLAR-943).
const SECTION_ALIAS = { tariff: 'system', battery: 'system-battery', plant: 'system' };
const SECTION_PAGE = { connection: 'plants', system: 'system', 'system-battery': 'system', steps: 'system', download: 'account', notifications: 'notifications', plan: 'billing', payments: 'billing', plants: 'plants', cancel: 'billing' };
// An email's ?section= (logins is the old name for Plants) → the section it opens, in App and Setup.
const URL_SECTION = { logins: 'connection', notifications: 'notifications', plan: 'plan', payments: 'payments', cancel: 'cancel', system: 'system' };
// A saved or linked Battery page opens Equipment, where the packs now are; the plant's
// settings were Settings' System page ('settings') until they moved to the list. Equipment's
// page is 'inverters'; a hand-typed ?tab=equipment opens it too.
const TAB_ALIAS = { battery: 'inverters', equipment: 'inverters', settings: 'system' };
const tabAlias = (id) => TAB_ALIAS[id] || id;
// The page to open: Account for a password reset, else the page holding an email's ?section=,
// else the address's, else the one last shown here. Opening the section's page from the first
// frame means no jump from ?tab= to it once the account loads (SOLAR-576).
// ok says which pages this screen has; anything else (none, or a key the app doesn't know) opens Live.
const TAB_KEY = 'synsynk.tab';
const savedTab = (ok) => {
  const q = new URLSearchParams(location.search), sectionPage = SECTION_PAGE[URL_SECTION[q.get('section')]];
  const t = resetAsked() ? 'account'
    : sectionPage && ok(sectionPage) ? sectionPage
    : tabAlias(q.get('tab') || localStorage.getItem(TAB_KEY) || '');
  return ok(t) ? t : 'live';
};
// Remembers the page, and puts it (and the plant) in the address, so a reload opens them.
// A new page adds a history entry, so Back and Forward move between pages (SOLAR-515).
// replace: a change the app made itself (the first write, an email's ?section=). A plant
// switch changes the entry in place: Back goes to the last page, on the plant now shown.
const writeTab = (tab, plant, replace) => {
  localStorage.setItem(TAB_KEY, tab);
  const url = new URL(location.href), was = url.searchParams.get('tab');
  url.searchParams.set('tab', tab);
  if (plant != null) url.searchParams.set('plant', plant);
  if (url.href === location.href) return;
  if (replace || !was || was === tab) history.replaceState(history.state, '', url);
  else history.pushState(null, '', url);
};
// Keeps the address on the page shown, and shows the page of the entry Back or Forward
// lands on (onBack). Setup and App both use it.
function usePageHistory(tab, plant, onBack) {
  const first = useRef(true);
  useEffect(() => { writeTab(tab, plant, first.current); first.current = false; }, [tab, plant]);
  const back = useRef(onBack);
  back.current = onBack;
  useEffect(() => {
    const on = () => back.current(tabAlias(new URLSearchParams(location.search).get('tab') || ''));
    window.addEventListener('popstate', on);
    return () => window.removeEventListener('popstate', on);
  }, []);
}
// The browser tab names the page: "Solar · Prince Solar Hub". No name: the app's alone.
// 'prefs' is the Settings list on a phone and Account beside the menu on a desktop.
const SITE_TITLE = document.title;
const PAGE_TITLE = { prefs: 'Settings', account: 'Account', notifications: 'Notifications', plants: 'Plants', billing: 'Billing', plans: 'Change plan' };
function usePageTitle(tab) {
  useEffect(() => {
    const id = tab === 'prefs' && !window.matchMedia('(max-width: 599px)').matches ? 'account' : tab;
    const name = id && (PAGE_TITLE[id] || TABS.find(t => t.id === id)?.label);
    document.title = name ? `${name} · ${SITE_TITLE}` : SITE_TITLE;
    return () => { document.title = SITE_TITLE; };
  }, [tab]);
}
// Setup has no plant to set: its list leaves Plant settings out.
const SETUP_TABS = TABS.filter(t => t.id !== 'system');

// The plants a link answer brings that run now, not locked (SOLAR-537).
const comingOn = (r) => {
  const paused = new Set((r?.paused || []).map(Number));
  return (r?.plants || []).map(p => Number(p.id)).filter(id => !paused.has(id));
};

// Back to the top of the page: the box under the header scrolls beside a sidebar, the document on a phone.
const toTop = () => { document.querySelector('.frame-scroll')?.scrollTo({ top: 0 }); window.scrollTo({ top: 0 }); };

// A page that throws while drawing shows this card instead of a blank screen; the sidebar,
// header and other pages keep working (SOLAR-428). The crash goes to PostHog as an
// exception. A new tab starts clean (keyed by tab).
class PageBoundary extends React.Component {
  state = { failed: false };
  static getDerivedStateFromError() { return { failed: true }; }
  componentDidCatch(error, info) {
    window.reportClientError?.(error, { component_stack: String(info?.componentStack || '').slice(0, 2000) });
  }
  render() {
    if (!this.state.failed) return this.props.children;
    return (
      <section className="card free-over page-crash" role="alert">
        <h2>This page stopped working</h2>
        <p>Reload to try again. Other pages still work.</p>
        <div className="free-over-acts">
          <button type="button" className="save-btn" onClick={() => location.reload()}>Reload</button>
        </div>
      </section>
    );
  }
}

// The frame around every page: sidebar, header, content, phone bar.
// `steps` draws First steps for 'rail' or 'phone'; a phone leaves it off Settings and
// Plant settings, where it would sit on the save bar.
// strip: HeadStrip, at the top of the page column on every page (SOLAR-872, SOLAR-878).
function Frame({ tabs, tab, onTab, head, strip, account, busy, steps, children }) {
  return (
    <div className="frame">
      <Sidebar tabs={tabs} tab={tab} onTab={onTab} account={account} steps={steps} />
      <div className="frame-body">
        <header className="head">
          {head}
          {account && <AccountMenu {...account} variant="head" />}
        </header>
        {/* phone: First steps sits at the top of the page, in the flow, so it never covers a chart (SOLAR-345) */}
        <div className="frame-scroll">
          <main className="content" aria-busy={busy || undefined}>{strip}{steps && !isSettings(tab) && tab !== 'system' && steps('phone')}<PageBoundary key={tab}>{children}</PageBoundary></main>
        </div>
      </div>
      <PhoneBar tabs={tabs} tab={tab} onTab={onTab} />
      <SaveToast />
    </div>
  );
}

// What a save did, one line at the foot of the screen for 5 s (SOLAR-166, SOLAR-479):
// toast('Saved: rate R3.45 a unit.'). A new one replaces the last. Every failure
// that isn't one box's typing mistake is toast(text, { error: true, action:
// { label, onClick } }): red, at most one link. A note that is neither (still
// being checked, not open yet) is { info: true }: no tick (SOLAR-384). A toast with a link
// stays until closed (×, Esc, or a click on it); one without goes after 5 s or on a click. Frame mounts the host; the
// signed-out screens mount their own (SaveToast).
// A toast sent as its host goes (signing out swaps the frame for the sign-in screen in the
// same render, as after Delete account, SOLAR-359) moves to the next host.
let toastShow = null;
let toastLast = null;
export const toast = (text, opts = {}) => {
  toastLast = { text, ...opts, at: Date.now() };
  if (toastShow) toastShow(toastLast);
};
// A red toast sends error_toast_shown: the page and the id of a browser error reported in
// the last 2 minutes, never the text (it can name a plant) (SOLAR-588).
function SaveToast() {
  const [t, setT] = useState(null);
  const host = useRef(null);
  useEffect(() => {
    toastShow = setT;
    if (toastLast && Date.now() - toastLast.at < 1000) setT(toastLast);
    return () => { toastShow = null; };
  }, []);
  const act = t?.action;
  // sticky: a message that stays until closed or replaced, as one with a button does
  const stay = !!act || !!t?.sticky;
  // First sentence bold on its own line, the rest below it (SOLAR-638)
  const cut = t ? t.text.indexOf('. ') : -1;
  const head = t && (cut < 0 ? t.text : t.text.slice(0, cut)).replace(/\.$/, '');
  const rest = cut < 0 ? '' : t.text.slice(cut + 2);
  useEffect(() => {
    if (!t) return;
    if (t.error) window.track('error_toast_shown', { page: new URLSearchParams(location.search).get('tab') || 'home', error_id: recentErrorId() });
    if (t === toastLast) toastLast = null;   // drawn here: the next host must not show it again (SOLAR-365)
    // A pop-up's backdrop sits in the top layer over everything else; showing the host as a
    // popover again puts each new toast above whatever pop-up is open.
    const h = host.current;
    if (h?.showPopover) { if (h.matches(':popover-open')) h.hidePopover(); h.showPopover(); }
    // Esc closes it; with a pop-up open, that pop-up's Esc goes first unless the toast has focus.
    const onKey = (e) => {
      if (e.key !== 'Escape') return;
      if (document.querySelector('dialog[open]') && !h?.contains(document.activeElement)) return;
      setT(null);
    };
    document.addEventListener('keydown', onKey);
    const id = !stay && setTimeout(() => setT(null), 5000);
    return () => { clearTimeout(id); document.removeEventListener('keydown', onKey); };
  }, [t]);
  return (
    <div ref={host} popover="manual" className="toast-host" role={t?.error ? 'alert' : 'status'} aria-live={t?.error ? 'assertive' : 'polite'}>
      {t && (
        <div key={t.at} className={'toast' + (t.error ? ' error' : t.info ? ' info' : '') + (stay ? ' sticky' : '')} onClick={() => setT(null)}>
          {!t.error && !t.info && <Icon id="tick" />}
          <span><b className="toast-head">{head}</b>{rest && <span className="toast-rest">{rest}</span>}{act && <> <button type="button" className="toast-act" onClick={() => { setT(null); act.onClick(); }}>{act.label}</button></>}</span>
          {stay && <button type="button" className="notice-x toast-x" aria-label="Close" onClick={() => setT(null)}><Icon id="close" /></button>}
        </div>
      )}
    </div>
  );
}
export { SaveToast };

// Shown while the session and the SunSynk link are still being checked, before App
// mounts. Same frame as App's own not-yet-loaded gate, so the hand-over does not flash.
let firstLoad = true; // no plant answer yet since the page opened
function BootShell() {
  const user = useUser();
  const slow = useSlow(true, BOOT_AT);
  // No remembered tab means this browser hasn't shown this account a dashboard since the
  // last sign-out: most likely a new account on its way to Connect SunSynk. A skeleton
  // would flash a dashboard it will never get, so show the empty sign-in backdrop.
  if (!localStorage.getItem(TAB_KEY)) return <div className="login-wrap" />;
  const tab = savedTab(t => pageOk(TABS, t));
  return (
    <Frame tabs={TABS} tab={tab} busy account={{ user, plantCount: null, onSettings: () => {} }}
      head={<><PlantMenu fallback={slow ? lastPlantName() : <SkelLine w={140} h={16} />} /><HeaderStatus idleWord="Connecting" err={slow} /><NotifBell disabled /></>}>
      {/* TabSkeleton is in tabs.js, which loads after sign-in (SOLAR-143) */}
      {!isSettings(tab) && tab !== 'system' && pages.TabSkeleton && <pages.TabSkeleton tab={tab} plant={Number(new URL(location.href).searchParams.get('plant')) || lastPlant().i} />}
    </Frame>
  );
}

// The signed-in person, for the account menu: name, initials, email. Kept between
// BootShell and App so the name doesn't blank out at the hand-over.
let lastUser = { name: '', initials: '', email: '' };
function useUser() {
  const [user, setUserState] = useState(lastUser);
  const setUser = (u) => { lastUser = u; setUserState(u); };
  useEffect(() => {
    sb.auth.getSession().then(({ data }) => {
      const u = data?.session?.user; if (!u) return;
      const email = u.email || '';
      const name = u.user_metadata?.full_name || u.user_metadata?.name || email.split('@')[0];
      const initials = name.split(/[\s._-]+/).filter(Boolean).slice(0, 2).map(w => w[0].toUpperCase()).join('');
      setUser({ name, initials, email });
    }).catch(() => {});
  }, []);
  return user;
}


// Signed in, with no SunSynk plant yet: a new account, or every login removed. The frame
// is the real one, every page opens, and Account (with Delete account) works. Every other
// page shows its own layout as a still, faint outline, with one card centred in view saying
// what will appear there (the same card, one size, on each page). Add plant, there or
// in the header, opens that card into the form where it stands; Cancel or Esc folds it back
// (SOLAR-96). Once a login lists a plant the gate's refresh swaps this for App (SOLAR-93, SOLAR-94).
// acct: the account's state. No plan and the free week or the paid time is over (ended): every
// page is the outline with one card that opens the plans (SOLAR-552). Account and Billing work.
function Setup({ links, acct }) {
  const user = useUser();
  // no plan: the pay screen's words, from the account's state (AccountText.payScreen)
  // a sign-up link's plan waits for an inverter: that comes first (SOLAR-768)
  const gift = acct && AT.planLink.waiting(acct);
  const wall = acct && !gift && AT.payScreen(acct);
  // The remembered page too, so removing the last login on Account stays on Account.
  // Plant settings isn't here, so the address or memory naming it opens Live.
  const [tab, setTab] = useState(() => savedTab(t => pageOk(SETUP_TABS, t)));
  const [connecting, setConnecting] = useState(false);
  // Billing's Plan says when the free week ends; it runs from the first plant added.
  const [me, setMe] = useState(null);
  useEffect(() => { (takeMe() || fetchMe()).then(setMe).catch(() => {}); }, []);
  const go = (id) => { setTab(id); setConnecting(false); toTop(); clearPageHash(); };
  // No plant is on screen here: a ?plant= left from App (its login removed, its plant
  // stopped) leaves the address. linked() sets it again for the plant a login brings.
  useEffect(() => {
    const url = new URL(location.href);
    if (!url.searchParams.has('plant')) return;
    url.searchParams.delete('plant');
    history.replaceState(history.state, '', url);
  }, []);
  // The address names the page here too, as in App, so a reload stays on it.
  usePageHistory(tab, null, (t) => { if (pageOk(SETUP_TABS, t)) { setTab(t); setConnecting(false); toTop(); } });
  // The outline pages have no plant to name; the Settings pages are real.
  usePageTitle(isSettings(tab) ? tab : null);
  // The settings pages have no card, so the header's button opens it on Live from them.
  const connect = () => { if (isSettings(tab)) setTab('live'); setConnecting(true); };
  useEscape(connecting, () => setConnecting(false));
  // An email's Add your plant (?add=plant, link.jsx): the form, as the card's button opens it.
  useEffect(() => { if (takeAddAsk()) connect(); }, []);
  // An email's ?section= opens its Settings page here too, as in App; Plant settings waits for a plant.
  useEffect(() => {
    const url = new URL(location.href), section = URL_SECTION[url.searchParams.get('section')];
    // Reconnect (SOLAR-893) on the relink screen: its own form, and the section must not move the page
    // from under it. Only on that screen, so a passing Setup does not use up the ask.
    const reconnect = relink && reconnectAsked();
    if (reconnect) { reconnectDone(); connect(); }
    if (!url.searchParams.has('section')) return;
    url.searchParams.delete('section'); history.replaceState(history.state, '', url);
    if (reconnect) return;
    if (section && SECTION_PAGE[section] !== 'system') { setFlash(section); writeTab(SECTION_PAGE[section], null, true); setTab(SECTION_PAGE[section]); }
  }, []);
  useEffect(() => { window.track('screen_viewed', { stage: 'setup', screen: connecting ? 'connect' : tab }); }, [tab, connecting]);
  // once, when See plans shows: not while a renewal payment is still being checked (SOLAR-644)
  const wallShown = useRef(false);
  useEffect(() => {
    if (!wall?.button || wallShown.current) return;
    wallShown.current = true;
    window.track('pay_wall_shown', { plants: acct.chosen, after: acct.had_plan ? 'plan' : 'free_week' });
  }, [!!wall?.button]); // eslint-disable-line react-hooks/exhaustive-deps
  // After the free week the plans pop-up opens by itself once, over the data pages only; closed,
  // the card stays and a reload does not bring it back (SOLAR-953).
  const [autoPlans, setAutoPlans] = useState(false);
  const autoDone = useRef(false);
  useEffect(() => {
    if (isSettings(tab)) setAutoPlans(false);   // left for Settings: shut, not back on return
    if (autoDone.current || wall?.action !== 'plans' || acct.had_plan || acct.grant_ended || isSettings(tab)) return;
    autoDone.current = true;
    const key = 'plans_shown_' + sessionUid() + '_' + (acct.access_ended_at || '');   // per user: a shared browser shows each their own
    try { if (localStorage.getItem(key)) return; localStorage.setItem(key, '1'); } catch (e) { /* private mode: once per load */ }
    setAutoPlans(true);
  }, [wall?.action, tab]); // eslint-disable-line react-hooks/exhaustive-deps
  const dead = links.accounts.filter(a => a.status === 'needs_reconnect' && a.kind !== 'share');
  const relink = dead.length > 0 && !links.accounts.some(a => a.status === 'ok');
  // no plan: the plants are still yours, paused, as Settings > Plants lists them (SOLAR-631)
  const account = { user, plantCount: wall ? acct.chosen : 0, paused: !!wall, alert: AT.accountAlert(acct, dead.length > 0), onSettings: () => go('prefs'), active: isSettings(tab) };
  // Every plant on a working login locked (SOLAR-537): choosing one comes first, adding one second.
  const plantsOff = !relink && links.accounts.some(a => a.status !== 'disabled' && (a.plants || []).length > 0);
  const [flash, setFlash] = useState(null);
  const turnOn = () => { window.track('setup_turn_on_done'); setConnecting(false); setFlash('connection'); setTab('plants'); toTop(); };
  const connectBtn = (cls, onClick = connect) => (
    <button type="button" className={(plantsOff ? 'ghost-btn' : 'save-btn') + ' setup-btn ' + cls} onClick={onClick} aria-label="Add plant"><Icon id="plug" /><span>Add plant</span></button>
  );
  // The header's Add plant with plants off: the form over the page, so Cancel leaves you where
  // you were. A plant that comes on goes to Live; plants added locked close the form with a
  // toast, and their rows in Plants offer Add or the upgrade (SOLAR-368, SOLAR-537).
  const [adding, setAdding] = useState(false);
  const addedFromHead = (r) => {
    const on = comingOn(r).length, n = (r?.plants || []).length;
    if (on) setTab('live');
    else if (n) toast(n === 1 ? `${plantLabel(r.plants[0])} added. It’s locked.` : `${n} plants added. They’re locked.`);
    if (on || n) setAdding(false);
    return linked(r);
  };
  // nothing to choose with no place free (SOLAR-781); not known yet: shown, as before
  const turnOnBtn = (cls) => acct && !mayPick(acct, true) ? null : (
    <button type="button" className={'save-btn setup-btn ' + cls} onClick={turnOn} aria-label="Choose plants"><Icon id="power" /><span>Choose plants</span></button>
  );
  // App opens on the page the address names. A plant just added opens on Live, as in App
  // (SOLAR-174); one switched back on stays put.
  const linked = (r) => {
    const added = comingOn(r)[0];
    if (added) {
      const url = new URL(location.href);
      url.searchParams.set('tab', 'live'); url.searchParams.set('plant', added);
      history.replaceState(history.state, '', url);
    }
    return links.refresh();
  };
  const card = wall ? (
    <div className="setup-empty-box">
      <Icon id="card" />
      <h2>{wall.title}</h2>
      {wall.body && <p>{wall.body}</p>}
      {wall.button && <button type="button" className="save-btn setup-btn" onClick={() => wall.action === 'pay' ? settlePayment(acct.due_bill?.id) : go('plans')}>{wall.button}</button>}
    </div>
  ) : connecting ? (
    <div className="setup-form">
      <LinkForm relink={relink} onLinked={linked} onCancel={() => setConnecting(false)}
                       initialUsername={relink ? dead[0].username : undefined} />
    </div>
  ) : plantsOff ? (
    <div className="setup-empty-box">
      <Icon id="power" />
      <h2>Your plants are locked</h2>
      <p>Choose your plants to see your solar, battery, grid and home here.</p>
      <div className="setup-btns">{turnOnBtn('')}{connectBtn('')}</div>
    </div>
  ) : (
    // One card, the same words on every page (SOLAR-97).
    <div className="setup-empty-box">
      <Icon id="plug" />
      <h2>{gift ? gift.title : 'Connect your solar system'}</h2>
      <p>{gift ? gift.sub : 'SunSynk calls your solar system a plant. Your solar, battery, grid and home show here once it’s added.'}</p>
      {connectBtn('')}
    </div>
  );
  const stage = (
    <div className="setup-stage">
      <div className="setup-outline" aria-hidden="true" inert=""><pages.TabSkeleton tab={tab} /></div>
      <div className="setup-empty">{card}</div>
    </div>
  );
  // Account and Billing work; Plant settings waits for a plant.
  return (
    <Frame tabs={SETUP_TABS} tab={tab} onTab={go} account={account}
      head={<><PlantMenu fallback={wall ? AT.planTitle(acct) : plantsOff ? 'Plants locked' : 'No plant yet'} />
        {!connecting && !wall && (plantsOff
          ? <span className="setup-head-btns">{turnOnBtn('setup-head-btn')}{connectBtn('setup-head-btn', () => setAdding(true))}</span>
          : connectBtn('setup-head-btn'))}</>}>
      {isSettings(tab) ? <pages.SettingsArea page={tab} onPage={(p, section) => { if (section) setFlash(section); go(p); }} me={me} links={links} onPlantConfigSaved={linked}
                                              flash={flash} onFlashed={() => setFlash(null)} /> : stage}
      {adding && (
        <LinkDialog title="Connect your solar system" note="SunSynk calls your solar system a plant." onLinked={addedFromHead} onCancel={() => setAdding(false)} />
      )}
      {autoPlans && !isSettings(tab) && pages.PlansDialog && <pages.PlansDialog acct={acct} onClose={() => setAutoPlans(false)} />}
    </Frame>
  );
}

// The snapshot as it reads the moment the plant's day turns, before the new day's first answer
// (D2): today as the server said it reads then (figures.turn: 0 while the plant sends, SOLAR-753,
// SOLAR-799; else none; a server still answering with yesterday 7 minutes on is no real 0: each
// plant turns its day at its own second of the first 5 minutes, SOLAR-742), no
// trends, and the 30 days moved on a day, the new day's bar 0 with nothing read, as the server
// sends it (plants.now_figures).
export function dayTurned(s) {
  const f = s.state.figures; // reuse-check: allow (clears today and the trends at the turn)
  const day = shiftDate(s.state.day, 1);
  const turn = serverClock.now() < (s.state.nextMidnight || 0) * 1000 + 420000 ? f?.turn : null;
  const days = f?.days?.length && f.days[f.days.length - 1][0] < day ? [...f.days.slice(1), [day, ...Array(14).fill(0)]] : f?.days;
  const figures = f && { ...f, today: turn || null, days, ...Object.fromEntries(['week', 'month', 'year', 'lifetime'].map(k => [k, f[k] && { ...f[k], trend: null }])) };
  return { ...s, state: { ...s.state, day, figures } };
}


// The plant on screen's answers (plant-store.mjs, SOLAR-707): what it asks for and how.
const store = createPlantStore({
  snapshot: fetchSnapshot, day: () => fetchDay(), notifs: fetchNotifications, notifsMark: fetchNotificationsIfChanged, states: fetchPlantStates,
  isStale, sending: plantSending,
  // Week to Lifetime are finished days plus today, and the pages add today from the live reading,
  // so the rows change only when the plant's date turns and when the 04:15 sync swaps the
  // finished day in (0058): asked again then, or on a manual refresh (SOLAR-140).
  // today has no line yet (under two readings, or the day just turned), or the plant is still
  // on its first load: its series is asked each minute until it draws (SOLAR-181, SOLAR-648).
  // A quiet plant adds nothing to ask for each minute: its chart waits for the 5th minute.
  thin: ({ snap, today }) => {
    return (plantSending(snap) && (realPoints(today) < 2 || !!today.approx || !dayFor(today, plantNow.day))) || syncProgress(snap?.sync) != null;
  },
  setDay: (day) => { plantNow.day = day; },
  emptyDay: (day) => ({ date: day, points: [], approx: false, peak: null }),
  // for the offline page (offline.js, SOLAR-592)
  saved: (s) => { if (s.lastReading) try { localStorage.setItem('ps.lastReading', JSON.stringify({ t: s.lastReading.getTime(), tz: plantNow.tz || null, lead: serverClock.now() - Date.now() })); } catch (e) {} },
  ...browser,
}, pageClock);
// An app left open (the home-screen app most of all) keeps running the code it opened with
// after a release (SOLAR-709). version.txt, written by the build, is what it checks (SOLAR-885).
// The version is the one built into these scripts, not config.js's: a restored tab can run old
// scripts with a fresh config.js (SOLAR-721).
const UPDATE_KEY = 'ps.update';
// The version shown in About and sent with events is the code running. A page reloaded for a
// release can still get the old config.js from a cache (SOLAR-734); these scripts carry their own.
if (window.APP_VERSION !== __BUILT_VERSION__) {
  window.APP_VERSION = __BUILT_VERSION__;
  try { if (window.posthog?.__loaded) window.posthog.register({ app_version: __BUILT_VERSION__ }); } catch (e) {}
}
watchRelease(pageClock, {
  version: __BUILT_VERSION__,
  // the build's version.txt (SOLAR-885), a few bytes, not config.js
  live: () => fetch('/version.txt', { cache: 'no-store' }).then(r => (r.ok ? r.text() : '')).then(t => t.trim()),
  quiet: () => !document.querySelector('dialog[open], [role="dialog"], .save-bar.dirty')
    && !document.activeElement?.matches('input, textarea, select, [contenteditable="true"]'),
  // once per new version in a tab, so a page that still loads the old one doesn't reload again
  reload: (to) => {
    try {
      if (JSON.parse(sessionStorage.getItem(UPDATE_KEY) || '{}').to === to) return;
      sessionStorage.setItem(UPDATE_KEY, JSON.stringify({ from: __BUILT_VERSION__, to }));
    } catch (e) { return; }
    location.reload();
  },
});
// after that reload: the event, once (ok: false when the page still runs the old version)
try {
  const u = JSON.parse(sessionStorage.getItem(UPDATE_KEY) || 'null');
  if (u && !u.sent) {
    window.track?.('app_reloaded_for_update', { from: u.from, to: u.to, ok: __BUILT_VERSION__ === u.to });
    sessionStorage.setItem(UPDATE_KEY, JSON.stringify({ ...u, sent: true }));
  }
} catch (e) {}
const usePlantStore = () => React.useSyncExternalStore(store.subscribe, store.get);
export { App, usePlantStore, store as plantStore }; // App, the store itself: scripts/midnight-test.mjs. Settings' login line names the brand from its plants' answers
// signed out from any page (Setup too): nothing of this user is kept
sb.auth.onAuthStateChange((event) => { if (event === 'SIGNED_OUT') store.stop(); });
export const requestStates = () => store.request('states');
// A page with answers of its own asks again after the store's updates: fn(what it asked for).
export function useUpdates(fn) {
  const f = useRef(fn);
  f.current = fn;
  useEffect(() => store.onUpdate(w => f.current(w)), []);
}

function App({ links, userId }) {
  // plan, preferences (the last plant viewed) and plants for the signed-in user (api_me)
  const [me, setMe] = useState(null);
  const ds = usePlantStore();
  const { plant: plantId, snap: rawSnap, today, turned, notifs, rk: refreshKey } = ds;
  // The store keeps today's power across tab switches. Keep its confirmed outage
  // answer here too, for this signed-in user and plant only.
  const gridHistory = React.useMemo(() => ({ current: null }), [userId, plantId]);
  // api_me failed: no plant to ask for
  const [meErr, setMeErr] = useState(null);
  // nothing yet after 10 s reads as no connection, not an endless grey bar (SOLAR-874)
  const slow = useSlow(!rawSnap && !ds.err && !meErr, firstLoad ? BOOT_AT : null);
  if (rawSnap) firstLoad = false;
  const err = ds.err || meErr;
  const [tab, setTab] = useState(() => savedTab(t => pageOk(TABS, t)));
  // the working logins a plant is read through
  const loginsFor = (id) => links.accounts.filter(a => a.status !== 'disabled' && (a.plants || []).some(p => String(p.plant_id) === String(id)));
  // SOLAR-925: one of the owner's own logins that lists the plant is refused, so Settings has a form to
  // reconnect it. Not for our share login, and not while the logins still read ok (an older read)
  // or one that no longer lists it (share_gone)
  const ownCut = (id) => links.accounts.some(a => a.status === 'needs_reconnect' && a.kind !== 'share'
    && (a.plants || []).some(p => String(p.plant_id) === String(id) && !p.share_gone));
  // every login of the plant refused: the server's reason (SOLAR-705 R3). Nothing is fetched,
  // so its history load is not "in progress" (SOLAR-373).
  const loginCut = rawSnap?.state?.reason === 'login_refused';
  // the plant's midnight passed and its answer is still yesterday's: no figures for today at once (D2); a
  // failed refresh rides on the snapshot, so every status line reads it (SOLAR-603)
  // the turn's 7 minutes run out on their own timer: refreshes failing the same way change nothing else (SOLAR-854)
  const [turnEnds, setTurnEnds] = useState(0); // counts each end: the same turn can end twice (a clock put back over midnight)
  useEffect(() => {
    if (!turned) return;
    let t;
    // a clock put back meanwhile: wait again, as dayTurned reads the same clock
    const arm = () => { const ms = turned * 1000 + 420000 - serverClock.now(); if (ms <= 0) setTurnEnds(n => n + 1); else t = setTimeout(arm, ms + 1000); };
    arm();
    return () => clearTimeout(t);
  }, [turned]);
  const snap = React.useMemo(() => {
    if (!rawSnap) return rawSnap;
    const s = turned && rawSnap.state?.nextMidnight === turned ? dayTurned(rawSnap) : rawSnap;
    return loginCut ? { ...s, sync: null, loginCut: true, fetchFailed: !!err } : { ...s, fetchFailed: !!err };
  }, [rawSnap, loginCut, err, turned, turnEnds]);
  // Readings starting or stopping can mean a login came back or died: read the logins
  // again at once, so the sidebar's "Reconnect a login" turns with the header instead of
  // on the next minute's read (SOLAR-389).
  const hasSnapshot = !!rawSnap;
  const readingLive = hasSnapshot && plantStatus(rawSnap).status === 'live';
  // a refusal while the readings are fresh leaves Live as it is: the reason turns too (SOLAR-736)
  // SOLAR-1008: LinkGate just loaded api_logins; only re-read when live/cut state turns after the
  // first snapshot arrives (or immediately if the first snapshot already reports a cut).
  const hadSnap = useRef(false);
  useEffect(() => {
    if (!hasSnapshot) return;
    if (!hadSnap.current) { hadSnap.current = true; if (!loginCut) return; }
    links.refresh();
  }, [hasSnapshot, readingLive, loginCut]); // eslint-disable-line react-hooks/exhaustive-deps
  const [flashSection, setFlashSection] = useState(null); // a Settings section to flash once on arrival
  // The account's state: the notices on Live and in the bell come from it (SOLAR-641).
  const acct = useAccount();
  // "Set your rate", "Set pack size", Reconnect: open the page that holds that section
  // (SECTION_PAGE) and flash it once; the section scrolls itself into view.
  // The address keeps it as #section, so a reload scrolls back to it (SOLAR-165).
  // arrived: an email's link asked for it, so the page takes the entry it landed on.
  const openSettings = (asked, arrived) => {
    const section = SECTION_ALIAS[asked] || asked, page = SECTION_PAGE[section] || 'system';
    setFlashSection(section); setTab(page); toTop();
    // the new page's entry first, so the #section goes on it, not on the page being left
    writeTab(page, null, arrived);
    history.replaceState(history.state, '', '#' + section);
  };
  const user = useUser();
  // Settings with unsaved plant edits holds the plant where it is; a switch asked for
  // meanwhile bumps switchBlocked, and the save bar says why nothing happened.
  const settingsDirty = useRef(false);
  const [switchBlocked, setSwitchBlocked] = useState(0);

  useEffect(() => { window.track('screen_viewed', { stage: 'dashboard', screen: tab }); }, [tab]);
  // SOLAR-898: leaving Plants with a Reconnect form still open drops the ask, so coming back opens
  // nothing. On the page change, not on the form's unmount: Settings can mount twice as the account loads
  const wasTab = useRef(tab);
  useEffect(() => { if (wasTab.current === 'plants' && tab !== 'plants') reconnectDone(); wasTab.current = tab; }, [tab]);
  // Back from Paystack's card page without paying, on a page outside Settings (which checks it itself).
  useEffect(() => { if (!isSettings(tab)) billingReturn(); }, []);

  const loadNotifs = () => store.request('notifs');
  // ?opened= (a pop-up's tap, which opens Live) is read once, then leaves the address, as
  // ?section= does. ?day= came from pop-ups before SOLAR-727: dropped.
  useEffect(() => {
    const url = new URL(location.href);
    const opened = Number(url.searchParams.get('opened'));
    if (!url.searchParams.has('day') && !url.searchParams.has('opened')) return;
    url.searchParams.delete('day'); url.searchParams.delete('opened');
    history.replaceState(history.state, '', url);
    if (opened) {
      window.track('notification_opened', { source: 'push' });
      readNotifications([opened]).then(loadNotifs).catch(() => {});
    }
  }, []);
  // a pop-up arriving while the app is open: its bell reads again now (sw.js, SOLAR-727)
  useEffect(() => {
    const sw = navigator.serviceWorker;
    if (!sw) return;
    const on = (e) => { if (e.data?.type === 'alert') loadNotifs(); };
    sw.addEventListener('message', on);
    return () => sw.removeEventListener('message', on);
  }, []);

  // The address names the page and plant, so a reload opens them; the saved page is for a
  // bare address (SOLAR-165). ?section= is left for loadMe to read.
  usePageHistory(tab, plantId, (t) => { if (pageOk(TABS, t)) { setTab(t); toTop(); } });
  usePageTitle(tab);

  const loadMe = useCallback(async () => {
    try {
      // The free week or the plan ended with the app open: SignedIn reads the account again and
      // shows the pay screen. The first time, api_me was asked beside SignedIn's first account
      // read, before the logins: asked again if it names a plant they don't, and the account
      // read again beside the plant's first answers rather than before them (SOLAR-722).
      const early = takeMe();
      const listed = new Set(links.accounts.flatMap(a => (a.plants || []).map(p => Number(p.plant_id))));
      let m = await (early || fetchMe());
      if (early && (m.plants || []).some(p => !p.view && !listed.has(p.id))) m = await fetchMe();
      // SOLAR-1008: on first load (early != null), SignedIn just finished reloadAccount() before
      // mounting App; reuse accountNow() instead of firing a duplicate api_account_state RPC.
      const a = early && accountNow() ? accountNow() : await reloadAccount().catch(() => null);
      // signed out meanwhile: App is gone
      if (!mounted.current) return null;
      if (a && a.state === 'ended') { location.reload(); return null; }
      setMe(m);
      const ids = (m.plants || []).map(p => p.id);
      // The address names its plant (?plant=, from an email or a reload); one that isn't the
      // user's falls back quietly. An email's Reconnect button adds section=logins: open
      // Account on the logins, as the in-app Reconnect does.
      // an email's Reconnect: taken out of the address before the page changes, so no history entry keeps it (SOLAR-898)
      reconnectAsked();
      const url = new URL(location.href);
      const linked = Number(url.searchParams.get('plant'));
      // A report or alert footer adds section=notifications: open Notifications.
      // A payment email or Paystack's return adds section=plan: Billing. Update card adds section=payments.
      // An email's Add your plant (?add=plant, link.jsx): Plants, where the section opens Add plant.
      const section = addAsked() ? 'connection'
        : URL_SECTION[url.searchParams.get('section')];
      if (url.searchParams.has('section')) {
        url.searchParams.delete('section'); history.replaceState(history.state, '', url);
      }
      if (section) openSettings(section, true);
      if (ids.includes(linked) && linked !== Number(m.prefs?.lastPlant)) savePrefs({ lastPlant: linked }).catch(() => {});
      const wanted = ids.includes(linked) ? linked
        : m.prefs && ids.includes(Number(m.prefs.lastPlant)) ? Number(m.prefs.lastPlant) : (ids[0] ?? null);
      const cfg = (m.plants || []).find(p => p.id === wanted)?.config;
      // The plant on screen stopped (SOLAR-251): clear its readings, as a switch does.
      toPlant(wanted, cfg);
      setMeErr(null);
      return m;
    } catch (e) { setMeErr(e.message); return null; }
  }, []);
  // Name of the plant just switched to, shown in the status pill until the new
  // snapshot has been on screen for a moment; null the rest of the time.
  const [notice, setNotice] = useState(null);
  useEffect(() => {
    if (!notice) return;
    // A failed load leaves snap null; the pill must not sit on "Switching" forever.
    if (err) { setNotice(null); return; }
    if (!snap) return;
    const t = setTimeout(() => setNotice(null), 2500);
    return () => clearTimeout(t);
  }, [notice, snap, err]);
  // The plant on screen; a new one starts empty (the store) with its own empty-state facts.
  const toPlant = (id, cfg) => {
    setCurrentPlant(id, cfg?.currency, cfg?.timezone);
    if (id !== store.get().plant) { plantNow.days = null; plantNow.sync = null; syncDaysRef.current?.cancel?.(); syncDaysRef.current = null; setCoverage(null); }
    store.setPlant(id);
  };
  const switchPlant = (id) => {
    if (tab === 'system' && settingsDirty.current) { setSwitchBlocked(n => n + 1); return; }
    const plant = (me?.plants || []).find(p => p.id === Number(id));
    window.track('plant_switched');
    setNotice(plantLabel(plant || { id }));
    savePrefs({ lastPlant: Number(id) }).catch(() => {});
    toPlant(Number(id), plant?.config);
    store.request('switch');
  };
  // Fresh-link sync state (0048) rides on every snapshot; the empty-state copy reads
  // it from plantNow.sync during render, so it is assigned here in the render path,
  // before any child renders (an effect would run after they had already painted
  // with the previous value). When the walk lands more days, the logged-days count
  // that drives "only N days so far" is refreshed too, so it does not stick at 2.
  plantNow.sync = snap?.sync ?? null;
  // Vendor totals (including today's placeholder) cannot tell us how many
  // days have covered readings. Only api_plant_days answers that question.
  const syncDaysRef = useRef(null);
  const [coverage, setCoverage] = useState(null);
  const importing = !!snap?.sync?.fetching;
  const step = importing ? snap.sync.days : null;
  plantNow.days = coverage?.plant === plantId && coverage?.importing === importing ? coverage.days : null;
  useEffect(() => {
    if (!snap) return;
    const previous = syncDaysRef.current;
    const now = Date.now();
    // Ask on entry, import start/progress/end and, for thin counts or a
    // failed read, on the first snapshot after a minute. The deadline never schedules a retry.
    if (previous && previous.plant === plantId && previous.importing === importing && previous.step === step) {
      if (previous.cancel || previous.days >= 3) return;
      if (now >= previous.at && now - previous.at < 60000) return;
    }
    previous?.cancel?.();
    const controller = new AbortController();
    const request = { plant: plantId, importing, step, at: now, cancel, days: null };
    syncDaysRef.current = request;
    // Release the pending slot even if the transport never settles on abort.
    const deadline = setTimeout(cancel, 15000);
    function finish() {
      clearTimeout(deadline);
      request.cancel = null;
    }
    function cancel() {
      finish();
      controller.abort();
    }
    fetchPlantDays(controller.signal).then(days => {
      if (controller.signal.aborted || syncDaysRef.current !== request || !mounted.current) return;
      request.days = days;
      setCoverage({ plant: plantId, importing, days });
    }).catch(() => {}).finally(finish);
  }, [snap, plantId, importing, step]);
  // A config save can change which plant is shown (a removed login); the data follows it.
  // A reconnected login also clears the banner, so the gate's list is read again.
  // linked: the link function's answer when a login was just added. A plant it brings that the
  // account didn't have yet is opened on Live, where Setting up and First steps are (SOLAR-174).
  // open: the user just added or switched on these plants, so show the first even if the
  // plant list here still has it from before (SOLAR-450).
  const reloadPlantConfig = (linked, open) => {
    links.refresh();
    const had = new Set((me?.plants || []).map(p => p.id));
    const added = open ? comingOn(linked)[0] : comingOn(linked).find(id => !had.has(id));
    return loadMe().then(() => {
      if (added) { switchPlant(added); go('live'); return; }
      // a saved setting can change the shared trend and 30-day answers too, so they are asked again
      store.request('config');
    });
  };

  // initial load: who am I and which plant, then the data; signed out, nothing is kept. A
  // failed first api_me is asked again on the page's clock (each minute, on coming back).
  const mounted = useRef(true);
  useEffect(() => {
    store.start();
    const firstReq = (m) => {
      // SOLAR-1008: single-plant non-admin accounts show their only plant from api_overview;
      // Plants / About still call requestStates() when opened.
      const ps = m?.plants || [];
      const needStates = ps.length > 1 || ps.some(p => p.view);
      store.request('first', needStates ? undefined : { states: 0 });
    };
    loadMe().then((m) => { firstReq(m); pushResync().catch(() => {}); });
    const off = pageClock.on(() => { if (store.get().plant == null) loadMe().then(firstReq); });
    // Setup takes over with no plant on screen: not the last one's day (SOLAR-769)
    return () => { mounted.current = false; syncDaysRef.current?.cancel?.(); off(); store.stop(); setCurrentPlant(null); };
  }, []);

  // A login removed on another device takes its plants with it, and that device's re-read of
  // the logins (each minute, or on coming back) is the only word this one gets. The plant on
  // screen leaving the list moves the app to the next plant, as a removal here does; with no
  // plant left LinkGate turns to the empty pages (SOLAR-524). Only a plant that was listed and
  // left: a plant just added can reach api_me before the login list.
  const listedIds = links.accounts.flatMap(a => (a.plants || []).filter(p => !p.paused).map(p => Number(p.plant_id)));
  const listedBefore = useRef(listedIds);
  useEffect(() => {
    const was = listedBefore.current;
    listedBefore.current = listedIds;
    if (plantId != null && was.includes(plantId) && !listedIds.includes(plantId)) {
      loadMe().then(() => store.request('reload'));
    }
  }, [listedIds.join()]); // eslint-disable-line react-hooks/exhaustive-deps
  // an admin's viewed plant (SOLAR-425) the plant list no longer has (its owner removed it or his
  // plan ended): read api_me again, which moves off it as a removal does
  const viewedGone = ds.states ? (me?.plants || []).filter(p => p.view && !ds.states[p.id]).map(p => p.id) : [];
  useEffect(() => {
    if (viewedGone.length) loadMe().then(() => store.request('reload'));
  }, [viewedGone.join()]); // eslint-disable-line react-hooks/exhaustive-deps

  const plantLogins = loginsFor(plantId);
  // every login refused (snap.loginCut, the server's reason): cut off at once (SOLAR-385)
  const plantCutOff = !!snap?.loginCut;

  const go = (id) => { setTab(id); toTop(); clearPageHash(); };
  // Alerts seen in a list (the bell's as it closes): read, then
  // the count again. null: every one.
  const readNotifs = (ids) => {
    readNotifications(ids).then(loadNotifs).catch(() => {});
  };
  // Account notices (SOLAR-641): what each one's button opens.
  const noticeAct = {
    pay: () => settlePayment(acct?.due_bill?.id),
    plans: () => go('plans'),
    choose: () => openSettings('connection'),
    billing: () => openSettings('plan'),
  };
  const notices = acctNotices(acct, noticeAct);
  const cards = notices;
  const multi = (me?.plants || []).filter(p => !p.view).length > 1;
  const bell = <NotifBell data={notifs} pinned={notices} multi={multi} onOpen={loadNotifs} onSeen={readNotifs}
                         onSettings={() => openSettings('notifications')} />;
  // a dead login is said in red once, at the top with its Reconnect: no account dot too (SOLAR-899)
  const account = { user, plantCount: me ? (me.plants || []).filter(p => !p.view).length : null, alert: AT.accountAlert(acct, false), onSettings: () => go('prefs'), active: isSettings(tab) };
  const plantMenu = <PlantMenu me={me} plantId={plantId} snap={snap} idleWord={notice ? 'Switching' : 'Connecting'} err={err || slow}
                               onPlant={switchPlant} fallback={snap?.plant?.name}
                               accounts={links.accounts} onStopped={() => openSettings('connection')} onManage={() => openSettings('connection')}
                               deleting={(acct?.plants || []).filter(p => p.deleting).map(p => p.plant)} />;
  // A page's section, from Billing's Reconnect: openSettings; otherwise the page itself
  // key: the loading and loaded pages put it at different child positions; without it the
  // first reading remounted it and Billing's Plan drew its outline twice (SOLAR-281).
  // Plant settings draws from api_me, not the snapshot, so it shares the slot with Settings.
  const settingsPage = tab === 'system'
    ? <pages.PlantSettings key="system" me={me} plantId={plantId} onSaved={reloadPlantConfig}
        flash={flashSection} onFlashed={() => setFlashSection(null)} onDirty={d => { settingsDirty.current = d; }} switchBlocked={switchBlocked} />
    : <pages.SettingsArea key="settings" page={tab} onPage={(p, section) => (section ? openSettings(section) : go(p))}
        me={me} plantId={plantId} onPlantConfigSaved={reloadPlantConfig} links={links}
        flash={flashSection} onFlashed={() => setFlashSection(null)} />;
  // The setup pop-up (SOLAR-963): { plant, at, queue }. It opens by itself once per own plant with
  // questions left, on the plant's first reading; asked marks it so, on every device.
  const [setup, setSetup] = useState(null);
  const openSetup = (at, how) => {
    const left = (me?.plants || []).filter(p => !p.view && p.id !== plantId && firstSteps(me, p.id)?.left.length && !stepMarks(me, p).hidden);
    window.track('setup_opened_done', { how });
    // opened at all counts as asked, so the welcome doesn't follow later by itself
    asked.current.add(plantId);
    const plant = (me?.plants || []).find(p => p.id === plantId);
    if (plant && !stepMarks(me, plant).asked) saveFirstSteps(me, plantId, { asked: true }).then(loadMe).catch(() => {});
    setSetup({ plant: plantId, at, queue: [plantId, ...left.map(p => p.id)] });
  };
  const asked = useRef(new Set());
  const firstRead = readingLive && store.get().plant === plantId;
  useEffect(() => {
    const plant = (me?.plants || []).find(p => p.id === plantId);
    if (!firstRead || setup || !plant || plant.view || asked.current.has(plantId)) return;
    const mine = stepMarks(me, plant);
    if (mine.asked || mine.hidden || !firstSteps(me, plantId)?.left.length) return;
    // the welcome is seen once per account; a later plant starts at its first question (Brynne, 13 Dec)
    const seen = asked.current.size > 0 || Object.values(me.prefs?.firstSteps || {}).some(x => x && x.asked);
    openSetup(seen ? 'first' : 'welcome', 'auto');
  }, [firstRead, plantId, me, !!setup]); // eslint-disable-line react-hooks/exhaustive-deps
  const steps = me && ((v) => <FirstSteps key={plantId} me={me} plantId={plantId} onSaved={reloadPlantConfig} onOpen={(at) => openSetup(at, 'card')} variant={v} />);
  const setupDialog = setup && me && <SetupDialog key={setup.plant} me={me} plantId={setup.plant} at={setup.at} queue={setup.queue}
    onClose={() => setSetup(null)} onSaved={reloadPlantConfig}
    onNext={(id) => { asked.current.add(id); saveFirstSteps(me, id, { asked: true }).then(loadMe).catch(() => {}); setSetup(s => ({ ...s, plant: id, at: 'first' })); switchPlant(id); }} />;

  // ---- not-yet-loaded gate ----
  //
  // The whole frame with skeletons where the data will go. Pages stay live while loading:
  // there is no reason to trap someone on Live because the first snapshot hasn't landed.
  const dataPage = !isSettings(tab) && tab !== 'system';
  // The account (its cards) is in before App mounts, so the skeleton stays up from the first
  // frame until the plant's first update, which brings everything at once (SOLAR-577, SOLAR-707).
  // The Settings area never touches the snapshot: it draws for real, in the same slot loading or
  // loaded, so the first reading doesn't remount it (the Plan section flashed back to its outline).
  // The page greys when today's figures are not now: nothing reporting, or the login stopped (SOLAR-343).
  const old = !!snap && dataPage && plantStatus(snap).faded;
  const Page = snap && { live: pages.LiveTab, solar: pages.SolarTab, home: pages.HomeTab, grid: pages.GridTab, inverters: pages.InvertersTab }[tab];
  return (
    <Frame tabs={TABS} tab={tab} onTab={go} account={account} busy={!snap || undefined} steps={steps}
      strip={<HeadStrip userId={userId} tab={tab} snap={snap} plantId={plantId} ask={dataPage} view={!!(me?.plants || []).find(p => p.id === plantId)?.view}
        ownCut={ownCut(plantId)}
        onDone={() => { loadMe(); store.request('retry', { now: 1 }); }} onReconnect={() => { askReconnect(); openSettings('connection'); }} onPlants={() => openSettings('connection')} />}
      head={snap ? <>{plantMenu}<HeaderStatus snap={snap} />{bell}</>
        : <>{(me?.plants || []).length > 0 && !err ? plantMenu : <PlantMenu fallback={err || slow ? lastPlantName() : <SkelLine w={140} h={16} />} />}
          <HeaderStatus idleWord={notice ? 'Switching' : 'Connecting'} err={err || slow} /><NotifBell disabled /></>}>
      <BillCards userId={userId} acct={acct} notices={cards} tab={tab} />
      <div className={'page' + (old ? ' old' : '')}>
        {!dataPage && settingsPage}
        {dataPage && !snap && <pages.TabSkeleton tab={tab} plant={plantId} cfg={(me?.plants || []).find(p => p.id === plantId)?.config} />}
        {Page && <Page key={JSON.stringify([userId, plantId])} gridHistory={gridHistory} snap={snap} today={today} refreshKey={refreshKey} onOpenSettings={openSettings} />}
      </div>
      {setupDialog}
    </Frame>
  );
}

// Terms and privacy are pages beside the app (terms.html, privacy.html); old ?page= links go there.
const legalPage = new URLSearchParams(location.search).get('page');
if (legalPage === 'terms' || legalPage === 'privacy') {
  location.replace(`${legalPage}.html`);
} else {
  // The worker (sw.js) shows the offline page when a page load fails (SOLAR-592).
  if ('serviceWorker' in navigator) navigator.serviceWorker.register('/sw.js').catch(() => {});
  createRoot(document.getElementById('root')).render(
    <AuthGate fallback={<BootShell />}>{userId => <SignedIn userId={userId} />}</AuthGate>
  );
}

// The pages (tabs.jsx, with flow.jsx and chart.jsx) load once someone is signed in, while
// LinkGate fetches their logins, so the sign-in screen draws without them (SOLAR-143).
// Once per page: signing out and in again reuses the first load. A failed load is tried again
// on the next sign-in.
let pages = {}, pagesLoad = null;
// api_me, asked beside the account's first read rather than after the logins, for the first
// screen to take (App or Setup); every later ask is its own (SOLAR-722)
let meEarly = null;
const takeMe = () => { const p = meEarly; meEarly = null; return p; };
const loadPages = () => pagesLoad || (pagesLoad = import('./tabs.jsx').then(m => { pages = m; },
  (e) => { pagesLoad = null; throw e; }));

export function SignedIn({ userId = null } = {}) {
  const [pages, setPages] = useState('loading'); // loading | ready | failed
  useEffect(() => { loadPages().then(() => setPages('ready'), () => setPages('failed')); }, []);
  // The account's state, read before the first screen: undefined until it answers. Back from a
  // card page, the payment is checked first (checkReturn), so the logins and the state read
  // here already have it (SOLAR-579).
  const [checked, setChecked] = useState(false);
  const [acct, setAcct] = useState(undefined);
  useEffect(() => {
    checkReturn().then(() => {
      setChecked(true); meEarly = fetchMe(); meEarly.catch(() => {});
      askSnapshotEarly(Number(new URL(location.href).searchParams.get('plant')) || lastPlant().i);
      return reloadAccount();
    })
      .then(a => setAcct(a || null), () => setAcct(null));
  }, []);
  // Read again whenever the account is (a login linked, a plan ended): a login whose plants
  // already had their week turns the account ended, and the pay screen shows.
  useEffect(() => {
    const on = () => setAcct(accountNow());
    window.addEventListener('ps-account', on);
    return () => window.removeEventListener('ps-account', on);
  }, []);
  // an unpaid renewal's screens change on their own: read again while they may (link.jsx)
  useAccountWatch(acct);
  // a claimed sign-up link ended with no inverter linked: said once
  const [over, setOver] = useState(false);
  useEffect(() => { if (!acct?.plan_link_over) return; setOver(true); planLinkTold().catch(() => {}); }, [acct]);
  if (pages === 'failed') return <div className="login-fine">The app didn’t load. Check your connection and reload.</div>;
  if (!checked) return <BootShell />;
  if (over) return <PlanLinkCard t={AT.planLink.dead('expired')} button={AT.planLink.goOn} onGo={() => setOver(false)} />;
  return (
    <LinkGate fallback={<BootShell />}>
      {(links) => (pages !== 'ready' || acct === undefined ? <BootShell />
        : acct && acct.state === 'ended' ? <Setup links={links} acct={acct} />
        : hasActivePlant(links.accounts) ? <App links={links} userId={userId} /> : <Setup links={links} acct={acct} />)}
    </LinkGate>
  );
}
