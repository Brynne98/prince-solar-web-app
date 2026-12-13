// ============================================================================
// tabs.jsx — the individual views. Live / Solar / Battery / Grid / Inverters / Settings
// (History lives in chart.jsx as <HistoryView/>)
// Week/Month/Year aggregates come from the live `energy` cache owned by <App>;
// `onNeedEnergy(period)` asks App to lazily fetch a period it hasn't loaded yet.
// ============================================================================
import React from 'react';
import { Icon, MenuList, TrashIcon, StatusPill, requestStates, useUpdates, PickMenu, STEPS, STEP_SUMS, SUM_MODES, YES_NO, StepField, SumBox, WallStatus, cfgFields, firstSteps, fmtAgo, plantStatus, readAgo, REASON_WORD, rowsFrom, saveFirstSteps, stepFix, stepNum, sumOf, sumPatch, toast, useNow, usePlantStore, usePopover, wholeNum } from './app.jsx';
import { BotCheck, FieldLabel, PasswordInput, SignOutButton, explainAuthError, invalidProps, resetAsked, signOutHere, takeResetAsk, useFieldErrors } from './auth.jsx';
import { CalIcon, CalendarPop, DAY_LAST, RangeTip, rangeKwh, DateBar, GapHatch, HEAT_WARM, heldGaps, HM, HistoryView, InverterHistoryChart, Legend, OutagePill, OutageTipRow, gapRuns, gridOffMinutes, niceScale, outageAt, seriesArea, seriesPath, ticksIn, tipLeftFor, useChartSize, useDayPicker, useGlide, usePickedDay } from './chart.jsx';
import { BusyButton, COLORS as CC, pieRows, Card, InfoDot, SectionTitle, Segmented, SharePie, SkelLine, Skeleton, StatTile, Switch, Tip, TipRow, Toggle, dayText, fmtDuration, fmtEnergyParts, fmtEnergySmart, fmtGridPower, fmtGridPowerParts, fmtKwh, fmtPlantTime, fmtPower, fmtPowerParts, gridWord, battWord, fmtMoneySmart, moneySymbol, plantDateStr, plantHour, plantLabel, shiftDate } from './components.jsx';
import { EMAIL_KINDS, PUSH_KINDS, dayFor, dayKnown, dayPeak, deleteAccount, emptyText, fetchEarliest, fetchEmailPrefs, fetchGridToday, fetchHourly, fetchInverterHistory, fetchInverters, fetchPushPrefs, fetchStringHealth, isStale, plantNow, plantToday as plantDayNow, pushState, pushTurnOff, pushTurnOn, realPoints, saveEmailPref, saveLinkRemove, savePlantConfig, savePushPref, syncProgress, withInverters, periodFigs } from './data.jsx';
import { plantTime, serverClock } from './plant-day.mjs';
import { changeWords, pctParts } from '../supabase/functions/_shared/figures.ts';
import { PowerFlow, useFlowMobile } from './flow.jsx';
import { AT, ChooseDialog, Dialog, LinkDialog, PickAfterPay, accountLoading, addAsked, reconnectAsked, reconnectDone, billingReturn, bookChange, changeCard, mayPick, pickLogins, reloadAccount, settlePayment, startPlan, takeAddAsk, takeWantPlan, useAccount } from './link.jsx';
import { sb } from './sb.js';


const FsEnterIcon = () => <svg className="ico ico-sm" viewBox="0 0 16 16" aria-hidden="true"><path d="M2 6V2h4M14 6V2h-4M2 10v4h4M14 10v4h-4" /></svg>;
const FsExitIcon = () => <svg className="ico ico-sm" viewBox="0 0 16 16" aria-hidden="true"><path d="M6 2v4H2M10 2v4h4M6 14v-4H2M10 14v-4h4" /></svg>;

// The Overview's periods, for its switch and its loading copy alike.
const PERIODS = [{ value: 'today', label: 'Today' }, { value: 'week', label: 'Week' }, { value: 'month', label: 'Month' }, { value: 'year', label: 'Year' }, { value: 'lifetime', label: 'Lifetime' }];
// What each Overview card is, for its (?) here and in the loading row alike.
const OV_INFO = {
  made: 'What your panels made, across all inverters.',
  home: 'What your home used, across all inverters.',
  suff: 'How much of what your home used didn’t come from the grid.',
  exp: 'Sent to the grid, paid at your feed-in rate.',
  imp: 'What you bought from the grid.',
  saved: 'An estimate: what your home used that didn’t come from the grid, at your electricity rate.',
  earned: 'What you were paid for what you sent to the grid, at your export rate.',
};

// ---------------------------------------------------------------- LIVE
// ---- loading skeletons ------------------------------------------------------
// Each tab's shape while the first snapshot is still on its way. They sit beside the tab
// they stand in for, so a card added to one is a card missing from the other in plain
// sight. Static chrome — titles, labels, the day picker — draws for real; only values and
// plot areas shimmer. Nothing here fetches: these also draw App's boot shell, which runs
// before the session has been checked.

// The plot area a skeleton cannot draw: the day picker renders for real but locked, the
// legend gets an inert row of its own height, and the chart is a block at the height
// useChartSize gives the real one.
function DayChartSkeleton({ legend, lag }) {
  const pick = useDayPicker(null);
  // inside the loaded chart's own box (ChartShell), so its legend's spacing and phone layout apply too (SOLAR-940)
  return (
    <div className="hv-root">
      {/* Equipment's "to 13:10" takes a line of its own on a phone */}
      <DateBar pick={pick} earliest={null} locked>{lag && <span className="tip hv-lag mono">{NBSP}</span>}</DateBar>
      {legend && <Legend hold />}
      <PlotSkeleton heights={[220, 300]} />
    </div>
  );
}

// A plot area before it can be drawn, at the height useChartSize gives the real chart at this
// card's width (DayLineChart 220/300, DaysBars 170/220). The breakpoint is the card's own
// width, so a CSS rule on the window's width got it wrong at 375px (SOLAR-221).
function PlotSkeleton({ heights, r = 12 }) {
  const [ref, , height] = useChartSize(heights);
  return <div ref={ref}><Skeleton h={height} r={r} /></div>;
}

// A tile's second line, held open while the words for it are still coming: a plain space
// collapses to a zero-height line box, and the tile lands 17px short of the real one.
const NBSP = '\u00a0';
// A card title's right-hand figure ("Best 51.0 kWh on 2 Oct"), held open until it arrives: its
// bold figure is in the mono face, which sets the line 1.5px taller than the title alone, and
// on a phone the figure takes a line of its own under the title.
const RIGHT_HOLD = <b>{NBSP}</b>;

// Where it went / came from, before the day lands: the share bar, then a figure and a label
// per part, each at the height of the real one (SOLAR-221).
// slots: as SharePie's, so the card is the same height loading as loaded (SOLAR-928).
function WiwBodySkeleton({ slots = 2 }) {
  return (
    <div className="pie-wrap" aria-hidden="true">
      <svg className="pie" viewBox="0 0 150 150"><circle className="pie-track" cx="75" cy="75" r="61" /></svg>
      {pieRows(slots, [0, 1].map(i => <div key={i}><span>{NBSP}</span><b><Skeleton w="4.5em" h="1em" r={6} style={{ display: 'inline-block', verticalAlign: 'top' }} /></b></div>))}
    </div>
  );
}

// A readout whose number hasn't arrived. The label is static and draws for real.
function skelVal(w) {
  return <Skeleton w={w} h={19} r={5} style={{ display: 'inline-block', verticalAlign: 'top', marginTop: 3 }} />;
}

// The Overview's cards as LiveTab last drew them for each plant (SOLAR-912), so its loading row
// holds the same cards: 'imp' Imported, 'ask' Saved with no rate (its link, no figure), 'exp'
// Exported, 'earned' Earned. Made, Home, Saved and Independence always show.
const OV_CARDS_KEY = 'synsynk.ovCards';
// One value per plant kept in this browser under `key`: what a page last drew, for its loading outline
const plantMemo = (key) => ({
  read: (plant) => { try { return (JSON.parse(localStorage.getItem(key)) || {})[plant] ?? null; } catch (e) { return null; } },
  save: (plant, v) => { try { const all = JSON.parse(localStorage.getItem(key)) || {}; all[plant] = v; localStorage.setItem(key, JSON.stringify(all)); } catch (e) {} },
});
const ovMemo = plantMemo(OV_CARDS_KEY);
const ovCardsRead = (plant) => { const v = ovMemo.read(plant); return Array.isArray(v) ? v : null; };
const ovCardsSave = ovMemo.save;
// What the plant has, as its pages last drew (SOLAR-940): battery, grid, inverters and Equipment's string
// rows, so Solar, Home, Grid and Equipment load into outlines of the cards they will draw. Not drawn on this
// browser yet: the plant's settings (cfg, api_me) say whether it has a grid; the rest shows.
const shapeMemo = plantMemo('synsynk.shape');
const shapeOf = (plant, cfg) => ({ batt: true, grid: !cfg || cfg.usesGrid !== false, n: 1, strings: 2, dc: true, ...(plant != null && shapeMemo.read(plant)) });
// kept as each page draws; `more`: a page's own counts
function useShapeSave(snap, more) {
  const plant = snap.plant?.id ?? null, f = snap.features || {};
  const v = JSON.stringify({ batt: f.hasBattery !== false, grid: f.hasGrid !== false, ...more });
  React.useEffect(() => { if (plant != null) shapeMemo.save(plant, { ...shapeMemo.read(plant), ...JSON.parse(v) }); }, [plant, v]);
}
// cfg: the plant's saved settings from api_me: the guess for a plant not drawn on this browser yet
const RATE_ASK = 'Add your rate to see this'; // Saved's line with no rate set, in place of its figure, also in its skeleton
// plant: the plant about to draw (App's pick, or on a reload the one last open)
function LiveSkeleton({ cfg, plant }) {
  const shape = shapeOf(plant, cfg);
  // the server's (api_me, SOLAR-804); Saved needs the import rate, an export rate alone still asks (SOLAR-911)
  const has = (plant != null && ovCardsRead(plant)) || (cfg ? [cfg.usesGrid !== false && 'imp', !(cfg.tariff_import > 0) && 'ask',
    !!cfg.exports && 'exp', !!cfg.exports && cfg.tariff_export > 0 && 'earned'].filter(Boolean) : ['imp']);
  const ask = has.includes('ask');
  return (
    <div className="live-grid">
      <div className="overview-section">
        <div className="overview-head">
          <div className="section-title">OVERVIEW</div>
          <Segmented size="sm" value="today" onChange={() => {}}
            options={PERIODS} />
        </div>
        {/* The real tiles in loading mode, with the same second line the live
            ones carry, so the row lands at the same height. */}
        <div className="today-strip">
          <MiniStat loading label="Made" info={OV_INFO.made} />
          <MiniStat loading label="Home" info={OV_INFO.home} />
          {has.includes('imp') && <MiniStat loading label="Imported" info={OV_INFO.imp} />}
          {/* no rate: the live card's "Add your rate" line alone, so the row lands at its height (SOLAR-429) */}
          <MiniStat loading={!ask} label="Saved" info={OV_INFO.saved}
            sub={ask ? <button type="button" className="mini-link" disabled>{RATE_ASK}</button> : undefined} />
          {has.includes('exp') && <MiniStat loading label="Exported" info={OV_INFO.exp} />}
          {has.includes('earned') && <MiniStat loading label="Earned" info={OV_INFO.earned} />}
          <MiniStat loading label="Independence" info={OV_INFO.suff} />
        </div>
      </div>
      <div className="card flow-card">
        <SectionTitle right={<button className="flow-fs-btn" disabled><FsEnterIcon /><span>Fullscreen</span></button>}>POWER FLOW</SectionTitle>
        {/* the summary sentence opens the card, one line of its height */}
        <div className="flow-narrative narr-hold"><Skeleton w={300} h={12} r={6} style={{ maxWidth: '80%' }} /><Skeleton className="narr-2" w={180} h={12} r={6} style={{ maxWidth: '50%' }} /></div>
        {/* sized in CSS to the diagram's proportions, which change with the card width */}
        <Skeleton className="flow-skel" h="auto" r={12} />
      </div>
      <div className="card chart-card">
        {/* The real chart with no data yet: its day picker and legend draw for real and
            the plot area is its own skeleton, so labels show and the height matches. */}
        {/* no Battery or Grid chip a plant without one never draws (SOLAR-940) */}
        <HistoryView today={null} refreshKey={0} locked hasBatt={shape.batt} hasGrid={shape.grid} />
      </div>
    </div>
  );
}

// before the first reading a figure is a dash with this under it, not 0 (SOLAR-623)
const WAITING = 'Waiting for the first reading';

function LiveTab({ snap, today, refreshKey, onOpenSettings }) {
  useShapeSave(snap);
  const a = snap.aggregate;
  const pf = periodFigs(snap);
  const feat = snap.features || {};
  const hasBatt = feat.hasBattery !== false;
  const hasGrid = feat.hasGrid !== false;
  const tz = snap.config?.timezone;
  // Usual charge at this quarter hour: the median of the last week's whole days (SOLAR-905).
  // Fetched on mount / manual refresh; the profile barely moves, and the live snapshot tick
  // (60s) rolls the quarter shown.
  const [hourly, setHourly] = React.useState(null);
  React.useEffect(() => {
    let alive = true;
    fetchHourly(undefined, refreshKey).then((d) => { if (alive) setHourly(d); }).catch(() => {});
    return () => { alive = false; };
  }, [refreshKey]);
  const hourNow = plantHour(tz, snap.updated);
  const quarterNow = Math.floor(Number((/:(\d\d)/.exec(fmtPlantTime(snap.updated, tz) || '') || [])[1]) / 15) * 15;   // "09:45" or "09:45 AM"
  const typicalRow = (hourly && hourly.hours || []).find((h) => Number(h.hour) === hourNow && Number(h.minute) === quarterNow);
  const typicalSoc = typicalRow && typicalRow.soc != null && Number.isFinite(Number(typicalRow.soc))
    ? Math.round(Number(typicalRow.soc)) : null;
  const typicalAt = typicalSoc != null ? String(hourNow).padStart(2, '0') + ':' + String(quarterNow).padStart(2, '0') : null;
  // ---- battery runtime estimate (at current draw, down to the configured reserve) ----
  // Pack figures come from app_config via the snapshot, so these agree with the
  // phone alerts by construction. The literals are only a pre-first-fetch fallback.
  const RESERVE = snap.config?.reserve ?? 20;
  // null until the owner sets the pack size in Settings; no guessing another plant's pack
  const cap = snap.config?.battCapacity ?? null;
  // over a day, hours and minutes stop reading as a time: "about 5 days" (SOLAR-630)
  const fmtDur = (hrs) => hrs >= 24 ? (Math.round(hrs / 24) > 1 ? 'about ' + Math.round(hrs / 24) + '\u00a0days' : 'about a day') : fmtDuration(Math.round(hrs * 60));
  const approx = (hrs) => hrs >= 24 ? '' : '≈ ';
  const fmtEta = (hrs) => {
    const d = new Date(snap.updated.getTime() + hrs * 3600000);
    return fmtPlantTime(d, tz) + ', ' + plantTime(d, tz, { weekday: 'short', day: 'numeric', month: 'short' }, 'en');
  };
  // A silent plant's last figures aren't now: no projection from them. Today's tiles keep
  // the stored totals, as Solar's Today does; only live watts show a dash (SOLAR-348).
  const ps = plantStatus(snap);
  // Old readings grey the page (.page.old, SOLAR-343). A dead login: live watts are dashes,
  // as on a silent plant; Today keeps today's figures (SOLAR-386).
  const cut = !!snap.loginCut;
  const silent = ps.status === 'offline' || cut;
  let battEta = null, battInfo = null;
  if (!hasBatt || silent || ps.faded || ps.none) { /* nothing to estimate */ }
  else if (!cap) { battInfo = 'Add battery size to see this'; } // a link on the flow's battery node
  // The time is the server's (B2): only at 200 W or more, on a fresh reading, size and reserve set.
  else if (a.battToEmpty != null) {
    const hrs = a.battToEmpty / 60;
    battEta = <span className="batt-eta"><span className="bel">{approx(hrs)}<b>{fmtDur(hrs)}</b> until {RESERVE}% reserve</span><span className="bel sub">~{fmtEta(hrs)}</span></span>;
    battInfo = `${fmtDur(hrs)} to empty`;
  } else if (a.battToFull != null) {
    const hrs = a.battToFull / 60;
    battEta = <span className="batt-eta"><span className="bel">{approx(hrs)}<b>{fmtDur(hrs)}</b> to full</span><span className="bel sub">~{fmtEta(hrs)}</span></span>;
    battInfo = `${fmtDur(hrs)} to full`;
  }

  // ---- power-flow fullscreen (wall-dashboard mode) ----
  // Wall mode is a class on the wrapper, with the Fullscreen API asked for on top. An iPad
  // home-screen app has no such API and a browser may refuse; either way the wrapper
  // still covers the page, which on a chromeless screen is the same thing.
  const flowRef = React.useRef(null);
  const [wall, setWall] = React.useState(false);
  const [idle, setIdle] = React.useState(false);
  const idleRef = React.useRef(false);
  const revealedAt = React.useRef(0);
  const stacked = useFlowMobile(wall);
  const fsEl = () => document.fullscreenElement || document.webkitFullscreenElement;
  // Remembered here, not in an effect on `wall`: that effect's first run would clear the
  // flag before the re-enter effect below could read it.
  const rememberWall = on => { try { on ? localStorage.setItem('synsynk.flowFs', '1') : localStorage.removeItem('synsynk.flowFs'); } catch (e) {} };
  const enterWall = () => {
    const el = flowRef.current; if (!el) return;
    // the cards above the flow are Today's (SOLAR-309)
    setWall(true); rememberWall(true); setPeriod('today');
    window.track('wall_view_opened');
    const req = el.requestFullscreen || el.webkitRequestFullscreen;
    try { const p = req && req.call(el); if (p && p.catch) p.catch(() => {}); } catch (e) {}
  };
  const exitWall = () => {
    setWall(false); rememberWall(false);
    const exit = document.exitFullscreen || document.webkitExitFullscreen;
    try { const p = fsEl() && exit.call(document); if (p && p.catch) p.catch(() => {}); } catch (e) {}
  };
  // Esc in real fullscreen is handled by the browser; follow it out
  React.useEffect(() => {
    const onChange = () => { if (!fsEl()) { setWall(false); rememberWall(false); } };
    document.addEventListener('fullscreenchange', onChange);
    document.addEventListener('webkitfullscreenchange', onChange);
    return () => { document.removeEventListener('fullscreenchange', onChange); document.removeEventListener('webkitfullscreenchange', onChange); };
  }, []);
  // After 3 idle seconds the Exit button and cursor hide; a move, tap or key brings them back.
  // A tap that reveals Exit must not also press it: Safari fires its click after the reveal.
  React.useEffect(() => {
    if (!wall) return;
    let t;
    const wake = e => {
      if (idleRef.current && e && e.type === 'pointerdown') revealedAt.current = Date.now();
      idleRef.current = false; setIdle(false);
      clearTimeout(t); t = setTimeout(() => { idleRef.current = true; setIdle(true); }, 3000);
    };
    const onKey = e => { if (e.key === 'Escape') exitWall(); else wake(); };
    wake();
    window.addEventListener('mousemove', wake);
    window.addEventListener('pointerdown', wake);
    window.addEventListener('keydown', onKey);
    return () => {
      clearTimeout(t); idleRef.current = false; setIdle(false);
      window.removeEventListener('mousemove', wake); window.removeEventListener('pointerdown', wake); window.removeEventListener('keydown', onKey);
    };
  }, [wall]);
  // A wall tablet must not lock itself while showing the flow. The lock drops whenever the
  // page is hidden, so it is asked for again on return.
  React.useEffect(() => {
    if (!wall || !('wakeLock' in navigator)) return;
    let lock = null, pending = false, gone = false;
    const ask = () => {
      if (gone || pending || document.visibilityState !== 'visible' || (lock && !lock.released)) return;
      pending = true;
      navigator.wakeLock.request('screen').then(l => {
        pending = false;
        if (gone) { l.release().catch(() => {}); return; }
        // the system can drop it while the page is showing (low power); ask again
        lock = l; l.addEventListener('release', ask);
      }).catch(() => { pending = false; });
    };
    ask();
    document.addEventListener('visibilitychange', ask); // reuse-check: allow (the screen wake lock, not readings)
    return () => { gone = true; document.removeEventListener('visibilitychange', ask); if (lock) lock.release().catch(() => {}); };
  }, [wall]);
  // Both layouts are HTML at screen sizes, so on a wall the diagram is zoomed to fill the
  // room under the sentence (SOLAR-39). It is measured at zoom 1 and set back in the same
  // task, so the observer sees one settled size and cannot feed itself.
  React.useEffect(() => {
    const wrap = flowRef.current;
    if (!wall || !wrap) return;
    const card = wrap.querySelector('.flow-card');
    const fit = () => {
      const m = wrap.querySelector('.mflow, .pflow'), n = wrap.querySelector('.flow-narrative');
      if (!m || !n) return;
      wrap.style.setProperty('--wall-zoom', '1');
      // Today's cards grow with the zoom too, out of the same height, so they count
      // on both sides (SOLAR-550). Hidden on a phone, they measure 0.
      const s = wrap.querySelector('.today-strip'), sH = s ? s.offsetHeight : 0;
      const room = card.clientHeight + sH - n.offsetHeight - parseFloat(getComputedStyle(n).marginBottom);
      const mW = m.offsetWidth, mH = m.offsetHeight;
      if (!mW || !mH) return;
      const z = Math.min(card.clientWidth / mW, room / (mH + sH));
      if (!(z > 0)) return;
      wrap.style.setProperty('--wall-zoom', z.toFixed(3));
      // the cards' borders and icons don't shrink, so under zoom 1 they stand a little taller than counted
      const z2 = s ? (room - s.offsetHeight) / mH : z;
      if (z2 > 0 && z2 < z) wrap.style.setProperty('--wall-zoom', z2.toFixed(3));
    };
    const ro = new ResizeObserver(fit);
    [card, wrap.querySelector('.flow-narrative'), wrap.querySelector('.mflow, .pflow')].forEach(el => el && ro.observe(el));
    return () => { ro.disconnect(); wrap.style.removeProperty('--wall-zoom'); };
  }, [wall, stacked]);
  // remember the dashboard: if we left in fullscreen, re-enter on the first interaction
  // (browsers require a user gesture, so we can't auto-enter on load alone)
  React.useEffect(() => {
    let armed = false;
    try { armed = localStorage.getItem('synsynk.flowFs') === '1'; } catch (e) {}
    if (!armed) return;
    const resume = () => { cleanup(); enterWall(); };
    const cleanup = () => { window.removeEventListener('pointerdown', resume); window.removeEventListener('keydown', resume); };
    window.addEventListener('pointerdown', resume, { once: true });
    window.addEventListener('keydown', resume, { once: true });
    return cleanup;
  }, []);

  // ---- period overview: Today / Week / Month / Year / Lifetime ----
  const [period, setPeriod] = React.useState('today');
  // every period's figures and trend: the server's one set (periodFigs, SOLAR-795). Today has none
  // before its first reading: a dash (D2); a period not sent yet: its bar
  const fig = pf[period];
  const pending = period !== 'today' && !fig;
  const rate = snap.config?.tariffImport ?? 0;
  const rateExp = snap.config?.tariffExport ?? 0;
  // stored import even when the grid is off now: a period still holds the times it was on (SOLAR-418);
  // today on a plant with no grid reads 0 (D3, the server's: plants.now_build, SOLAR-799)
  const pPv = fig?.pv ?? null, pLoad = fig?.load ?? null, pImp = fig?.imp ?? null, pExp = fig?.exp ?? null;
  // Independence = 1 - imported / home, 0 to 100%, once home is above 0; Saved = (home -
  // imported) x rate, no export income (D3); none with no rate. Both the server's (SOLAR-715), as
  // shown (SOLAR-807)
  const pSaved = fig?.saved ?? null;
  // Exported and Earned only when the owner turns them on in Settings (SOLAR-884)
  const showExport = !!snap.state?.grid?.exports;   // the server's (SOLAR-804)
  // grid switched off by the owner: no grid card on any period, even one that imported (SOLAR-909)
  const showImp = hasGrid;
  // The trend against the period before: today against yesterday up to the same plant minute,
  // week, month and year their whole finished days (SOLAR-793); the server's, in the period's
  // figures (D4). { none } when too little to compare. The card then shows no trend line; its (?)
  // says why (SOLAR-713).
  const tr = fig?.trend || null;
  const pick = (k) => (!tr ? null : tr.none ? NO_TREND : tr[k] || null);
  const tGen = pick('pv'), tCon = pick('load'), tImp = pick('imp'), tSuff = pick('independence'), tSaved = pick('saved');
  const tExp = pick('exp'), tEarned = pick('earned');
  const cmpVs = { today: 'vs yesterday', week: 'vs last week', month: 'vs last month', year: 'vs last year' }[period];
  // the (?)'s second line (SOLAR-713): when the trend compares with and the figure then, both
  // the server's (trends are worked out every 5 minutes, the figures every minute), or why
  // there is no trend
  const when = trendWhen(period, tr, tz);
  // a comparison is [when, figure then]: the (?) draws them on two lines under a rule (SOLAR-913)
  const note = (t, fmt) => !t || !when ? null : t.none ? when : t.prev == null ? null : [when, fmt(t.prev)];
  const kwh = (v) => fmtEnergyParts(v).join(' ');
  // Lifetime: from the inverters' own counters, the words the Solar, Home and Grid Lifetime tiles
  // use; from the day rows, from when (SOLAR-795)
  const life = (key) => period !== 'lifetime' ? null : counted(pf, key) ? OWN_TOTAL : lifetimeStart(pf.since);
  const nGen = note(tGen, kwh) || life('pv'), nCon = note(tCon, kwh) || life('load'), nImp = note(tImp, kwh) || life('imp'), nSaved = note(tSaved, fmtMoneySmart);
  const nExp = note(tExp, kwh) || life('exp'), nEarned = note(tEarned, fmtMoneySmart);
  const nSuff = note(tSuff, (v) => pctParts(v).join(''));

  // Overview's cards, drawn under the chart and, in fullscreen, above the flow (SOLAR-309). Their
  // energy figures share the period's one unit, the server's (fig.unit, plants.shown_unit)
  const madeT = <MiniStat key="made" loading={pending} label="Made" value={fmtEnergyParts(pPv, fig?.unit)} color={CC.pv} trend={tGen} trendVs={cmpVs} trendNote={nGen}
        info={OV_INFO.made} />;
  const homeT = <MiniStat key="home" loading={pending} label="Home" value={fmtEnergyParts(pLoad, fig?.unit)} color={CC.load} trend={tCon} trendInvert trendVs={cmpVs} trendNote={nCon}
        info={OV_INFO.home} />;
  const suffT = <MiniStat key="suff" loading={pending} label="Independence" value={pctParts(fig?.independence)} color={CC.soc} trend={tSuff} trendVs={cmpVs} trendNote={nSuff}
        info={OV_INFO.suff} />;
  const impT = showImp
    && <MiniStat key="imp" loading={pending} label="Imported" value={fmtEnergyParts(pImp, fig?.unit)} color={CC.grid} trend={tImp} trendInvert trendVs={cmpVs} trendNote={nImp}
        info={OV_INFO.imp} />;
  const expT = <MiniStat key="exp" loading={pending} label="Exported" value={fmtEnergyParts(pExp, fig?.unit)} color={CC.grid}
        trend={tExp} trendVs={cmpVs} trendNote={nExp} info={OV_INFO.exp} />;
  const savedT = <MiniStat key="saved" loading={pending && rate > 0} label="Saved" color="var(--money)"
        value={rate > 0 ? fmtMoneySmart(pSaved) : null}
        trend={tSaved} trendDeltaFmt={fmtMoneySmart} trendVs={cmpVs} trendNote={nSaved}
        // no rate yet: no figure, only the line that opens Settings on Tariff, so the card stays short
        sub={!(rate > 0) ? <button type="button" className="mini-link" onClick={() => onOpenSettings('tariff')}>{RATE_ASK}</button> : undefined}
        info={OV_INFO.saved} />;
  // SOLAR-884: Exported and Earned only with the owner's switch on (the server's exports); Earned
  // only with an export rate, worked out on the server (plants.now_figures)
  const earnedT = rateExp > 0 && <MiniStat key="earned" loading={pending} label="Earned" color="var(--money)" value={fmtMoneySmart(fig?.earned ?? null)}
        trend={tEarned} trendDeltaFmt={fmtMoneySmart} trendVs={cmpVs} trendNote={nEarned} info={OV_INFO.earned} />;
  // the cards drawn, kept for the loading row's next open (SOLAR-912)
  const ovCards = [showImp && 'imp', !(rate > 0) && 'ask', showExport && 'exp', showExport && !!earnedT && 'earned'].filter(Boolean).join();
  // keyed by the answer's own plant, so a switch mid-draw can't file one plant's cards under another
  const ovPlant = snap.plant?.id ?? null;
  React.useEffect(() => { if (ovPlant != null) ovCardsSave(ovPlant, ovCards.split(',').filter(Boolean)); }, [ovCards, ovPlant]);
  const strip = (
    <div className="today-strip" data-today={period === 'today' || undefined}>
      {madeT}{homeT}{impT}{savedT}
      {showExport && expT}{showExport && earnedT}
      {suffT}
    </div>
  );

  return (
    <>
    <div className="live-grid">
      <div className="overview-section">
        <div className="overview-head">
          <SectionTitle>OVERVIEW</SectionTitle>
          <Segmented size="sm"
            options={PERIODS}
            value={period} onChange={setPeriod} />
        </div>
        {strip}
        {period !== 'today' && histLoading() && <p className="overview-loading">{HIST_LOADING}: these totals grow as it comes in.</p>}
      </div>
      <div className={'flow-fs-wrap' + (wall ? ' wall' : '') + (wall && idle ? ' idle' : '')} ref={flowRef}>
        {wall && (
          // Exit on the left, so the status sits flush right whether Exit shows or hides
          <div className="wall-bar">
            <button className="flow-fs-btn wall-exit"
              onClick={() => { if (Date.now() - revealedAt.current > 400) exitWall(); }}>
              <FsExitIcon /><span>Exit</span>
            </button>
            <WallStatus snap={snap} />
          </div>
        )}
        {wall && strip}
        <Card className="flow-card">
          {!wall && <SectionTitle right={
            <button className="flow-fs-btn" onClick={enterWall}>
              <FsEnterIcon /><span>Fullscreen</span>
            </button>
          }>POWER FLOW</SectionTitle>}
          <PowerFlow agg={a} day={pf.today} inverters={(snap.state.total || 0) - (snap.state.notReporting || 0)} total={snap.state.total || 0} battInfo={battInfo} onBattInfo={hasBatt && !cap && !wall ? () => onOpenSettings('battery') : undefined} typicalSoc={typicalSoc} typicalAt={typicalAt} features={feat} wall={wall} waiting={ps.none} silentSince={silent ? readAgo(ps.last.getTime()) : null} loginCut={cut}
            pausedSince={!silent && ps.faded ? readAgo(ps.last.getTime()) : null} />
        </Card>
      </div>

      <Card className="chart-card">
        <HistoryView today={today} refreshKey={refreshKey} rev={snap.state.dayRev} silent={silent} hasBatt={hasBatt} hasGrid={hasGrid} />
      </Card>


    </div>
    </>
  );
}

// A trend too thin to show: the slice it compares with has under 90% of its minutes (D4)
const NO_TREND = { none: true };
// What an Overview trend's (?) says (SOLAR-713): "Yesterday up to 21:23", from where the server's
// matching slice ends (tr.cut, epoch s); "Last week up to Mon", whole days to tr.to (SOLAR-793); or,
// with nothing to compare, why. tr: the period's trends; tz: the plant's zone. A month (a year)
// back is yesterday's day of the month, or that month's last day (on 31 Mar, 28 Feb; SOLAR-793).
function trendWhen(period, tr, tz) {
  const word = { today: 'yesterday', week: 'last week', month: 'last month', year: 'last year' }[period];
  if (!word || !tr) return null;
  // SOLAR-793: a period's first day has no whole day to compare yet
  if (tr.none && tr.why === 'first-day') return 'No whole day this ' + period + ' yet. Trend shows from tomorrow.';
  if (tr.none) return period === 'today' ? 'No trend: yesterday has too few readings to compare.'
    : 'No trend: some days this ' + period + ' or ' + word + ' have no readings.';
  // week, month, year: whole finished days, to tr.to, the period before's last one (SOLAR-793)
  if (period !== 'today') return !tr.to ? null : { week: 'Last week up to ' + dayText(tr.to, { weekday: 'short' }),
    month: 'Last month up to ' + dayText(tr.to, { day: 'numeric', month: 'short' }),
    year: 'Last year up to ' + dayText(tr.to, { day: 'numeric', month: 'short', year: 'numeric' }) }[period];
  if (tr.cut == null || !tz) return null; // an answer from before 0299, until its next refresh
  return 'Yesterday up to ' + fmtPlantTime(new Date(tr.cut * 1000), tz);
}
// t: the server's trend (D4): { as: 'pct' | 'delta', pct, delta, prev }. No hover: what it compares
// with is said once, in the card's (?) (SOLAR-713).
function TrendBadge({ t, unit = '%', invert, deltaFmt }) {
  // the words are the emails' too (figures.ts changeWords, SOLAR-794). The server compares the figures
  // as shown, so the same figure both sides is 0 (SOLAR-729), but Saved's %: that is the shown kWh's,
  // so the same rand both sides may carry one (SOLAR-754). Flat (dead flat, or R0 both times): no arrow
  const w = changeWords(t, unit, deltaFmt);
  if (!w) return null;
  if (w.flat) return <span className="trend-badge flat">{w.abs}</span>;
  const up = w.n >= 0;
  const good = invert ? !up : up;
  return <span className={'trend-badge ' + (good ? 'good' : 'bad')}>{up ? '▲' : '▼'} {w.abs}</span>;
}
// value: text, or [number, unit] (fmtEnergyParts) for the number, then a smaller unit, so the figure reads first
const unitSplit = (v) => (Array.isArray(v) && v[1] ? <>{v[0]}<span className={'mv-unit' + (v[1] === '%' ? ' pct' : '')}>{v[1]}</span></> : Array.isArray(v) ? v[0] : v);
// trendVs: the short words after the trend, "vs yesterday". trendNote: the (?)'s second line, or [when, figure then],
// when the trend compares with or why there is none (SOLAR-713). value null with a sub: the
// label and the sub alone, no figure or trend line (Saved with no rate)
function MiniStat({ label, value, color, sub, info, trend, trendUnit, trendInvert, trendVs, trendDeltaFmt, trendNote, loading }) {
  const arrow = !loading && trend != null && !trend.none;
  const bare = !loading && value == null && sub;
  const note = !loading && !bare && trendNote;
  return (
    <Card className="mini-stat">
      <div className="mini-label">
        {/* the whole label opens the (?)'s bubble, so a phone, which has no room for the
            dot, still opens it with a tap (SOLAR-348) */}
        <Tip className="ml-text" text={info && (!note ? info : Array.isArray(note)
          ? <>{info}<span className="ib-cmp"><span className="ib-when">{note[0]}</span><span className="ib-val">{note[1]}</span></span></>
          : <>{info}<span className="ib-note">{note}</span></>)}>
          {label}{info && <InfoDot bare />}</Tip>
      </div>
      {/* a shimmer beats an em-dash: switching to Week/Month refetches, and "—" reads as
          "no data" rather than "fetching" */}
      {bare ? null : loading
        ? <div className="mini-value mono" style={{ position: 'relative' }}>{NBSP}<Skeleton w="70%" h="auto" style={{ position: 'absolute', top: 0, bottom: 0, left: 0 }} /></div>
        : <div className="mini-value mono" style={{ color }}><span className="mv-num">{unitSplit(value)}</span></div>}
      {/* the trend line always keeps its height, empty while loading or with nothing to
          compare, so switching period doesn't make the row jump (SOLAR-429) */}
      {!bare && <div className="mini-trend">{arrow ? <><TrendBadge t={trend} unit={trendUnit} invert={trendInvert} deltaFmt={trendDeltaFmt} />{trendVs}</> : NBSP}</div>}
      {sub && <div className="mini-sub">{sub}</div>}
    </Card>
  );
}


// ---------------------------------------------------------------- SOLAR
// What the panels made (now, today, week, month, year, lifetime), a day's solar line
// with its peak, where that solar went, when the battery fills, the strings as they
// read now, and the last 30 days.


// Two kWh figures with one unit when they share it ("6.0 of 12.0 kWh"), each its own when one
// passes 10,000 kWh ("600.0 kWh of 12.0 MWh")
function kwhPair(a, b, sep) {
  const [x, u] = fmtEnergyParts(a), [y, v] = fmtEnergyParts(b);
  return (u === v || !u ? x : x + ' ' + u) + sep + y + (v ? ' ' + v : '');
}
// SOLAR-715, SOLAR-795: every energy figure is the server's, from one function (plants.now_figures),
// read through periodFigs (data.jsx) only: each period's totals, flows, saved, independence and
// trend, and the last 30 days.
// one figure for every period: { today, week, month, year, lifetime }, null each until the answer
const periodFig = (pf, key) => Object.fromEntries(PERIODS.map(({ value: k }) => [k, pf[k]?.[key] ?? null]));
const FIG_KEYS = ['pv', 'load', 'imp', 'exp', 'chg', 'dischg'];
// The last 30 days, today last: { date, pv … dischg }; null until the answer
function useFigDays(pf) {
  const days = pf.days;
  return React.useMemo(() => (!days ? null : days.map(r => ({
    date: r[0], ...Object.fromEntries(FIG_KEYS.map((k, i) => [k, r[1 + i]])),
  }))), [days]);
}

// "since 25 May 2026" from the first month with solar (the server's, YYYY-MM-DD). The day
// comes from the earliest daily row when it sits in that month.
function lifetimeSince(since, earliest) {
  const ym = since && since.slice(0, 7);
  return ym && 'since ' + (earliest && earliest.startsWith(ym)
    ? dayText(earliest, { day: 'numeric', month: 'short', year: 'numeric' })
    : dayText(ym + '-01', { month: 'short', year: 'numeric' }));
}
// The Lifetime tile's (?): the inverters' own totals (Equipment) count from their install,
// so they can be larger (SOLAR-675).
function lifetimeInfo(since) {
  return since ? lifetimeStart(since) + ' Each inverter’s total counts from its own install.' : null;
}
const lifetimeStart = (since) => since ? 'History here starts ' + dayText(since.slice(0, 7) + '-01', { month: 'short', year: 'numeric' }) + '.' : null;
// a lifetime total from the inverters' own counters, not the day rows (SOLAR-795)
const counted = (pf, key) => (pf.lifetime?.counted || []).includes(key);
const OWN_TOTAL = 'Each inverter’s own total since it was installed.';
// The Lifetime tile's second line and (?): no since line on the inverters' own counters (SOLAR-789)
const lifetimeLines = (pf, earliest, key) => counted(pf, key)
  ? [null, false, OWN_TOTAL] : [lifetimeSince(pf.since, earliest), false, lifetimeInfo(pf.since)];

const WIW_INFO = {
  // the inverters' own use is the gap to the Home, Solar and battery figures (SOLAR-675)
  solar: 'Solar goes to the house first, then the battery, then the grid. The inverters use some energy themselves, so this can differ from Home and the battery figures.',
  home: 'The house uses solar first, then the battery, then the grid. The inverters use some energy themselves, so this can differ from Solar and the battery figures.',
  grid: 'Imported power goes to the house first, then the battery. Power sent out came from solar first, then the battery. Worked out from the readings, so it can come in a little under Today.',
};
// A part of a page whose answer failed, with a way to ask again
function LoadFailed({ onRetry }) {
  return <div className="solar-note">Couldn’t load. <button type="button" className="mini-link" onClick={onRetry}>Try again</button></div>;
}
// Solar, Home and Grid's last-30-days card body: why there are no bars yet, or the bars.
function DaysPanel({ daily, onRetry, rows, ...bars }) {
  if (daily === false) return <LoadFailed onRetry={onRetry} />;
  if (!daily) return <PlotSkeleton heights={[170, 220]} r={10} />;
  if (rows.length < 2) return <div className="solar-note">{emptyText(plantNow.days)}</div>;
  return <DaysBars rows={rows} {...bars} />;
}
// The total tiles of Solar, Home and Grid (now, today, week…): a kWh figure in the page's
// colour.
// While the history loads, Week to Lifetime hold only the days in so far: they say so (SOLAR-624).
const HIST_LOADING = 'Still loading history';
const histLoading = () => syncProgress(plantNow.sync) != null;
const PAST_TODAY = ['THIS WEEK', 'THIS MONTH', 'THIS YEAR', 'LIFETIME'];
// none: no reading yet, so a missing figure is a dash, not a load that never ends (SOLAR-623).
// TODAY with no figure has no reading today yet: a dash too, not a shimmer all day (SOLAR-648).
// The other periods are null only while their days load.
const totalTile = (accent) => (label, v, sub, none, info) => {
  const [n, u] = fmtEnergyParts(v);
  const noToday = v == null && label === 'TODAY';
  return <StatTile label={label} info={info} value={n} unit={u} accent={accent} loading={v == null && !none && !noToday}
    sub={none && v == null ? WAITING : noToday ? 'No readings today' : PAST_TODAY.includes(label) && histLoading() ? HIST_LOADING : sub || NBSP} />;
};

// The row above the figure tiles, the Overview's own head (SOLAR-922) with no title (Brynne): Grid's
// Imported | Exported switch where the Overview's periods sit, always (SOLAR-889; Show export is the
// Overview's only). Solar and Home have no row: their tiles start at the top (Brynne, 11 Dec); Grid's
// skeleton holds a hidden copy of the switch so its tiles don't jump when it loads.
const GRID_VIEWS = [{ value: 'imp', label: 'Imported' }, { value: 'exp', label: 'Exported' }];
const TileSwitchRow = ({ children }) => (
  <div className="overview-head">
    {children || <div aria-hidden="true" style={{ visibility: 'hidden' }}><Segmented size="sm" options={GRID_VIEWS} value="imp" onChange={() => {}} /></div>}
  </div>
);

// ---------------------------------------------------------------- PANELS
// Is every panel string doing its usual share? (SOLAR-51, mocked with all ten states first.)
// Each string's share of the solar is steady day to day, so a string well below its usual
// share by this time of day, on a day with real sun, is worth naming. Volts, amps and the old
// "check" badge (which lit on empty inputs floating near 1.5 V) are gone.
// Which strings fall short, and the check's stage, are the server's (api_string_health, SOLAR-794).

// The server's name for it (private.inv_name, SOLAR-937): the owner's own, else Inverter 1, 2 in the
// plant's list order (SOLAR-936, pick 5), as alerts name it too; the serial when the answer has none.
export const invName = inv => inv.name || inv.sn;
// The brand's parallel role (its model field: M1 main, S2, S3 the second, third unit), in words
export const invRole = (model) => ({ M1: 'Main', S2: 'Second', S3: 'Third', S4: 'Fourth' })[model] || null;

// The verdict from api_string_health plus the snapshot: which state, the alerts, and per
// inverter what its line says. The state, the inverters not reporting and night are the server's
// (plants.string_check, SOLAR-817); this only words them. Pure, so every state can be checked
// without a screen.
// the string check's inverters in the page's order (SOLAR-938), so its alerts read Inverter 1 before 2
const inPageOrder = (h, invs) => invs.map(i => (h.inverters || []).find(x => x.sn === i.sn)).filter(Boolean);
export function panelsVerdict(h, snap, now) {
  const bySn = Object.fromEntries((h.inverters || []).map(i => [i.sn, i]));
  const silent = snap.inverters.filter(inv => (h.silent || []).includes(inv.sn));
  const alerts = [];
  const broken = {};
  inPageOrder(h, snap.inverters).forEach(hi => hi.strings.forEach(st => {
    // a stopped string is broken; one shown after the check (no shares) is not one it compared
    if (st.deadSince || st.alert === 'nothing') broken[hi.sn] = (broken[hi.sn] || 0) + 1;
    if (!st.alert) return;
    const multi = hi.strings.filter(x => 'todayPlantShare' in x).length >= 2;
    const inv = snap.inverters.find(x => x.sn === hi.sn) || { sn: hi.sn };
    alerts.push({ kind: st.alert, inv, no: st.no, multi, usual: multi ? st.usualInvShare : st.usualPlantShare, today: multi ? st.todayInvShare : st.todayPlantShare });
  }));
  const state = h.state, night = !!h.night;
  const lines = snap.inverters.filter(inv => bySn[inv.sn]).map(inv => {
    const n = bySn[inv.sn].strings.length;
    const quiet = silent.includes(inv);
    return {
      sn: inv.sn, name: invName(inv), kwh: quiet ? null : inv.pvToday,
      sub: quiet ? (inv.readAt ? 'No readings since ' + readAgo(inv.readAt, now) : 'No readings')
        : broken[inv.sn] ? (n - broken[inv.sn]) + ' of ' + n + ' strings working'
        : n + (n === 1 ? ' string' : ' strings'),
    };
  });
  return { state, alerts, lines, silent, night };
}

// One day of one reading as a line across the whole day: solar (drawn at 0 W too, SOLAR-179),
// grid power signed (+ bought, − exported), or the battery's charge
// on a fixed 0-100% scale with the reserve dashed.
// The reading under the pointer shows beside it. As on Live, dragging across the chart with
// a mouse totals the energy between the two times (`sums` names the + and − parts). Callers
// key it by date, so a new day starts with no range.
// `importScale` (Grid): the scale is set by what came in, at least 2 kW, and the side below
// zero is always a third of it, as on an import day; a bigger export is cut off at the bottom,
// and the hover and drag totals still give its real size (SOLAR-72).
// `outages` (Grid): runs of 5-minute buckets the grid was down, shaded as on Equipment's supply chart.
// `blank`: today before its first reading, the empty day's axes instead of `empty` in words (SOLAR-769).
function DayLineChart({ points, field, color, label, pct, reserve, empty, sums, importScale, outages, blank, day }) {
  const [ref, width, height] = useChartSize([220, 300]);
  const [hover, setHover] = React.useState(null);
  const [sel, setSel] = React.useState(null);    // [i0, i1] the selected range
  const [drag, setDrag] = React.useState(null);  // the range while it is being dragged
  const dragRef = React.useRef(null);
  const mobile = width < 560;
  const v = i => points[i][field];
  const has = [];
  points.forEach((p, i) => { if (p[field] != null) has.push(i); });
  const hp = hover != null && points[hover] && v(hover) != null ? hover : null;
  let dmin = 0, dmax = 0;
  has.forEach(i => { dmax = Math.max(dmax, v(i)); dmin = Math.min(dmin, v(i)); });
  const scale = pct ? { lo: 0, hi: 100, ticks: [0, 25, 50, 75, 100] }
    : importScale ? (() => {
        const up = niceScale(0, Math.max(2000, dmax), 3);
        const step = up.ticks[1] - up.ticks[0];
        const down = step * Math.max(1, Math.round(up.hi / 3 / step));
        const t = [];
        for (let v = -down; v <= up.hi + step / 2; v += step) t.push(Math.round(v));
        return { lo: -down, hi: up.hi, ticks: t };
      })()
    : niceScale(dmin, dmax, 4);
  // the scale's ends glide to a new reading's; another day or plant takes them at once (SOLAR-960)
  const [lo, hi] = useGlide([scale.lo, scale.hi], plantNow.plant + '|' + day + '|' + (has.length > 0));
  const ticks = ticksIn(scale.ticks, lo, hi);
  let body = null, tip = null;
  if (has.length || blank) {
    const i0 = 0, i1 = points.length - 1;
    const m = { l: mobile ? 32 : 38, r: 12, t: 24, b: 30 };
    const innerW = Math.max(40, width - m.l - m.r), innerH = height - m.t - m.b;
    const clipId = 'dlc-' + field;
    // the x axis is the whole day, 00:00 to 24:00, so today's line stops at the last reading
    // rather than stretching to fill the width
    const t0 = 0, t1 = 1440;
    const x = i => m.l + ((points[i].t - t0) / Math.max(5, t1 - t0)) * innerW;
    const y = val => m.t + innerH - ((val - lo) / (hi - lo)) * innerH;
    // a missing bucket breaks the line; so does a grid-off one: the red band says it, not a 0 W line (SOLAR-421)
    const off = i => (outages || []).some(([a, b]) => { const s = Math.round(points[i].t / 5); return s >= a && s <= b; });
    const gaps = gapRuns(i0, i1, i => v(i) == null && !off(i));
    const yAt = i => v(i) == null || off(i) ? null : y(v(i));
    const line = seriesPath(i0, i1, x, yAt);
    const area = seriesArea(i0, i1, x, yAt, y(0));
    const step = mobile ? 360 : 180;
    const xt = [];
    for (let t = Math.ceil(t0 / step) * step; t <= t1; t += step) xt.push(t);
    const xt5 = t => m.l + ((t - t0) / Math.max(5, t1 - t0)) * innerW;
    const idxAt = (clientX, el) => {
      const mx = clientX - el.getBoundingClientRect().left;
      const t = t0 + ((mx - m.l) / innerW) * (t1 - t0);
      return Math.max(i0, Math.min(i1, Math.round((t - points[0].t) / 5)));
    };
    const fmt = val => (pct ? Math.round(val) + '%' : field === 'grid' ? fmtGridPower(val) : fmtPower(val));
    // drag-to-range is a mouse interaction, as on Live; a tap on a phone just reads a point
    const canRange = !!sums && !mobile;
    const onDown = e => {
      if (!points.length) return;
      const i = idxAt(e.clientX, e.currentTarget);
      if (!canRange || e.pointerType !== 'mouse') { setHover(i); return; }
      dragRef.current = { i0: i, i1: i }; setSel(null); setHover(null); setDrag({ i0: i, i1: i });
    };
    const onMove = e => {
      if (!points.length) return;
      const i = idxAt(e.clientX, e.currentTarget);
      if (dragRef.current) { dragRef.current = { ...dragRef.current, i1: i }; setDrag({ ...dragRef.current }); } else setHover(i);
    };
    const onUp = () => {
      const d = dragRef.current; if (!d) return;
      dragRef.current = null; setDrag(null);
      const a = Math.min(d.i0, d.i1), b = Math.max(d.i0, d.i1);
      setSel(b - a >= 1 ? [a, b] : null);
    };
    const band = drag ? [Math.min(drag.i0, drag.i1), Math.max(drag.i0, drag.i1)] : sel;
    body = (
      <svg width={width} height={height} className="chart-svg" role="img" aria-label={label + ' over the day'} style={{ cursor: 'crosshair' }}
        onPointerMove={onMove} onPointerDown={onDown} onPointerUp={onUp}
        onPointerLeave={() => { setHover(null); onUp(); }}>
        <defs><GapHatch /></defs>
        {gaps.map(([a, b]) => <rect key={'gap' + a} x={x(a)} y={m.t} width={x(b) - x(a)} height={innerH} fill="url(#gaphatch)" />)}
        {/* today's holes being fetched, striped as Live's (SOLAR-900) */}
        {heldGaps(day).map(([a, b]) => <rect key={'held' + a} x={xt5(a * 5)} y={m.t} width={xt5(b * 5) - xt5(a * 5)} height={innerH} fill="url(#gaphatch)" />)}
        {(outages || []).map(([a, b]) => (
          <rect key={'o' + a} x={xt5(Math.max(t0, a * 5 - 2.5))} y={m.t} width={Math.max(2, xt5(Math.min(t1, b * 5 + 2.5)) - xt5(Math.max(t0, a * 5 - 2.5)))} height={innerH} fill="var(--bad)" fillOpacity="0.18" />
        ))}
        {ticks.map((t, k) => (
          <g key={k}>
            <line x1={m.l} x2={m.l + innerW} y1={y(t)} y2={y(t)} stroke={t === 0 ? 'rgba(var(--ink-rgb),0.14)' : 'rgba(var(--ink-rgb),0.05)'} />
            <text x={m.l - 8} y={y(t) + 3} textAnchor="end" className="ax">{pct ? t : +(t / 1000).toFixed(1)}</text>
          </g>
        ))}
        <text x={m.l - 8} y={m.t - 10} textAnchor="end" className="ax" fillOpacity="0.55">{pct ? '%' : 'kW'}</text>
        {xt.map(t => <text key={t} x={xt5(t)} y={m.t + innerH + 20} textAnchor={t === t1 ? 'end' : t === t0 ? 'start' : 'middle'} className="ax">{HM(t)}</text>)}
        {reserve != null && (
          <g>
            <line x1={m.l} x2={m.l + innerW} y1={y(reserve)} y2={y(reserve)} stroke={color} strokeOpacity="0.55" strokeDasharray="4 4" />
            <text x={m.l + innerW - 4} y={y(reserve) - 6} textAnchor="end" className="ax">reserve {reserve}%</text>
          </g>
        )}
        {band && (
          <g>
            <rect x={x(band[0])} y={m.t} width={Math.max(1, x(band[1]) - x(band[0]))} height={innerH} fill="rgba(var(--ink-rgb),0.07)" stroke="rgba(var(--ink-rgb),0.4)" strokeDasharray="3 3" />
            <text x={Math.max(m.l + 16, x(band[0]))} y={m.t - 6} textAnchor="middle" className="ax" fillOpacity="0.9">{HM(points[band[0]].t)}</text>
            {band[1] > band[0] && x(band[1]) - x(band[0]) >= 78 && <text x={Math.min(m.l + innerW - 16, x(band[1]))} y={m.t - 6} textAnchor="middle" className="ax" fillOpacity="0.9">{HM(points[band[1]].t)}</text>}
          </g>
        )}
        <clipPath id={clipId}><rect x={m.l} y={m.t - 2} width={innerW} height={innerH + 4} /></clipPath>
        <g clipPath={'url(#' + clipId + ')'}>
          <path d={area} fill={color} fillOpacity="0.14" />
          <path d={line} fill="none" stroke={color} strokeWidth="2" strokeLinejoin="round" strokeLinecap="round" />
        </g>
        {hp != null && !band && (
          <g>
            <line x1={x(hp)} x2={x(hp)} y1={m.t} y2={m.t + innerH} stroke="rgba(var(--ink-rgb),0.25)" />
            <circle cx={x(hp)} cy={Math.max(m.t, Math.min(m.t + innerH, y(v(hp))))} r="3" fill={color} stroke="var(--panel)" strokeWidth="1.5" />
          </g>
        )}
      </svg>
    );
    if (sel) {
      // energy between the two times: ∫ power dt, + and − kept apart
      const [a, b] = sel;
      const [pos, neg] = rangeKwh(points, a, b, p => p[field]);
      tip = (
        <RangeTip t0={points[a].t} t1={points[b].t} onClear={() => setSel(null)}>
          <TipRow color={color} label={sums[0]}>{fmtKwh(pos)}</TipRow>
          {sums[1] && <TipRow color={color} label={sums[1]}>{fmtKwh(neg)}</TipRow>}
        </RangeTip>
      );
    } else if (hp != null && !drag) {
      tip = (
        <div className="chart-tip" style={{ left: tipLeftFor(x(hp), width, field === 'grid' ? 210 : 168), top: 12 }}>
          <div className="tip-time">{HM(points[hp].t)}</div>
          <TipRow color={color} label={label}>{fmt(v(hp))}</TipRow>
          {outages && <OutageTipRow span={outageAt(outages, Math.round(points[hp].t / 5))} what="Grid" />}
        </div>
      );
    }
  }
  return (
    <div className="chart-area" ref={ref} style={{ position: 'relative', height }}>
      {body || <div className="chart-empty" style={{ height }}>{empty}</div>}
      {tip}
    </div>
  );
}

// One reading per day for the last 30 days (solar made, grid bought, battery gave out).
// The biggest day is solid (best: the server's, plants.best_day; today too, once it has passed
// the rest, SOLAR-800); the bar under the
// pointer brightens and shows its date and total; clicking one opens that day in the chart
// above, whose day is outlined here.
// `rgb` is `color` as "r,g,b", for the lighter fills.
function DaysBars({ rows, field, color, rgb, word, label, today, best, selected, earliest, onPick }) {
  const [ref, width, height, minH] = useChartSize([170, 220], true);
  const [hover, setHover] = React.useState(null);
  const mobile = width < 560;
  const m = { l: 30, r: 4, t: 22, b: 24 };
  const innerW = Math.max(40, width - m.l - m.r), innerH = height - m.t - m.b;
  const scale = niceScale(0, Math.max(10, ...rows.map(r => r[field] || 0)), 2);
  // today's bar and the scale glide as today's total grows (SOLAR-960)
  const todayRow = rows.find(r => r.date === today);
  const [hi, todayVal] = useGlide([scale.hi, (todayRow && todayRow[field]) || 0], plantNow.plant + '|' + field + '|' + today);
  const lo = 0, ticks = ticksIn(scale.ticks, lo, hi);
  const y = v => m.t + innerH - ((v - lo) / (hi - lo)) * innerH;
  const slot = innerW / rows.length, bw = Math.max(3, slot * 0.66);
  const firstOfMonth = rows.findIndex((r, i) => i > 2 && r.date.endsWith('-01'));
  const idxAt = (clientX, el) => Math.max(0, Math.min(rows.length - 1, Math.floor((clientX - el.getBoundingClientRect().left - m.l) / slot)));
  const can = (r) => !earliest || r.date >= earliest;
  const h = hover != null ? rows[hover] : null;
  const dateLabel = (r, opts) => dayText(r.date, opts || { day: 'numeric', month: 'short' });
  const fill = (a) => 'rgba(' + rgb + ',' + a + ')';
  // Axis labels: first day, the 1st of a month, last day. The 1st shows only when it has
  // 12 px clear of both ends, measured in pixels (.ax is 11.5 px mono, ~7 px a character),
  // so on a phone it never runs into "Today" (SOLAR-347).
  const textW = (s) => s.length * 7;
  const startX = m.l + slot / 2, endX = m.l + innerW - slot / 2;
  const startText = dateLabel(rows[0]);
  const endText = rows[rows.length - 1].date === today ? 'Today' : dateLabel(rows[rows.length - 1]);
  const midX = m.l + slot * firstOfMonth + slot / 2, midText = firstOfMonth > 0 ? dateLabel(rows[firstOfMonth]) : '';
  const showMid = firstOfMonth > 0
    && midX - textW(midText) / 2 >= startX + textW(startText) + 12
    && midX + textW(midText) / 2 <= endX - textW(endText) - 12;
  return (
    <div className="chart-area days-fill" ref={ref} style={{ position: 'relative', minHeight: minH }}>
      <svg width={width} height={height} className="chart-svg" role="img" aria-label={label}
        style={{ position: 'absolute', top: 0, left: 0, cursor: h && can(h) ? 'pointer' : 'default' }}
        onPointerMove={e => setHover(idxAt(e.clientX, e.currentTarget))}
        onPointerDown={e => setHover(idxAt(e.clientX, e.currentTarget))}
        onPointerLeave={() => setHover(null)}
        onClick={e => { const r = rows[idxAt(e.clientX, e.currentTarget)]; if (can(r)) onPick(r.date); }}>
        {ticks.map((v, k) => (
          <g key={k}>
            <line x1={m.l} x2={m.l + innerW} y1={y(v)} y2={y(v)} stroke={v === 0 ? 'rgba(var(--ink-rgb),0.14)' : 'rgba(var(--ink-rgb),0.05)'} />
            <text x={m.l - 7} y={y(v) + 3} textAnchor="end" className="ax">{v}</text>
          </g>
        ))}
        <text x={m.l - 7} y={m.t - 10} textAnchor="end" className="ax" fillOpacity="0.55">kWh</text>
        {h && <rect x={m.l + slot * hover} y={m.t} width={slot} height={innerH} fill="rgba(var(--ink-rgb),0.04)" />}
        {rows.map((r, i) => {
          const isToday = r.date === today, cx = m.l + slot * i + slot / 2, top = Math.max(m.t, y(isToday ? todayVal : r[field] || 0)); // never above the plot while the scale catches up
          return (
            <rect key={r.date} x={cx - bw / 2} y={top} width={bw} height={Math.max(0, y(0) - top)} rx={Math.min(2, bw / 2)}
              fill={r.date === best ? color : isToday ? fill(0.16) : hover === i ? fill('var(--bar-hover-a)') : fill('var(--bar-a)')}
              stroke={r.date === selected ? 'var(--text)' : isToday ? color : 'none'} strokeWidth={r.date === selected ? 1.5 : 1}
              strokeDasharray={isToday && r.date !== selected ? '2 2' : undefined}
              style={{ transition: 'fill var(--dur-fast) var(--ease-out)' }} />
          );
        })}
        <text x={startX} y={height - 6} textAnchor="start" className="ax">{startText}</text>
        {showMid && <text x={midX} y={height - 6} textAnchor="middle" className="ax">{midText}</text>}
        <text x={endX} y={height - 6} textAnchor="end" className="ax">{endText}</text>
      </svg>
      {h && (
        <div className="chart-tip" style={{ left: tipLeftFor(m.l + slot * hover + slot / 2, width, 168), top: 8 }}>
          <div className="tip-time">{dayText(h.date)}</div>
          <TipRow color={color} label={word}>{fmtKwh(h[field])}{h.date === today ? ' so far' : ''}</TipRow>
          {can(h) && h.date !== selected && <div className="tip-hint">{mobile ? 'Tap' : 'Click'} to see this day</div>}
        </div>
      )}
    </div>
  );
}

// The day a tab's chart and cards are on. Today is the live series App already holds; a
// past day comes from the one loader (usePickedDay). While a newly picked day loads, the day
// already on screen stays, dimmed as Trends does, so its title and cards don't blank out and
// flash. `dim` goes on whatever shows that day. rev: the answer's dayRev.
function useShownDay(pick, today, refreshKey, rev, todaySplit) {
  const loaded = usePickedDay(pick.date, pick.isToday, refreshKey, rev); // { date, data }
  const shownRef = React.useRef(null);
  // today's series from before the plant's midnight is yesterday's: none yet, as on first load
  const ready = pick.isToday ? { isToday: true, date: pick.date, data: dayFor(today, pick.date) }
    : loaded && loaded.date === pick.date ? { isToday: false, date: pick.date, data: loaded.data } : null;
  if (ready) shownRef.current = ready;
  const view = ready || shownRef.current || { isToday: pick.isToday, date: pick.date, data: null };
  // data-today: old readings grey today's day and leave history in colour (SOLAR-386)
  const mark = { 'aria-busy': !ready, 'data-today': view.isToday || undefined };
  const fade = { opacity: ready ? 1 : 0.45, transition: 'opacity var(--dur-fast) var(--ease-out)' };
  const dim = { ...mark, style: fade };
  const day = view.data;
  // Where it went for the day on screen, as the server rounds it (plants.day_shares, SOLAR-800):
  // today's with the plant's answer (todaySplit), a past day's with its reply. While a picked day
  // loads, the old day's split stays with it (SOLAR-710). null: none.
  const isNow = view.isToday && view.date === pick.todayStr;
  const split = (isNow ? todaySplit : day && day.date === view.date ? day.split : null) || null;
  // a today held past the plant's midnight, while a picked day loads, is yesterday by name
  return { view, dim, mark, fade, day, split, points: (day && day.points) || [], dayWord: isNow ? 'today' : dayText(view.date) };
}

// A day with nothing to draw, in words, or null. `approx` means no 5-minute readings (before
// logging began, or the first half hour of a new plant), which is not a day with no sun.
// A plant that has gone silent isn't collecting today's readings: it has none.
function dayProblem(view, day, points, silent) {
  if (!day) return null;
  if (day.failed) return 'Couldn’t load this day.';
  // today draws its empty day until its line has two readings (SOLAR-648, SOLAR-705 D2); a
  // silent plant has none today
  if (view.isToday) return silent && realPoints(day) < 2 ? 'No readings today.' : null;
  if (day.approx || !points.length) return 'No readings for this day.';
  return null;
}

// Where it went on a card: the server's rows (plants.day_shares: each flow rounded once, the same on
// every card, never past the card's total, Not measured for the rest; SOLAR-714, SOLAR-800), each
// with its colour. Rows: [name, kWh, colour].
const SPLIT_COLOR = { Home: CC.load, Solar: CC.pv, Battery: CC.batt, Grid: CC.grid, 'Not measured': 'var(--muted)' };
// The card's usual rows always show, 0.0 on a day with none of it, so the card keeps its height
// across midnight and from day to day (SOLAR-844); the server's other rows (Not measured, an
// export) follow. Battery and Grid only where the plant has them (feat: snap.features).
const USUAL_ROWS = { solar: ['Home', 'Battery'], home: ['Solar', 'Battery', 'Grid'], grid: ['Home', 'Battery'] };
const hasRow = feat => n => !(n === 'Battery' && feat?.hasBattery === false) && !(n === 'Grid' && feat?.hasGrid === false);
// Every row the server can send a card (day_shares: Solar's export to Grid, and Not measured on
// each), so the card holds room for them on days without (SOLAR-928).
const ALL_ROWS = { solar: ['Home', 'Battery', 'Grid'], home: ['Solar', 'Battery', 'Grid'], grid: ['Home', 'Battery'] };
const splitSlots = (card, feat) => ALL_ROWS[card].filter(hasRow(feat)).length + 1;
const splitRows = (split, card, feat) => {
  const got = split?.[card] || [];
  const usual = USUAL_ROWS[card].filter(hasRow(feat));
  return [...usual.map(n => got.find(r => r[0] === n) || [n, 0]), ...got.filter(r => !USUAL_ROWS[card].includes(r[0]))]
    .map(([name, kwh]) => [name, kwh, SPLIT_COLOR[name]]);
};
const NOT_MEASURED = 'Not measured';

// Scroll a tab's day card into view after a bar picked its day.
function scrollToDay(id) {
  const reduce = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  const card = document.getElementById(id); // scroll-margin-top leaves the gap above it
  card && card.scrollIntoView({ behavior: reduce ? 'auto' : 'smooth', block: 'start' });
}

// A day picked with ‹ › or the calendar brings the day's graph to the top (or as high as the page
// goes), so the graph and Where it went / came from under it share a screen while the days are
// stepped through; every width, as Brynne asked (SOLAR-916)
const dayBarPick = (pick, id) => ({ ...pick, setDate: d => {
  if (d === pick.date) return; // the day already shown: nothing changes, nothing moves
  pick.setDate(d);
  scrollToDay(id);
} });

const titled = (title, word) => <>{title} · <span style={{ color: 'var(--text)' }}>{word}</span></>;

// A tab's week, month or year trend for one figure: the server's (D4), as on Live's overview.
// "▲ 12% vs last month"; a jump the server sends as kWh reads "▲ 14 kWh more than last month".
function periodTrend(pf, period, key, word, invert) {
  const r = pf[period]?.trend;
  if (!r) return null;
  if (r.none) return null; // nothing to compare: no line (SOLAR-713)
  const t = r[key];
  if (!t) return null;
  const words = t.as === 'delta' ? (t.delta >= 0 ? ' more than ' : ' less than ') + word : ' vs ' + word;
  return <><TrendBadge t={t} invert={invert} />{words}</>;
}

// Solar, Home and Grid while their first answer is on its way: six tiles, the day's chart, the
// last 30 days' bars and where the day went. Solar's PANELS is left out: a plant may report no
// strings at all, and the card sits below the fold anyway.
const GRID_DAY_INFO = 'Above the line is power imported from the grid; below it is power exported.';
function EnergySkeleton({ tab, shape = shapeOf(null) }) {
  const word = tab.toUpperCase(), grid = tab === 'grid';
  if (grid && !shape.grid) return <GridOff />;
  // the rows Where it went holds for this plant, as the loaded card (SOLAR-940)
  const feat = { hasBattery: shape.batt, hasGrid: shape.grid };
  return (
    <div className="stack solar-tab">
      {grid && <TileSwitchRow />}
      <div className="solar-stats">
        {[word + ' NOW', 'TODAY', 'THIS WEEK', 'THIS MONTH', 'THIS YEAR', 'LIFETIME']
          .map(l => <StatTile key={l} label={l} loading sub={NBSP} />)}
      </div>
      {/* the day card's id, so its title row is styled as the loaded one's; the peak's blank line
          on all three, as the loaded title always holds one (SOLAR-919) */}
      <Card id={tab + '-day'} className={grid ? 'grid-day' : undefined}>
        <SectionTitle right={NBSP}>{titled(word, 'today')}{grid && <InfoDot text={GRID_DAY_INFO} />}</SectionTitle>
        <DayChartSkeleton />
      </Card>
      <div className="solar-row">
        <Card className="wiw">
          <SectionTitle>{titled(tab === 'home' ? 'WHERE IT CAME FROM' : 'WHERE IT WENT', 'today')}<InfoDot text={WIW_INFO[tab]} /></SectionTitle>
          {/* Grid's "Sent out" line keeps its room, as the loaded card does (SOLAR-928) */}
          <div className="wiw-body">
            <WiwBodySkeleton slots={splitSlots(tab, feat)} />
            {grid && <p className="wiw-out" aria-hidden="true" style={{ visibility: 'hidden' }}>{NBSP}</p>}
          </div>
        </Card>
        <Card>
          <SectionTitle right={RIGHT_HOLD}>{titled(word, 'last 30 days')}</SectionTitle>
          <PlotSkeleton heights={[170, 220]} r={10} />
        </Card>
      </div>
    </div>
  );
}

function SolarTab({ snap, today, refreshKey }) {
  useShapeSave(snap);
  const a = snap.aggregate;
  const pf = periodFigs(snap);
  const cfg = snap.config || {};
  const tz = cfg.timezone;
  const plantToday = plantDayNow(tz);

  // ---- totals ----
  const [earliest, setEarliest] = React.useState(null);
  React.useEffect(() => { fetchEarliest().then(setEarliest); }, []);
  const tot = periodFig(pf, 'pv');
  // Every tile keeps its second line, empty or not: the trends and the since-date land after
  // the totals, and a row whose tiles had none yet was 29px short until they did.
  const tile = totalTile(CC.pv);
  const trend = (k, word) => periodTrend(pf, k, 'pv', word);
  const [nowN, nowU] = fmtPowerParts(a.pvNow);

  // ---- last 30 days (also the day totals Where it went scales to) ----
  const daily = useFigDays(pf);

  // ---- the day on the chart ----
  const pick = useDayPicker(earliest, plantToday); // the plant's date, as the totals and bars use
  const { view, dim, mark, fade, day, split, points, dayWord } = useShownDay(pick, today, refreshKey, snap.state.dayRev, pf.today?.split);
  // A past day with most of 06:00–18:00 missing and no solar in what is there is a logging gap
  const daytime = points.slice(72, 216);
  const gapDay = !view.isToday && daytime.length > 0 && !points.some(p => p.pv != null && p.pv > 20)
    && daytime.filter(p => p.pv == null).length > daytime.length / 2;
  // A silent plant's last figures aren't now: a dash and when they were read.
  const ps = plantStatus(snap);
  const silent = ps.status === 'offline' || !!snap.loginCut; // a dead login: dashes now (SOLAR-386)
  const noReadings = dayProblem(view, day, points, silent) || (day && gapDay ? 'Readings are missing for most of this day.' : null);
  const peakOf = (d) => { const pk = dayPeak(d, 'pv'); return pk && pk.pv > 20 ? pk : null; };
  const peak = peakOf(day);
  const shownTotal = split?.total.solar ?? 0;
  const dests = splitRows(split, 'solar', snap.features);
  // The percentages were a permanent column until 2026-09-19; the bar says the same thing,
  // so they moved to the bar's hover title rather than being printed twice.
  // No money on this card. It answers one question — where the day's sun went — and the parts
  // sum to the day's solar, grid included (left out until SOLAR-49, so they didn't). Est. saved is (load - import) x rate, which is the electricity the
  // house USED and did not buy; it cannot divide into a generation split, so beside these rows
  // it reads as a third unexplained number. It lives on Live, where Home and Imported sit on
  // the same strip and the subtraction is on screen, and on the Grid tab, which spells today's
  // sum out in a sentence. Rejected here on 2026-09-19 after trying it three ways.

  // ---- last 30 days ----
  const bars = daily || []; // today's bar is the server's, sent with today's figures (SOLAR-799)
  const best = bars.find(r => r.date === pf.best?.pv) || null; // the server's (plants.best_day, SOLAR-800)
  const openDay = (d) => { pick.setDate(d); scrollToDay('solar-day'); };

  return (
    <div className="stack solar-tab">
      <div className="solar-stats">
        <StatTile label="SOLAR NOW" value={silent || ps.none ? '—' : nowN} unit={silent || ps.none ? '' : nowU} accent={CC.pv}
          sub={ps.none ? WAITING : silent ? 'Last reading ' + readAgo(ps.last.getTime()) : NBSP} />
        {tile('TODAY', tot.today, trend('today', 'yesterday'), ps.none)}
        {tile('THIS WEEK', tot.week, trend('week', 'last week'))}
        {tile('THIS MONTH', tot.month, trend('month', 'last month'))}
        {tile('THIS YEAR', tot.year, trend('year', 'last year'))}
        {tile('LIFETIME', tot.lifetime, ...lifetimeLines(pf, earliest, 'pv'))}
      </div>

      <Card id="solar-day">
        <SectionTitle right={day && !noReadings && peak ? <>Peak <b>{fmtPower(peak.pv)}</b> at <b>{HM(peak.t)}</b></> : RIGHT_HOLD}>
          {titled('SOLAR', dayWord)}
        </SectionTitle>
        <DateBar pick={dayBarPick(pick, 'solar-day')} earliest={earliest} />
        {!day ? <PlotSkeleton heights={[220, 300]} />
          : <div {...dim}><DayLineChart key={pick.date} points={noReadings ? [] : points} field="pv" color={CC.pv} label="Solar" day={view.date} sums={['Made']} blank={view.isToday && !points.length && !noReadings} empty={noReadings || (view.isToday ? 'No solar yet today.' : 'No solar on this day.')} /></div>}
      </Card>

      {/* Where it went beside the 30 days, under the day it describes (SOLAR-332): a hollow
          pie of the day's solar with each part's kWh beside it, in its own colour. */}
      <div className="solar-row">
        {/* the card stays put while a day loads; only what is in it fades, as on the graph (SOLAR-917) */}
        <Card className="wiw" {...mark}>
          <SectionTitle>{titled('WHERE IT WENT', dayWord)}<InfoDot text={WIW_INFO.solar} /></SectionTitle>
          <div className="wiw-body" style={fade}>
            {!day ? <WiwBodySkeleton slots={splitSlots('solar', snap.features)} />
              : <SharePie parts={dests} slots={splitSlots('solar', snap.features)} word="Made" whole={[shownTotal, CC.pv]} empty={(day.failed || shownTotal < 0.05) && (noReadings || (view.isToday ? 'No solar yet today.' : 'No solar on this day.'))} />}
          </div>
        </Card>
        <Card className="days-card">
          <SectionTitle right={best && best.pv > 0 ? <>Best <b>{fmtKwh(best.pv)}</b> on {dayText(best.date)}</> : RIGHT_HOLD}>
            {titled('SOLAR', 'last 30 days')}
          </SectionTitle>
          <DaysPanel daily={daily} rows={bars} field="pv" color={CC.pv} rgb="61,220,132" word="Solar" label="Solar per day for the last 30 days"
            today={plantToday} best={best?.date} selected={pick.date} earliest={earliest} onPick={openDay} />
        </Card>
      </div>
    </div>
  );
}

// ---------------------------------------------------------------- HOME
// Built like Solar, for what the house used (SOLAR-151): now, today, week, month, year,
// lifetime, the day's home power, the last 30 days, and where the day's use came from.

function HomeTab({ snap, today, refreshKey }) {
  useShapeSave(snap);
  const a = snap.aggregate;
  const pf = periodFigs(snap);
  const cfg = snap.config || {};
  const plantToday = plantDayNow(cfg.timezone);

  // ---- totals ----
  const [earliest, setEarliest] = React.useState(null);
  React.useEffect(() => { fetchEarliest().then(setEarliest); }, []);
  const tot = periodFig(pf, 'load');
  const tile = totalTile(CC.load);
  // less used is better, as on Grid
  const trend = (k, word) => periodTrend(pf, k, 'load', word, true);
  const [nowN, nowU] = fmtPowerParts(a.loadNow);
  const ps = plantStatus(snap);
  const silent = ps.status === 'offline' || !!snap.loginCut; // a dead login: dashes now (SOLAR-386)
  const peakOf = (d) => { const pk = dayPeak(d, 'load'); return pk && pk.load > 20 ? pk : null; };

  // ---- the day on the chart ----
  const daily = useFigDays(pf);
  const pick = useDayPicker(earliest, plantToday);
  const { view, dim, mark, fade, day, split, points, dayWord } = useShownDay(pick, today, refreshKey, snap.state.dayRev, pf.today?.split);
  const noReadings = dayProblem(view, day, points, silent);
  const peak = peakOf(day);

  // ---- where it came from: the same flows Solar and Grid show (SOLAR-332) ----
  const shownTotal = split?.total.home ?? 0;
  const srcs = splitRows(split, 'home', snap.features);

  // ---- last 30 days ----
  const bars = daily || []; // today's bar is the server's, sent with today's figures (SOLAR-799)
  const most = bars.find(r => r.date === pf.best?.load) || null; // the server's (plants.best_day, SOLAR-800)
  const openDay = (d) => { pick.setDate(d); scrollToDay('home-day'); };

  return (
    <div className="stack solar-tab">
      <div className="solar-stats">
        <StatTile label="HOME NOW" value={silent || ps.none ? '—' : nowN} unit={silent || ps.none ? '' : nowU} accent={CC.load}
          sub={ps.none ? WAITING : silent ? 'Last reading ' + readAgo(ps.last.getTime()) : NBSP} />
        {tile('TODAY', tot.today, trend('today', 'yesterday'), ps.none)}
        {tile('THIS WEEK', tot.week, trend('week', 'last week'))}
        {tile('THIS MONTH', tot.month, trend('month', 'last month'))}
        {tile('THIS YEAR', tot.year, trend('year', 'last year'))}
        {tile('LIFETIME', tot.lifetime, ...lifetimeLines(pf, earliest, 'load'))}
      </div>

      <Card id="home-day">
        <SectionTitle right={day && !noReadings && peak ? <>Peak <b>{fmtPower(peak.load)}</b> at <b>{HM(peak.t)}</b></> : RIGHT_HOLD}>
          {titled('HOME', dayWord)}
        </SectionTitle>
        <DateBar pick={dayBarPick(pick, 'home-day')} earliest={earliest} />
        {!day ? <PlotSkeleton heights={[220, 300]} />
          : <div {...dim}><DayLineChart key={pick.date} points={noReadings ? [] : points} field="load" color={CC.load} label="Home" day={view.date} sums={['Used']} blank={view.isToday && !points.length && !noReadings} empty={noReadings || (view.isToday ? 'Nothing used yet today.' : 'No home readings for this day.')} /></div>}
      </Card>

      <div className="solar-row">
        <Card className="wiw" {...mark}>
          <SectionTitle>{titled('WHERE IT CAME FROM', dayWord)}<InfoDot text={WIW_INFO.home} /></SectionTitle>
          <div className="wiw-body" style={fade}>
            {!day ? <WiwBodySkeleton slots={splitSlots('home', snap.features)} />
              : <SharePie parts={srcs} slots={splitSlots('home', snap.features)} word="Used" whole={[shownTotal, CC.load]} empty={(day.failed || shownTotal < 0.05) && (noReadings || (view.isToday ? 'Nothing used yet today.' : 'No home readings for this day.'))} />}
          </div>
        </Card>
        <Card className="days-card">
          <SectionTitle right={most && most.load > 0 ? <>Most <b>{fmtKwh(most.load)}</b> on {dayText(most.date)}</> : RIGHT_HOLD}>
            {titled('HOME', 'last 30 days')}
          </SectionTitle>
          <DaysPanel daily={daily} rows={bars} field="load" color={CC.load} rgb="248,113,113" word="Used" label="Home use per day for the last 30 days"
            today={plantToday} best={most?.date} selected={pick.date} earliest={earliest} onPick={openDay} />
        </Card>
      </div>
    </div>
  );
}

// ---------------------------------------------------------------- GRID
// Built like Solar: what was bought (now, today, week, month, year, lifetime), the day's grid
// power both ways, and the last 30 days. The supply's voltage and frequency moved to
// Equipment (SOLAR-71).

// A plant with no grid; with no snap yet, its loading outline (SOLAR-940)
function GridOff({ snap }) {
  const today = snap && periodFigs(snap).today, used = today?.load ?? null;
  // today's independence: the server's (100% with no grid, plants.now_build, SOLAR-799)
  const [selfSuff, pct] = pctParts(today?.independence);
  return (
    <div className="stack">
      <div className="trio">
        <StatTile label="GRID" value="Off" unit="" accent={CC.grid} sub="Not connected" />
        <StatTile label="INDEPENDENCE" loading={!snap} value={selfSuff} unit={pct} accent={CC.soc} sub={NBSP} />
        <StatTile label="USED TODAY" loading={!snap} value={fmtEnergyParts(used)[0]} unit={' ' + fmtEnergyParts(used)[1]} accent={CC.load} sub={NBSP} />
      </div>
      <Card>
        <SectionTitle>OFF-GRID</SectionTitle>
        <div className="field-note" style={{ marginTop: 0 }}>You said this plant has no grid. Change it in Settings.</div>
      </Card>
    </div>
  );
}
function GridTab(props) {
  useShapeSave(props.snap);
  return (props.snap.features || {}).hasGrid === false ? <GridOff snap={props.snap} /> : <GridBody {...props} />;
}

function GridBody({ snap, today, refreshKey, onOpenSettings }) {
  const a = snap.aggregate;
  const pf = periodFigs(snap);
  const cfg = snap.config || {};
  const tz = cfg.timezone;
  const plantToday = plantDayNow(tz);
  const [earliest, setEarliest] = React.useState(null);
  React.useEffect(() => { fetchEarliest().then(setEarliest); }, []);

  // ---- totals: what was bought ----
  // Today is the logger's own integral, as Live's Imported tile uses: one inverter's CT on a
  // two-inverter plant reads nothing, so the inverters' own counters undercount.
  // Imported | Exported above the tiles, always (SOLAR-889, SOLAR-922): Exported swaps the period
  // tiles to what was sent out and its trend. Earned stays on the Overview only (Brynne)
  const [shown, setTileView] = React.useState('imp');
  const tot = periodFig(pf, shown);
  const tile = totalTile(CC.grid);
  const trend = (k, word) => periodTrend(pf, k, shown, word, shown === 'imp');
  // no sign: the line under it says which way; any power out is exporting, as Live's Grid box
  // says (no deadband, SOLAR-628; SOLAR-791)
  const [nowN, nowU] = fmtGridPowerParts(a.gridPower);
  // Presence is mains voltage, not usage: nothing is bought on a sunny afternoon with the
  // grid live, and a blackout reads 0 W too.
  const nowSub = a.gridPresent === false ? <span style={{ color: 'var(--bad)' }}>The grid is off</span>
    : gridWord(a.gridPower); // zero or not known: no word (SOLAR-791)
  const importPeak = (d) => { const pk = dayPeak(d, 'grid'); return pk && pk.grid > 50 ? pk : null; };
  // A silent plant's last figures aren't now: a dash and when they were read.
  const ps = plantStatus(snap);
  const silent = ps.status === 'offline' || !!snap.loginCut; // a dead login: dashes now (SOLAR-386)

  // ---- the day on the chart: grid power signed, + bought and − exported ----
  const pick = useDayPicker(earliest, plantToday);
  const { view, dim, mark, fade, day, split, points, dayWord } = useShownDay(pick, today, refreshKey, snap.state.dayRev, pf.today?.split);
  const noReadings = dayProblem(view, day, points, silent);
  const peak = importPeak(day);
  // grid-down runs for the day: the server's minutes (api_grid_today, SOLAR-705 G2), as
  // Equipment's Grid tile and supply chart shade them
  const [gridGot, setGridDay] = React.useState(null);
  const gridDay = gridGot && gridGot.day === pick.date ? gridGot : null;
  React.useEffect(() => {
    let alive = true;
    // the day's last answer stays drawn until the new one is in, and stays if the ask fails (SOLAR-770)
    fetchGridToday(refreshKey, pick.isToday ? null : pick.date).then(r => { if (alive) setGridDay(r); })
      .catch(() => { if (alive) setGridDay(g => g && g.day === pick.date ? g : { buckets: [], offRuns: [], day: pick.date }); });
    return () => { alive = false; };
  }, [pick.date, pick.isToday, refreshKey, plantNow.gridKey]);
  // the band is the server's minutes only: unknown minutes are never drawn off (G2)
  const gb = gridDay && gridDay.buckets;
  // drawn once the answer is in, so a reload never shows part of the band first
  const offPending = !gb;
  const outages = offPending ? [] : gridDay.offRuns || [];
  // the label counts minutes, as the notices do; the band keeps 5-minute steps (SOLAR-430)
  const outageMin = offPending ? 0 : gridOffMinutes(gridDay) || 0;
  // The chart on screen with its own band. While a newly picked day and its grid-off answers
  // load, the last whole day stays, faded as Solar's does, so no 0 W line shows where its
  // band was (SOLAR-432). A refresh of the same day doesn't fade.
  const shownChart = React.useRef(null);
  const newDay = !!day && pick.isToday && !points.length; // nothing read yet: no band to wait for (SOLAR-769)
  if (day && !dim['aria-busy'] && (!offPending || newDay)) shownChart.current = { date: pick.date, word: dayWord, points: noReadings ? [] : points, outages: newDay ? [] : outages, noReadings, blank: newDay && !noReadings };
  const chart = shownChart.current;
  const chartFaded = chart && chart.date !== pick.date;
  // where the day's imports went: the same flows Solar and Home show (SOLAR-332)
  const daily = useFigDays(pf);
  const shownTotal = split?.total.grid ?? 0;
  const dests = splitRows(split, 'grid', snap.features);
  // What was sent out, and from where (SOLAR-629): the same flows Solar's card shows, the
  // battery's measured too, and Not measured for the rest. The total is Live's Exported.
  const sentOut = split?.total.out ?? 0;
  const outOf = (name) => ((split?.out || []).find(d => d[0] === name) || [])[1] || 0;
  const battOut = outOf('Battery'), otherOut = outOf(NOT_MEASURED);

  // ---- last 30 days ----
  const bars = daily || []; // today's bar is the server's, sent with today's figures (SOLAR-799)
  const most = bars.find(r => r.date === pf.best?.imp) || null; // the server's (plants.best_day, SOLAR-800)
  const openDay = (d) => { pick.setDate(d); scrollToDay('grid-day'); };

  return (
    <div className="stack solar-tab">
      <TileSwitchRow>
        <Segmented size="sm" label="Show on the tiles" options={GRID_VIEWS}
          value={shown} onChange={v => { if (v === shown) return; setTileView(v); window.track('grid_view_done', { view: v === 'exp' ? 'exported' : 'imported' }); }} />
      </TileSwitchRow>
      <div className="solar-stats">
        <StatTile label="GRID NOW" value={silent || ps.none ? '—' : nowN} unit={silent || ps.none ? '' : nowU} accent={CC.grid} sub={ps.none ? WAITING : silent ? 'Last reading ' + readAgo(ps.last.getTime()) : nowSub} />
        {tile('TODAY', tot.today, trend('today', 'yesterday'), ps.none)}
        {tile('THIS WEEK', tot.week, trend('week', 'last week'))}
        {tile('THIS MONTH', tot.month, trend('month', 'last month'))}
        {tile('THIS YEAR', tot.year, trend('year', 'last year'))}
        {tile('LIFETIME', tot.lifetime, ...lifetimeLines(pf, earliest, shown))}
      </div>

      <Card id="grid-day" className="grid-day">
        {/* the right line is always there (blank when there's no peak) so the date bar under it never shifts on a phone */}
        <SectionTitle right={day && !noReadings && peak && shownTotal >= 0.05 && chart && !chartFaded ? <>Peak <b>{fmtPower(peak.grid)}</b> at <b>{HM(peak.t)}</b></> : NBSP}>
          {titled('GRID', chart ? chart.word : dayWord)}
          <InfoDot text={GRID_DAY_INFO} />
        </SectionTitle>
        <DateBar pick={dayBarPick(pick, 'grid-day')} earliest={earliest}>
          <OutagePill mins={outageMin} what="Grid" />
        </DateBar>
        {/* waits for the grid-off answers too, so no 0 W line shows where the band will be */}
        {!chart ? <PlotSkeleton heights={[220, 300]} />
          : <div aria-busy={chartFaded || undefined} data-today={dim['data-today']} style={{ ...dim.style, opacity: chartFaded ? 0.45 : 1 }}>
              <DayLineChart key={chart.date} points={chart.points} field="grid" color={CC.grid} label="Grid" day={chart.date}
                sums={['Imported', 'Exported']} importScale outages={chart.outages} blank={chart.blank} empty={chart.noReadings || 'No grid readings for this day.'} /></div>}
      </Card>

      <div className="solar-row">
        <Card className="wiw" {...mark}>
          <SectionTitle>{titled('WHERE IT WENT', dayWord)}<InfoDot text={WIW_INFO.grid} /></SectionTitle>
          <div className="wiw-body" style={fade}>
            {!day ? <WiwBodySkeleton slots={splitSlots('grid', snap.features)} />
              : <SharePie parts={dests} slots={splitSlots('grid', snap.features)} word="Imported" whole={[shownTotal, CC.grid]} empty={(day.failed || shownTotal < 0.05) && (noReadings || (view.isToday ? 'Nothing imported yet today.' : !points.some(p => p.grid != null) ? 'No grid readings for this day.' : 'Nothing imported on this day.'))} />}
            {/* a plant with a grid keeps this line's room on days with nothing sent out, so the card
                doesn't change height from day to day (SOLAR-928) */}
            {(day && !day.failed && sentOut >= 0.05) ? <p className="wiw-out">Sent out <b>{fmtKwh(sentOut)}</b>: <b style={{ color: CC.pv }}>{fmtKwh(outOf('Solar'))}</b> from solar{battOut >= 0.05 && <>, <b style={{ color: CC.batt }}>{fmtKwh(battOut)}</b> from the battery</>}{otherOut >= 0.05 && <>, <b>{fmtKwh(otherOut)}</b> not measured</>}.</p>
              : snap.features?.hasGrid !== false && <p className="wiw-out" aria-hidden="true" style={{ visibility: 'hidden' }}>{NBSP}</p>}
          </div>
        </Card>
        <Card className="days-card">
          <SectionTitle right={most && most.imp > 0 ? <>Most <b>{fmtKwh(most.imp)}</b> on {dayText(most.date)}</> : RIGHT_HOLD}>
            {titled('GRID', 'last 30 days')}
          </SectionTitle>
          <DaysPanel daily={daily} rows={bars} field="imp" color={CC.grid} rgb="250,204,21" word="Imported" label="Energy imported from the grid per day for the last 30 days"
            today={plantToday} best={most?.date} selected={pick.date} earliest={earliest} onPick={openDay} />
        </Card>
      </div>
    </div>
  );
}

// ---------------------------------------------------------------- EQUIPMENT
// The page id stays `inverters` so saved links and preferences keep working; it reads
// "Equipment" (SOLAR-52). Built for a home user (SOLAR-73, SOLAR-75): one headline says
// whether anything needs a look and a coral-edged card per problem says what to do. Under
// it, Simple (a tile each for panels, battery and inverters: one figure, one word) or
// Detailed (SOLAR-392: panels, battery, inverters and grid as cards with the inverters in
// columns, then the two day charts full width). The choice is the viewer's, kept.

// The page as InvertersTab draws it with nothing wrong, in the view this viewer last chose,
// built from the same classes so each piece lands at the real one's height (SOLAR-221).
// Problem cards are left out: most visits have none. Detailed holds one inverter with two
// strings; a plant with more grows into them.
// shape: what the plant has (shapeOf), so only its cards, inverters and string rows show (SOLAR-940)
function InvertersSkeleton({ shape = shapeOf(null) }) {
  const { batt, grid, n, strings, dc, model } = shape;
  const detailed = (() => { try { return localStorage.getItem('synsynk.eqView') === 'detailed'; } catch (e) { return false; } })();
  // a line of text whose words haven't come: a shimmer, and the line's own height held by a space
  const line = (w, h = 10) => <><SkelLine w={w} h={h} max="70%" />{NBSP}</>;
  const fig = <Skeleton w={80} h="1em" r={6} />;
  const tile = (label) => (
    <section className="card eq-tile" aria-label={label}>
      <span className="eq-tile-label">{label}</span>
      <span className="eq-tile-state">{line(70)}</span>
      <div className="eq-fig mono">{fig}</div>
      <div className="eq-fig-sub">{line(120)}</div>
      <div className="eq-spark" />
    </section>
  );
  const rows = (k) => <dl className="eq-rows">{Array.from({ length: k }, (_, i) => <div key={i}><dt>{line(60)}</dt><dd>{line(110)}</dd></div>)}</dl>;
  // the loaded cards' own table, real row names and shimmering cells, so rows wrap as theirs do on a phone
  const invs = Array.from({ length: n }, (_, i) => ({ sn: i + 1 }));
  // a second line holds typical words, hidden under the shimmer, so it wraps where the real one does
  const cell = { v: <Skeleton w={56} h="1em" r={6} /> }, subCell = (t) => ({ ...cell, sub: <Skeleton as="span" w="auto" h="auto" r={6}>{t}</Skeleton> });
  const table = (spec) => <EqTable invs={invs} st={{ old: [], name: invName }} rows={spec.map(([label, c]) => [label, invs.map(() => c)])} />;
  // the folded rows' line, as the loaded cards draw it
  const more = <details className="eq-more"><summary>More detail<Icon id="chevron" /></summary></details>;
  return (
    <div className="stack eq-tab">
      <div className="eq-top">
        <span className="eq-label">Equipment</span>
        <Segmented size="sm" value={detailed ? 'detailed' : 'simple'} onChange={() => {}} options={[{ value: 'simple', label: 'Simple' }, { value: 'detailed', label: 'Detailed' }]} />
      </div>
      <section className="eq-status" aria-label="Status">
        <div className="eq-head">{line(240, 20)}</div>
        <div className="eq-head-sub">{line(150)}</div>
      </section>
      {!detailed ? (
        <div className="eq-tiles">{tile('Solar panels')}{batt && tile('Battery')}{tile(n === 1 ? 'Inverter' : 'Inverters')}{grid && tile('Grid')}</div>
      ) : (
        <>
          <div className="eq-cards">
            <Card className="eq-card">
              <SectionTitle right={NBSP}>SOLAR PANELS</SectionTitle>
              <div className="eq-big mono">{fig}</div>
              <div className="eq-big-sub">{line(140)}</div>
              {table([['Solar now', cell], ...Array.from({ length: strings }, (_, i) => ['String ' + (i + 1), subCell('229 V · 5.6 A')]), ['Today', cell], ['Since installed', cell]])}
            </Card>
            {batt && (
              <Card className="eq-card">
                <SectionTitle right={NBSP}>BATTERY</SectionTitle>
                <div className="eq-big mono">{fig}</div>
                <div className="eq-meter" />
                <div className="eq-meter-scale"><span>{NBSP}</span></div>
                {rows(6)}{more}
              </Card>
            )}
          </div>
          <div className="eq-cards">
            <Card className="eq-card"><SectionTitle>{n === 1 ? 'INVERTER' : 'INVERTERS'}</SectionTitle>
              {table([['State', subCell('Read 13:11')], ['To the house now', cell], ['Temperature', subCell((dc ? 'panel side 57 °C, ' : '') + 'at 12:40')], ['Home use today', cell], ...(n > 1 || model ? [[model ? 'Model' : 'Role', cell]] : []), ['Firmware', cell]])}{more}</Card>
            {/* Grid, a voltage per inverter, Frequency */}
            {grid && <Card className="eq-card"><SectionTitle>GRID SUPPLY</SectionTitle>{rows(n + 2)}{more}</Card>}
          </div>
          <Card className="chart-card"><SectionTitle>TEMPERATURE</SectionTitle><DayChartSkeleton legend lag /></Card>
          <Card className="chart-card"><SectionTitle>{grid ? 'VOLTAGE' : 'OUTPUT'}</SectionTitle><DayChartSkeleton legend lag /></Card>
        </>
      )}
    </div>
  );
}

// Everything both views read: who is quiet, the problems, the battery's checks and today's
// solar as it may be shown. Pure, so every state can be checked without a screen.
// An inverter's last temperature today, from SunSynk's day history (SOLAR-393): no live
// reading reaches our key, and recover fetches the history every six hours, so each comes
// with its time. The server's (api_inverter_history temp, SOLAR-794): a DC sensor that never moves
// is absent, and hot is the reading over its limit, else null.
// Equipment's list after a failed ask (SOLAR-827): the plant's last list stays; with none yet for
// this plant, false (the tab says it couldn't load)
export const listAfterFail = (cur, p) => cur && cur.p === p && cur.l ? cur : { p, l: false };
// y: yesterday's last, kept on screen until today's first comes in (SOLAR-946); never "hot" today
function invTemps(rows, y) {
  return Object.fromEntries((rows || []).filter(r => r.temp).map(r => [r.sn, y ? { ...r.temp, y, hot: null } : r.temp]));
}
const tempAt = (t) => 'at ' + HM(t.at) + (t.y ? ' yesterday' : '');

// A login's state in Settings (R4): the plant reason it stands for, worded as the plant's header
// words it (REASON_WORD), and its tone; OK shows nothing (SOLAR-697)
export const LOGIN_REASON = {
  needs_reconnect: ['login_refused', 'bad'], not_answering: ['brand_down', 'warn'],
  couldnt_refresh: ['our_side', 'warn'], reconnected: ['reconnected', 'off'],
};
export const loginWord = (word, brand) => LOGIN_REASON[word] && [REASON_WORD({ reason: LOGIN_REASON[word][0], brand }), LOGIN_REASON[word][1]];

export function equipmentState(snap, health, now, invT = {}) {
  const feat = snap.features || {};
  const a = snap.aggregate;
  const tz = (snap.config || {}).timezone;
  const hasBatt = feat.hasBattery !== false, hasGrid = feat.hasGrid !== false;
  const invs = snap.inverters;
  const name = invName;
  // an inverter not reporting: no upload for 15 min, the server's word (SOLAR-705 R1)
  // a stopped login: no new figures come for any of them, though the server still calls them online for 15 min (SOLAR-899)
  const quiet = snap.loginCut ? invs : invs.filter(inv => inv.status === 'offline');
  const allQuiet = quiet.length > 0 && quiet.length === invs.length;
  // figures from before a reconnect too: no string or battery verdict from them (SOLAR-899)
  const old = invs.filter(inv => quiet.includes(inv) || inv.waiting);
  // the plant's last reading is the header's, so every screen gives one time (SOLAR-600)
  const ps = plantStatus(snap, now);
  const lastAt = ps.last ? ps.last.getTime() : null;
  const since = t => t ? 'Since ' + readAgo(t, now) : '';
  const verdict = health && !allQuiet ? panelsVerdict(health, snap, now) : null;
  // night is the server's (plants.now_build, SOLAR-817)
  const night = a.night;

  const issues = [];
  // The whole plant gone quiet is one problem, not one per inverter. With the grid down at
  // the last reading the router has likely lost power too, so that comes first.
  // a stopped login is the cause, not the inverters (SOLAR-602); a fresh reconnect is waiting for its first reading (SOLAR-606)
  // the strip at the top says it, with Reconnect: no second card here (SOLAR-899)
  if (snap.loginCut || ps.waiting) {}
  else if (allQuiet) {
    const check = invs.length === 1 ? 'check the inverter is on and its Wi-Fi dongle shows a light.' : 'check the inverters are on and each Wi-Fi dongle shows a light.';
    issues.push({ title: 'Nothing is reporting', since: since(lastAt),
      todo: hasGrid && a.gridPresent === false
        ? 'The grid was off at the last reading. If the power is back, ' + check
        : check[0].toUpperCase() + check.slice(1) });
  } else {
    quiet.forEach(inv => issues.push({ title: name(inv) + ' isn’t reporting', since: since(inv.readAt), todo: 'Check it is on and its Wi-Fi dongle shows a light.' }));
  }
  // strings stopped right now, of the inverters still reporting: the alert step's (deadSince, SOLAR-805)
  const stopped = !health ? [] : inPageOrder(health, invs).flatMap(hi => {
    const inv = invs.find(x => x.sn === hi.sn);
    return !inv || old.includes(inv) ? [] : hi.strings.filter(x => x.deadSince).map(x => ({ inv, no: x.no, at: fmtPlantTime(new Date(x.deadSince * 1000), tz) }));
  });
  const stoppedWord = x => (invs.length > 1 ? name(x.inv) + ', panels on string ' : 'Panels on string ') + x.no + ' stopped at ' + x.at;
  stopped.forEach(x => issues.push({ title: stoppedWord(x), todo: PANEL_SWITCH }));
  if (verdict && verdict.state === 'alert') verdict.alerts.filter(x => !old.includes(x.inv) && !stopped.some(y => y.inv.sn === x.inv.sn && y.no === x.no)).forEach(x => issues.push({
    string: x.kind,
    title: name(x.inv) + ', string ' + x.no + (x.kind === 'nothing' ? ' made nothing today' : ' is making less than usual'),
    todo: x.kind === 'nothing' ? PANEL_SWITCH : 'Check for shade, dirt or a tripped breaker.' }));
  // Battery checks read only inverters still reporting; a stale reading proves nothing.
  const withBatt = invs.filter(i => i.numberOfBatteries > 0 || i.battSoc > 0);
  const liveBatt = withBatt.filter(i => !old.includes(i));
  const battStale = hasBatt && withBatt.length > 0 && !liveBatt.length;
  const battAt = battStale ? Math.max(0, ...withBatt.map(i => i.readAt || 0)) || null : null;
  // the hottest pack read now and its word: the server's (SOLAR-794, SOLAR-802)
  const eb = snap.eqBattery || {};
  const battTemp = eb.temp ?? null, battWord = eb.tempWord ?? null;
  // a temperature sensor not reading: the server's, from the same rows as the hottest (SOLAR-802)
  const badSensor = hasBatt && !!eb.sensorOff;
  const hot = hasBatt && battWord === 'hot';
  invs.forEach(inv => {
    const t = invT[inv.sn];
    if (!t) return;
    if (t.hot != null) issues.push({ title: name(inv) + ' is hot, ' + t.hot + ' °C', since: 'At ' + HM(t.at),
      todo: 'Make sure air can move around it and it is out of direct sun.' });
  });
  if (badSensor) issues.push({ title: 'A battery temperature sensor isn’t reading', todo: 'Mention it at the battery’s next service.' });
  if (hot) issues.push({ title: 'The battery is hot, ' + battTemp + ' °C', todo: 'Make sure air can move around it.' });

  // Today's solar: as of the last reading when the plant is quiet, none when that was another
  // day (the server sends none for today then, D2).
  const td = periodFigs(snap).today;
  const oldDay = allQuiet && td?.pv == null;
  const pvParts = oldDay ? ['—', ''] : fmtEnergyParts(td?.pv ?? null);
  // offline: the red card says since when, once (SOLAR-936, pick 4)
  const pvSub = oldDay ? 'No readings today' : night && !allQuiet ? 'made today' : 'so far today';

  // one line for every stopped string (SOLAR-805)
  const stoppedLine = stopped.map(stoppedWord).join(' · ');
  return { a, tz, hasBatt, hasGrid, invs, name, quiet, old, allQuiet, lastAt, ps, verdict, night, issues, invT, state: snap.state,
    withBatt, battStale, battAt, battTemp, battWord, badSensor, hot, shared: feat.banks === 'shared', pvParts, pvSub, stopped, stoppedLine };
}

// what to check when panels give nothing, in an owner's words (SOLAR-936, pick 7)
const PANEL_SWITCH = 'Check the panel switch next to the inverter is on.';
// Simple names no strings: every string problem folds into one card about the panels.
function simpleIssues(issues) {
  const strs = issues.filter(x => x.string);
  if (!strs.length) return issues;
  const nothing = strs.every(x => x.string === 'nothing');
  const one = { title: nothing ? 'Some panels made nothing today' : 'Some panels are making less than usual',
    todo: nothing ? PANEL_SWITCH : 'Check for shade, dirt or a tripped breaker.', since: nothing ? '' : 'Today' };
  let placed = false;
  return issues.flatMap(x => !x.string ? [x] : placed ? [] : (placed = true, [one]));
}

// Simple (SOLAR-397): a tile per part, its figure, one line of what it is doing, and a small
// chart of today under it. Panels, battery and grid from our own minute readings; inverter
// heat from SunSynk's inverter history, which the poller fetches every ten minutes (SOLAR-398).

// A day sparkline: `vals` are [minute, value | null] pairs across 0 to 1440, drawn into a box
// that stretches with the tile. `stroke` is a colour or a heat gradient (`heat`).
function EqSpark({ vals, lo, hi: top, stroke, fill, heat, outages }) {
  const gid = React.useId().replace(/:/g, '');
  const [hi] = useGlide([top], plantNow.plant + '|' + plantNow.day); // a higher peak rescales gently (SOLAR-960)
  const W = 1440, H = 100;
  const ys = v => H - 4 - (Math.max(lo, Math.min(hi, v)) - lo) / (hi - lo) * (H - 8);
  const d = seriesPath(0, vals.length - 1, i => vals[i][0], i => vals[i][1] == null ? null : ys(vals[i][1]));
  const area = fill ? seriesArea(0, vals.length - 1, i => vals[i][0], i => vals[i][1] == null ? null : ys(vals[i][1]), H) : null;
  return (
    <div className="chart-area eq-spark" aria-hidden="true">
      <svg viewBox={`0 0 ${W} ${H}`} width="100%" height="100%" preserveAspectRatio="none" style={{ display: 'block' }}>
        {heat && (
          <defs><linearGradient id={gid} gradientUnits="userSpaceOnUse" x1={0} x2={0} y1={ys(heat)} y2={ys(heat - 20)}>
            <stop offset="0" style={{ stopColor: 'var(--bad)' }} /><stop offset="0.5" style={{ stopColor: HEAT_WARM }} /><stop offset="1" style={{ stopColor: 'var(--muted)' }} />
          </linearGradient></defs>
        )}
        {(outages || []).map(([a, b], i) => <rect key={i} x={a * 5} y={0} width={Math.max(5, (b - a + 1) * 5)} height={H} fill="var(--bad)" fillOpacity="0.18" />)}
        {area && <path d={area} fill={fill} fillOpacity="0.15" stroke="none" />}
        <path d={d} fill="none" stroke={heat ? `url(#${gid})` : stroke} strokeWidth="1.5" vectorEffect="non-scaling-stroke" strokeLinejoin="round" />
      </svg>
    </div>
  );
}

function EqTile({ label, state, value, unit, sub, color, stale, spark }) {
  return (
    <section className={'card eq-tile' + (stale ? ' stale' : '')} aria-label={label} data-today>
      <span className="eq-tile-label">{label}</span>
      {/* the state as a word; the headline above keeps the page's one dot (SOLAR-411) */}
      <span className={'eq-tile-state ' + state[0]}>{state[1]}</span>
      <div className="eq-fig mono" style={stale || !color ? undefined : { color }}>{value}{unit && <span className="u">{unit}</span>}</div>
      <div className="eq-fig-sub">{sub || NBSP}</div>
      {spark || <div className="eq-spark" />}
    </section>
  );
}

function EquipmentSimple({ st, now, today, hist, gridDay }) {
  const { a, verdict } = st;
  const last = t => t ? 'Last reading ' + readAgo(t, now) : 'Not reporting';
  // the whole plant quiet: the problem card above says since when, so each tile says it once, plainly (SOLAR-407)
  const QUIET = ['stale', 'Not reporting'];
  const alerts = verdict && verdict.state === 'alert' ? verdict.alerts : [];
  const pts = (today && today.points) || [];
  const rows = (hist || []).filter(r => r.points && r.points.length);
  // ---- solar panels ----
  // before the first reading nothing is known: each tile says so (SOLAR-622)
  const NONE = ['stale', 'No reading yet'];
  const pvState = st.ps.none ? NONE : st.allQuiet ? QUIET
    : st.stopped.length ? ['warn', 'Needs a look']
    // one quiet: the same words and colour as the Inverters tile (SOLAR-936, pick 3)
    : st.quiet.length ? ['warn', (st.invs.length - st.quiet.length) + ' of ' + st.invs.length + ' reporting']
    : alerts.length ? ['warn', 'Needs a look']
    : st.night ? ['ok', 'Resting for the night']
    : ['ok', 'Working'];
  const pvVals = pts.map(p => [p.t, p.pv == null ? null : Math.max(0, p.pv)]);
  const pvMax = Math.max(500, ...pvVals.map(v => v[1] || 0));
  // ---- battery ----
  const battState = st.ps.none ? NONE : st.allQuiet ? QUIET : st.battStale ? ['stale', last(st.battAt)]
    : st.hot || st.badSensor ? ['warn', 'Needs a look']
    : ['ok', battWord(a.battState)];
  const battSub = st.battStale ? null : [a.battState === 'discharging' ? fmtPower(a.battPower) + ' out' : a.battState === 'charging' ? fmtPower(a.battPower) + ' in' : null,
    st.battTemp != null ? st.battTemp + ' °C' : null].filter(Boolean).join(' · ');
  // ---- inverters: the warmest one now, and the warmest of them through the day ----
  const n = st.invs.length, live = n - st.quiet.length;
  // before the first reading nothing is known to be on (SOLAR-622)
  // "reporting", as "Not reporting" and "1 of 2 reporting" say it; the grid keeps "On" (SOLAR-936, pick 2)
  const invState = st.ps.none ? NONE : !st.quiet.length ? ['ok', n === 1 ? 'Reporting' : n === 2 ? 'Both reporting' : 'All reporting']
    : st.allQuiet ? QUIET
    : ['warn', live + ' of ' + n + ' reporting'];
  const temps = Object.values(st.invT);
  // the warmest inverter now: the server's, picked before its degrees were rounded (SOLAR-802)
  const [warmSn, warm] = Object.entries(st.invT).find(([, t]) => t.warmest) || [];
  const hot = temps.some(t => t.hot != null);
  // the house's use, as Live and Home show it; output_w also counts what goes to the grid (SOLAR-675)
  const out = st.invs.filter(i => !st.old.includes(i)).reduce((s, i) => s + (i.load || 0), 0);
  // no temperature yet today (it comes every six hours): the power to the house is the figure, not a dash (SOLAR-407)
  const outParts = !warm && !st.allQuiet && !st.ps.none ? fmtPowerParts(out) : null;
  const heatVals = Array.from({ length: DAY_LAST + 1 }, (_, i) => {
    const vs = rows.map(r => r.points[i] && r.points[i].ac).filter(v => v != null);
    return [i * 5, vs.length ? Math.max(...vs) : null];
  });
  // ---- grid: voltage now, and any time off today, from our own minute readings (SOLAR-398) ----
  const volt = st.state?.grid?.volt ?? null;   // the server's: over 100 V, the first inverter by order (SOLAR-804)
  const gb = (gridDay && gridDay.buckets) || [];
  // the band is the server's minutes, as on the Grid tab (SOLAR-421, G2)
  const outages = (gridDay && gridDay.offRuns) || [];
  const offMin = gridOffMinutes(gridDay) || 0;
  const gridState = st.ps.none ? NONE : st.allQuiet ? QUIET : a.gridPresent == null ? ['stale', 'Not known']
    : a.gridPresent ? ['ok', 'On'] : ['warn', 'Off'];
  const vVals = gb.map(b => [b.i * 5, b.v]);
  return (
    <div className="eq-tiles">
      <EqTile label="Solar panels" state={pvState} value={st.pvParts[0]} unit={st.pvParts[1]} color={CC.pv} stale={st.allQuiet}
        sub={st.allQuiet ? st.pvSub : st.stoppedLine || st.pvSub + (a.pvNow > 0 ? ' · now ' + fmtPower(a.pvNow) : '')}
        spark={pvVals.length > 1 && <EqSpark vals={pvVals} lo={0} hi={pvMax} stroke={CC.pv} fill={CC.pv} />} />
      {st.hasBatt && <EqTile label="Battery" state={battState} value={a.battSoc ?? '—'} unit={a.battSoc != null ? '%' : null} color={CC.batt} stale={st.battStale || st.allQuiet}
        sub={battSub} spark={pts.some(p => p.soc != null) && <EqSpark vals={pts.map(p => [p.t, p.soc])} lo={0} hi={100} stroke={CC.batt} />} />}
      <EqTile label={n === 1 ? 'Inverter' : 'Inverters'} state={hot && !st.allQuiet ? ['warn', 'Running hot'] : invState}
        value={warm ? warm.ac : outParts ? outParts[0] : '—'} unit={warm ? ' °C' : outParts ? outParts[1] : null} stale={st.allQuiet}
        // which inverter and when, nothing else (SOLAR-936, pick 8)
        sub={outParts ? 'to the house now' : warm ? (n > 1 ? st.name(st.invs.find(i => i.sn === warmSn) || { sn: warmSn }) + ' ' : '') + tempAt(warm) : null}
        spark={heatVals.some(v => v[1] != null) && <EqSpark vals={heatVals} lo={30} hi={70} heat={rows[0]?.hot?.ac} />} />
      {st.hasGrid && <EqTile label="Grid" state={gridState} value={volt ? Math.round(volt) : '—'} unit={volt ? ' V' : null} color={volt ? CC.grid : 'var(--muted)'} stale={st.allQuiet}
        // nothing reporting: "no outage" is not known; one already measured stays (SOLAR-936, pick 4)
        sub={gb.length ? (offMin ? 'Off ' + fmtDuration(offMin) + ' today' : st.allQuiet ? null : 'No outage today') : null}
        spark={vVals.some(v => v[1] != null) && <EqSpark vals={vVals} lo={215} hi={255} stroke={CC.grid} outages={outages} />} />}
    </div>
  );
}

// Detailed (SOLAR-392): a card per part, the inverters side by side in columns so they
// read across; what only an installer would want sits under "More detail". The two day
// charts run full width below.

// A table with a column per inverter. `rows`: [label, cells], one cell per inverter, each
// { v, sub, cls } or null for nothing there (an inverter without that string).
function EqTable({ invs, st, now, rows }) {
  const many = invs.length > 1;
  return (
    <div className="eq-table">
      <table>
        {many && (
          <thead><tr><th />{invs.map(inv => {
            const down = st.old.includes(inv); // its column reads dashes; the Inverters card says why
            return <th key={inv.sn} scope="col" className={down ? 'down' : undefined}>{st.name(inv)}</th>;
          })}</tr></thead>
        )}
        <tbody>
          {rows.map(([label, cells]) => (
            <tr key={label}>
              <th scope="row">{label}</th>
              {cells.map((c, k) => (
                <td key={invs[k].sn} className={c && c.cls}>
                  {c ? <span className="mono">{c.v}</span> : null}
                  {c && c.sub && <span className="eq-sub">{c.sub}</span>}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

// Rows an everyday look doesn't need, folded shut.
function EqMore({ rows }) {
  const shown = rows.filter(r => r[1] != null);
  if (!shown.length) return null;
  return (
    <details className="eq-more">
      <summary>More detail<Icon id="chevron" /></summary>
      <dl className="eq-rows">{shown.map(([l, val]) => <div key={l}><dt>{l}</dt><dd className="mono">{val}</dd></div>)}</dl>
    </details>
  );
}

// number and unit stay on one line when a narrow cell wraps (SOLAR-833)
const eqVolts = v => v != null && v > 0 ? Math.round(v) + NBSP + 'V' : null;
const eqReadAt = (inv, now) => inv.readAt ? readAgo(inv.readAt, now) : '—';

// Solar panels: today's total, then each inverter's solar now, each string's yield with its
// live volts and amps, today and since installed. A string well below its usual share is red.
// Detailed's string rows. The check lists every string with power in its 15 days, and one stopped since
// (api_string_health): with its answer here, a string it doesn't list is an input nothing is wired to,
// not shown (SOLAR-936, pick 9). Also the count Equipment's loading outline holds (SOLAR-940).
function stringRows(invs, health) {
  const hi = (health && health.inverters) || [];
  const used = health && health.inverters ? (inv, no) => !!hi.find(x => x.sn === inv.sn)?.strings.some(s => s.no === no) : () => true;
  const nos = [...new Set(invs.flatMap(inv => {
    const h = hi.find(x => x.sn === inv.sn);
    return (h ? h.strings.map(s => s.no) : []).concat((inv.strings || []).map(s => s.no).filter(no => used(inv, no)));
  }))].sort((x, y) => x - y);
  return { hi, used, nos };
}
function EqPanelsCard({ st, snap, health, now }) {
  const v = st.verdict;
  const invs = snap.inverters;
  const down = inv => st.old.includes(inv); // figures from before a reconnect are not now (SOLAR-899)
  const { hi, used, nos } = stringRows(invs, health);
  const compared = v && (v.state === 'normal' || v.state === 'alert' || v.state === 'resting');
  const stringCell = (inv, no) => {
    const h = hi.find(x => x.sn === inv.sn);
    const hs = h && h.strings.find(s => s.no === no);
    const live = (inv.strings || []).find(s => s.no === no);
    // today's kWh is the server's, from the string's 5-minute blocks (SOLAR-802): the inverter
    // list's, or the string check's (today's only) when the newest upload left the string out
    if (!hs && !live || !used(inv, no)) return null;
    if (down(inv)) return { v: '—' };
    const stop = st.stopped.find(x => x.inv.sn === inv.sn && x.no === no);
    // a flagged string shows the check's own kWh, so a string that started since never reads
    // "0.3 kWh · Made nothing today"
    const alert = v && v.state === 'alert' && v.alerts.find(x => x.inv.sn === inv.sn && x.no === no);
    const kwh = alert && hs ? hs.todayKwh : live ? live.today : hs.todayKwh;
    const sub = live && live.v > 0 ? eqVolts(live.v) + ' · ' + (live.i || 0).toFixed(1) + NBSP + 'A' : null;
    // stopped now: since when, red (SOLAR-805)
    if (stop) return { v: fmtKwh(kwh), cls: 'bad', sub: 'Stopped since ' + stop.at };
    if (!alert) return { v: fmtKwh(kwh), sub };
    const usual = compared && hs && hs.usualKwh != null ? hs.usualKwh : null;
    return { v: fmtKwh(kwh), cls: 'bad', sub: alert.kind === 'nothing' ? 'Made nothing today' : usual != null ? 'Usually ' + fmtKwh(usual) + ' by now' : 'Less than usual' };
  };
  const toGo = (health && health.daysToGo) || 0; // the server's (plants.string_check, SOLAR-805)
  const note = v && {
    learning: 'String checks start in ' + toGo + (toGo === 1 ? ' day.' : ' days.'),
    early: 'Strings are checked once the panels have made ' + (health && health.minKwh) + ' kWh today.',
    dull: 'Not enough sun today to check the strings.',
    unchecked: 'Battery full, panels turned down. Strings not checked today.',
  }[v.state];
  const rows = [
    ['Solar now', invs.map(inv => ({ v: down(inv) ? '—' : fmtPower(inv.pvNow) }))],
    ...nos.map(no => ['String ' + no, invs.map(inv => stringCell(inv, no))]),
    ['Today', invs.map(inv => down(inv) && st.pvParts[0] === '—' ? { v: '—' } : { v: fmtKwh(inv.pvToday), cls: 'pv' })],
    ['Since installed', invs.map(inv => ({ v: fmtEnergySmart(inv.pvTotal) }))],
  ];
  return (
    <Card className="eq-card">
      <SectionTitle right={st.allQuiet ? NBSP : <>Now <b>{fmtPower(st.a.pvNow)}</b></>}>SOLAR PANELS</SectionTitle>
      <div className={'eq-big mono' + (st.allQuiet ? ' stale' : '')} style={st.allQuiet ? undefined : { color: CC.pv }}>{st.pvParts[0]}{st.pvParts[1] && <span className="u">{st.pvParts[1]}</span>}</div>
      <div className="eq-big-sub">{st.pvSub}</div>
      <EqTable invs={invs} st={st} now={now} rows={rows} />
      {note && <div className="eq-note">{note}</div>}
    </Card>
  );
}

// The battery: charge against the reserve, then what it is doing, its voltage, current and
// temperature, and what went in and out. Each pack as the inverters read it is folded away.
function EqBatteryCard({ st, snap, now }) {
  const { a } = st;
  const cfg = snap.config || {};
  const reserve = cfg.reserve ?? 20;
  const cap = cfg.battCapacity;
  const rows = [];
  if (st.battStale) rows.push(['Last reading', st.battAt ? readAgo(st.battAt, now) : '—']);
  else {
    rows.push(['Now', a.battState === 'discharging' || a.battState === 'charging' ? battWord(a.battState) + ' at ' + fmtPower(a.battPower) : battWord(a.battState)]);
    if (cap > 0 && a.battStoredKwh != null) rows.push(['Stored', kwhPair(a.battStoredKwh, cap, ' of ')]);
    if (a.battVoltage > 0) rows.push(['Voltage · current', a.battVoltage.toFixed(1) + ' V · ' + Math.abs(a.battCurrent || 0).toFixed(1) + ' A']);
    if (st.badSensor) rows.push(['Temperature', 'Sensor not reading', true]);
    else if (st.battTemp != null) rows.push(['Temperature', st.battTemp + ' °C' + (st.battWord ? ', ' + st.battWord : ''), st.hot]);
  }
  // a row each, named: "13.7 · 7.1" was easy to read the wrong way round (SOLAR-936, pick 6)
  const life = periodFigs(snap);
  if (!st.battStale) rows.push(['Charged today', fmtKwh(life.today?.chg ?? null)], ['Used today', fmtKwh(life.today?.dischg ?? null)]);
  // the Lifetime figures, when both are the inverters' own counters (SOLAR-795), under More detail
  const more = counted(life, 'chg') && counted(life, 'dischg') && life.lifetime.chg > 0
    ? [['Charged since installed', fmtEnergySmart(life.lifetime.chg)], ['Used since installed', fmtEnergySmart(life.lifetime.dischg)]] : [];
  // modules, packs, Ah and whose pack rows to show (a shared pack's under the inverter that reads
  // its sensor; a second bank a pack of its own): the server's (SOLAR-802)
  const eb = snap.eqBattery || {};
  const modules = eb.modules || 0, packs = eb.packs || 0;
  const packLine = (soc, volt, t) => [soc != null ? soc + '%' : '—', volt != null ? volt.toFixed(1) + ' V' : '—', t != null ? t + ' °C' : '—'].join(' · ');
  const packInvs = snap.inverters.filter(i => (eb.packSns || []).includes(i.sn)); // in the page's order (SOLAR-938)
  // the big % is the first bank's: with one inverter's two banks it says so and gives the other
  const bank2 = packInvs.length === 1 && packInvs[0].bank2;
  packInvs.forEach((inv, k, all) => {
    const name = all.length > 1 ? st.name(inv) + ', pack' : 'Pack';
    more.push([inv.bank2 ? name + ' 1' : name, packLine(inv.battSoc, inv.battVolt, inv.battTemp)]);
    if (inv.bank2) more.push([name + ' 2', packLine(inv.bank2.soc, inv.bank2.voltage, inv.bank2.temperature)]);
  });
  if (eb.ah > 0) more.push(['Capacity', eb.ah + ' Ah']);
  const soc = Math.max(0, Math.min(100, a.battSoc || 0));
  return (
    <Card className="eq-card">
      <SectionTitle right={<>{packs} {packs === 1 ? 'pack' : 'packs'} · {modules} {modules === 1 ? 'battery' : 'batteries'}</>}>BATTERY</SectionTitle>
      <div className={'eq-big mono' + (st.battStale ? ' stale' : '')} style={st.battStale ? undefined : { color: CC.batt }}>{a.battSoc ?? '—'}{a.battSoc != null && <span className="u">%</span>}</div>
      {bank2 && !st.battStale && <div className="eq-big-sub">Pack 1{bank2.soc != null ? '. Pack 2 is ' + bank2.soc + '%' : ''}</div>}
      <div className={'eq-meter' + (st.battStale ? ' stale' : '')}><i style={{ width: soc + '%', background: CC.batt }} /><b style={{ left: reserve + '%' }} /></div>
      <div className="eq-meter-scale"><span style={reserve > 60 ? { right: (100 - reserve) + '%' } : { left: reserve + '%' }}>{reserve}% reserve</span></div>
      <dl className="eq-rows">
        {/* a problem reads red, as its card at the top of the page does (SOLAR-411) */}
        {rows.map(([l, val, bad]) => <div key={l}><dt>{l}</dt><dd className={'mono' + (bad ? ' bad' : '')}>{val}</dd></div>)}
      </dl>
      <EqMore rows={more} />
    </Card>
  );
}

// The inverters side by side: on or not, what each sends to the house, model and firmware.
function EqInvertersCard({ st, now }) {
  const invs = st.invs;
  const down = inv => st.quiet.includes(inv);
  const stale = inv => st.old.includes(inv); // live figures only from a reading taken now (SOLAR-899)
  const rows = [
    ['State', invs.map(inv => st.ps.none ? { v: 'No reading yet' } : down(inv) ? { v: 'Not reporting', cls: 'warn', sub: inv.readAt ? 'Since ' + readAgo(inv.readAt, now) : null }
      : { v: 'Reporting', sub: 'Read ' + eqReadAt(inv, now) })],
    ['To the house now', invs.map(inv => ({ v: stale(inv) ? '—' : fmtPower(inv.load) }))],
    ['Temperature', invs.map(inv => {
      const t = st.invT[inv.sn];
      if (!t) return { v: '—' };
      return { v: t.ac + ' °C', cls: t.hot != null ? 'bad' : undefined,
        sub: (t.dc != null ? 'panel side ' + t.dc + ' °C, ' : '') + tempAt(t) };
    })],
    ['Home use today', invs.map(inv => ({ v: down(inv) && st.pvParts[0] === '—' ? '—' : fmtKwh(inv.loadToday) }))],
    // the brand's M1 / S2 as Main / Second; one inverter has no role to name (SOLAR-936, pick 5)
    ...(invs.every(inv => invRole(inv.model)) ? (invs.length > 1 ? [['Role', invs.map(inv => ({ v: invRole(inv.model) }))]] : [])
      : [['Model', invs.map(inv => ({ v: inv.model, cls: 'wrap' }))]]),
    ['Firmware', invs.map(inv => ({ v: inv.soft }))],
  ];
  // per inverter when there are several, so each row says whose it is
  const each = (label, f) => invs.map(inv => [invs.length > 1 ? st.name(inv) + ', ' + label.toLowerCase() : label, f(inv)]);
  const more = [
    ...each('Serial number', inv => inv.sn),
    ...each('Wi-Fi dongle', inv => inv.gsn !== '—' ? inv.gsn : null),
    ...each('Screen firmware', inv => inv.hmi !== '—' ? inv.hmi : null),
    ...each('Output voltage', inv => stale(inv) ? null : inv.phases.map(p => eqVolts(p.volt)).filter(Boolean).join(' · ') || null),
    ...each('Unused panel inputs', inv => inv.unusedInputs > 0 ? String(inv.unusedInputs) : null),
  ];
  return (
    <Card className="eq-card">
      <SectionTitle>{invs.length === 1 ? 'INVERTER' : 'INVERTERS'}</SectionTitle>
      <EqTable invs={invs} st={st} now={now} rows={rows} />
      <EqMore rows={more} />
    </Card>
  );
}

// The grid as each inverter sees it now; the day's story is the chart below.
function EqGridCard({ st }) {
  const { a } = st;
  const live = st.invs.filter(inv => !st.old.includes(inv));
  const volts = inv => inv.gridVolts.map(eqVolts).filter(Boolean).join(' · ') || eqVolts(inv.gridVolt) || '—';
  const rows = [['Grid', st.allQuiet || a.gridPresent == null ? '—' : a.gridPresent ? 'On' : 'Off', !st.allQuiet && a.gridPresent === false]];
  if (live.length === 1) rows.push(['Voltage', volts(live[0])]);
  else live.forEach(inv => rows.push([st.name(inv) + ', voltage', volts(inv)]));
  rows.push(['Frequency', !st.allQuiet && a.gridFreq > 0 ? a.gridFreq.toFixed(2) + ' Hz' : '—']);
  // an installer's figure, folded away (SOLAR-936, pick 11)
  const more = [['Power factor', !st.allQuiet && a.gridPf > 0 ? a.gridPf.toFixed(2) : null]];
  return (
    <Card className="eq-card">
      <SectionTitle>GRID SUPPLY</SectionTitle>
      <dl className="eq-rows">
        {rows.map(([l, val, bad]) => <div key={l}><dt>{l}</dt><dd className={'mono' + (bad ? ' bad' : '')}>{val}</dd></div>)}
      </dl>
      <EqMore rows={more} />
    </Card>
  );
}

function EquipmentDetailed({ st, snap, health, now, refreshKey }) {
  return (
    <>
      <div className="eq-cards">
        <EqPanelsCard st={st} snap={snap} health={health} now={now} />
        {st.hasBatt && <EqBatteryCard st={st} snap={snap} now={now} />}
      </div>
      <div className="eq-cards">
        <EqInvertersCard st={st} now={now} />
        {st.hasGrid && <EqGridCard st={st} />}
      </div>
      {/* inverter temperatures over a day (SunSynk history; nothing live reports them) */}
      <Card className="chart-card">
        <SectionTitle>TEMPERATURE</SectionTitle>
        <InverterHistoryChart kind="temp" refreshKey={refreshKey} plantInvs={st.invs} />
      </Card>
      {/* The supply over a day: voltage at each inverter's AC terminal, from SunSynk's history
          (two months back). A blackout shows as a shaded band, the grid's own off minutes.
          Off-grid, the inverter's own output and its frequency take its place. */}
      <Card className="chart-card">
        {/* not "Grid supply" again: the card above has that name (SOLAR-407) */}
        <SectionTitle>{st.hasGrid ? 'VOLTAGE' : 'OUTPUT'}</SectionTitle>
        <InverterHistoryChart kind={st.hasGrid ? 'ac' : 'output'} refreshKey={refreshKey} plantInvs={st.invs} />
      </Card>
    </>
  );
}

function InvertersTab({ snap: plant, today, refreshKey }) {
  const now = useNow(15000);
  // the inverter list is this tab's own (api_inverters, SOLAR-716), asked with each update
  // (kept with its plant, so a switch never shows the last plant's inverters)
  // (the newest ask wins: an older answer landing late is dropped)
  const [list, setList] = React.useState(null);
  const asked = React.useRef(0);
  const loadList = () => {
    const p = window.CURRENT_PLANT, n = ++asked.current;
    const keep = (l) => { if (n === asked.current) setList({ p, l }); };
    // a failed ask keeps the plant's last list, so a known fault stays shown (SOLAR-827)
    fetchInverters().then(keep).catch((e) => { if (!isStale(e) && n === asked.current) setList((cur) => listAfterFail(cur, p)); });
  };
  React.useEffect(loadList, [refreshKey]);
  useUpdates(loadList);
  // Panels: today's share of each string against its usual share by this time (0076). Asked on
  // open, on refresh, on coming back and with the store's update every 10 minutes; the shares move slowly.
  const [health, setHealth] = React.useState(null);
  const healthAt = React.useRef(0), healthAsked = React.useRef(0);
  // the newest ask wins: an older answer landing late is dropped (SOLAR-817), so a pre-midnight one
  // never replaces the midnight one
  const loadHealth = () => {
    healthAt.current = Date.now();
    const n = ++healthAsked.current, keep = (h) => { if (n === healthAsked.current) setHealth(h); };
    fetchStringHealth().then(keep).catch((e) => isStale(e) || keep(false));
  };
  // asked again at the plant's midnight: yesterday's check is not today's (SOLAR-802)
  React.useEffect(loadHealth, [refreshKey, plantDayNow()]);
  useUpdates((w) => { if (w.wake || Date.now() - healthAt.current >= 600000) loadHealth(); });
  // its state names the inverters not reporting and night as the plant's answer did: asked again
  // when those change, so Panels never disagrees with the rest of the page (SOLAR-817)
  const quietKey = Object.entries(plant?.state?.inverters || {}).filter(([, v]) => v.state === 'not_reporting' || v.state === 'waiting').map(([sn]) => sn).sort().join()
    + '|' + !!plant?.aggregate?.night;
  const quietSeen = React.useRef(quietKey);
  React.useEffect(() => { if (quietSeen.current !== quietKey) { quietSeen.current = quietKey; loadHealth(); } }, [quietKey]);
  // Today's temperatures: the same answer the Temperature chart asks for, shared, so no extra call
  // (each with its day, so the plant's midnight never shows yesterday's as today's, SOLAR-769)
  const [histGot, setHist] = React.useState(null);
  const hist = histGot && histGot.day === plantDayNow() ? histGot.rows : null;
  // no temperature yet today (it comes every six hours): yesterday's last stays, with its day (SOLAR-946)
  const [prevGot, setPrev] = React.useState(null);
  const [gridGot, setGridDay] = React.useState(null); // today's grid from our own readings (SOLAR-398)
  React.useEffect(() => {
    let alive = true;
    const day = plantDayNow();
    fetchInverterHistory(day, refreshKey).then(r => {
      if (!alive) return;
      setHist({ day, rows: r.inverters });
      if (!r.inverters.some(x => x.temp)) fetchInverterHistory(shiftDate(day, -1), refreshKey).then(y => { if (alive) setPrev({ day, rows: y.inverters }); }).catch(() => {});
    }).catch(() => {});
    fetchGridToday(refreshKey).then(r => { if (alive) setGridDay(r); }).catch(() => {});
    return () => { alive = false; };
  }, [refreshKey, plantDayNow(), plantNow.gridKey]);
  // Simple or Detailed is this viewer's own choice, kept across visits
  const [view, setView] = React.useState(() => { try { return localStorage.getItem('synsynk.eqView') === 'detailed' ? 'detailed' : 'simple'; } catch (e) { return 'simple'; } });
  const pickView = (v) => { setView(v); try { localStorage.setItem('synsynk.eqView', v); } catch (e) {} };

  const gridDay = gridGot && gridGot.day === plantDayNow() ? gridGot : null;
  // just past midnight the answer on screen is yesterday's: its last temperature holds while today's is asked
  const prev = prevGot && prevGot.day === plantDayNow() ? prevGot.rows
    : histGot && histGot.day === shiftDate(plantDayNow(), -1) ? histGot.rows : null;
  const temps = React.useMemo(() => hist && hist.some(r => r.temp) ? invTemps(hist) : invTemps(prev, true), [hist, prev]);
  const mine = list && list.p === window.CURRENT_PLANT ? list.l : null;
  const snap = React.useMemo(() => !mine ? null : withInverters(plant, mine), [plant, mine]);
  // the string check only for the plant's today (its answer says its day, SOLAR-802)
  const healthNow = health && health.day === plantDayNow() ? health : null;
  // strings once today's check is in (it drops unwired inputs); dc, a panel-side temperature line, once the temperatures are
  const tv = Object.values(temps);
  useShapeSave(plant, snap ? { n: snap.inverters.length, model: !snap.inverters.every(i => invRole(i.model)), ...(healthNow && { strings: stringRows(snap.inverters, healthNow).nos.length }),
    ...(tv.length && { dc: tv.some(t => t.dc != null) }) } : undefined);
  if (mine === false) return <div className="stack eq-tab"><Card><LoadFailed onRetry={loadList} /></Card></div>;
  // the list on its way: the plant's own answer says what it has, and on a first visit how many inverters (SOLAR-940)
  const id = plant.plant?.id;
  if (!snap) return <InvertersSkeleton shape={{ ...shapeOf(id), batt: plant.features?.hasBattery !== false, grid: plant.features?.hasGrid !== false,
    n: shapeMemo.read(id)?.n || Object.keys(plant.state?.inverters || {}).length || 1 }} />;
  const st = equipmentState(snap, healthNow, now, temps);
  const simple = view === 'simple';
  const issues = simple ? simpleIssues(st.issues) : st.issues;
  const n = issues.length;
  // no problem found, or nothing reporting at all, and the plant isn't live: the header's own word in its
  // colour, not that all is well (SOLAR-601) nor a second word for the same state (SOLAR-936, pick 1)
  const late = (n === 0 || st.allQuiet) && (st.ps.status === 'delayed' || st.ps.status === 'offline');
  // a stopped login: said plainly in grey; the red and Reconnect are the strip's at the top (SOLAR-899)
  // stays the heading even with an alert from its last figures; the alerts still list below
  const cut = !!snap.loginCut;
  const head = cut ? 'Disconnected' : st.ps.none && n === 0 ? 'No reading yet' : st.ps.waiting && n === 0 ? 'Reconnecting' : late ? st.ps.word
    : n === 0 ? 'Everything is working' : n === 1 ? '1 thing needs a look' : n + ' things need a look';

  return (
    <div className="stack eq-tab">
      <div className="eq-top">
        <span className="eq-label">Equipment</span>
        <Segmented size="sm" value={view} onChange={pickView} options={[{ value: 'simple', label: 'Simple' }, { value: 'detailed', label: 'Detailed' }]} />
      </div>

      {/* the one place that says whether things are OK */}
      <section className="eq-status" aria-label="Status">
        {/* red, as the problem cards under it are (SOLAR-407) */}
        <div className={'eq-head ' + (cut || n === 0 && (st.ps.waiting || st.ps.none) ? 'wait' : late ? { delayed: 'warn', offline: 'bad' }[st.ps.tone] || 'wait' : n ? 'bad' : 'ok')}>{head}</div>
        {n === 0 && st.ps.none && <div className="eq-head-sub">Waiting for the first reading.</div>}
        {n === 0 && st.lastAt && (!cut || snap.lastReading) && <div className="eq-head-sub">{st.ps.waiting ? 'Waiting for the first reading. ' : ''}Last reading {fmtAgo(new Date(st.lastAt), now)}</div>}
      </section>
      {n > 0 && (
        <div className="eq-problems">
          {issues.map(x => (
            <div className="eq-problem" key={x.title}>
              <div className="eq-problem-head"><b>{x.title}</b>{x.since && <span className="mono">{x.since}</span>}</div>
              <p>{x.todo}</p>
            </div>
          ))}
        </div>
      )}

      {simple ? <EquipmentSimple st={st} now={now} today={today} hist={hist} gridDay={gridDay} />
        : <EquipmentDetailed st={st} snap={snap} health={healthNow} now={now} refreshKey={refreshKey} />}
    </div>
  );
}

// The shape to hold while the first snapshot is on its way. Trends and Settings never wait
// on one — App draws those for real — so they have no skeleton here.
function TabSkeleton({ tab, cfg, plant }) {
  return tab === 'solar' || tab === 'home' || tab === 'grid' ? <EnergySkeleton tab={tab} shape={shapeOf(plant, cfg)} />
    : tab === 'inverters' ? <InvertersSkeleton shape={shapeOf(plant, cfg)} />
    : <LiveSkeleton cfg={cfg} plant={plant} />;
}

// ---------------------------------------------------------------- SETTINGS / ACCOUNT
// Account, Billing and Plant, each one scrolling page in the Settings area (SOLAR-250,
// SettingsArea below). A section is its title and note over a full-width card.

// Inline "are you sure" for a destructive row. Sits under the row it belongs to, in
// the same inset box the add-login form uses, so the question stays in the page
// instead of a browser dialog. Focus lands on Cancel, so a second Enter from the button
// that opened it cannot fire the deletion; Escape closes it the way a dialog would.
// preventScroll: autoFocus made the browser scroll Cancel into view, so the page jumped (SOLAR-258).
const focusNoScroll = (el) => el && el.focus({ preventScroll: true });
// busy: the change is on its way; the card stays, buttons off, until it lands (SOLAR-281).
// modal: over the page in a Dialog rather than in place under its row.
// danger: the action is red, as it undoes something; otherwise green. No action: Cancel alone.
// label names a modal one, the action's words by default.
function ConfirmCard({ title, text, children, action, onConfirm, onCancel, cancelLabel = 'Cancel', busy = false, modal = false, danger = true, label }) {
  const cancel = React.useRef(null);
  React.useEffect(() => focusNoScroll(cancel.current), []);
  const body = <>
    {title && <div className="confirm-title">{title}</div>}
    {text && <div className="confirm-text">{text}</div>}
    {children}
    <div className="conn-form-actions">
      <button type="button" className="ghost-btn" onClick={onCancel} ref={cancel} disabled={busy}>{cancelLabel}</button>
      {action && <BusyButton className={danger ? 'danger-btn' : 'save-btn'} onClick={onConfirm} busy={busy}>{action}</BusyButton>}
    </div>
  </>;
  if (modal) return <Dialog label={label || action} busy={busy} onClose={onCancel}>{body}</Dialog>;
  return (
    <div className="conn-form confirm-card" role="alertdialog" aria-label={action}
         onKeyDown={(e) => { if (e.key === 'Escape') onCancel(); }}>
      {body}
    </div>
  );
}

// { id, done } when a section should flash once on arrival (e.g. from "Set your rate");
// it scrolls itself into view first.
const SettingsFlash = React.createContext(null);

// bare: no card of its own; the children bring their own cards (Plants' logins).
// action: a button at the top right of the section's title (Plants' Add plant).
// head: the section is the whole page, so its title is the page's title (SOLAR-513).
// No children: the card is its head row alone (Billing's Cancellation, SOLAR-955).
function SettingsSection({ id, title, note, bare, action, head, children }) {
  const flash = React.useContext(SettingsFlash);
  const flashing = flash && flash.id === id;
  const ref = React.useRef(null);
  // A reload on #id scrolls back to it without the flash (SOLAR-165). Only on arrival:
  // the flash ending must not scroll again, or the page jumps once the cards above load (SOLAR-275).
  const arrived = React.useRef(false);
  const settle = React.useRef(null);
  React.useEffect(() => {
    const go = flashing || (!arrived.current && location.hash === '#' + id);
    arrived.current = true;
    const el = ref.current;
    if (!go || !el) return;
    const to = () => el.scrollIntoView({ block: 'start' });
    to();
    // The cards above fill in after this (Billing's plan, the phone's setup card) and push it
    // down, below the fold (SOLAR-473): keep it in view while they settle, until the user
    // scrolls or 3 s pass.
    settle.current?.();
    const again = setInterval(to, 150);
    const input = ['wheel', 'touchstart', 'keydown'];
    const stop = () => { clearInterval(again); clearTimeout(timer); input.forEach(e => removeEventListener(e, stop, true)); settle.current = null; };
    const timer = setTimeout(stop, 3000);
    input.forEach(e => addEventListener(e, stop, { capture: true, passive: true }));
    settle.current = stop;
  }, [flashing]);
  React.useEffect(() => () => settle.current?.(), []);
  const flashEnd = flashing ? (e) => { if (e.animationName === 'sset-flash') flash.done(); } : undefined;
  // A card's own title, note and button sit in its shaded head row, its rows under it (SOLAR-956, as
  // Plants' login cards). A page title (head) or a section of its own cards (bare) stays above.
  if (!head && !bare) return (
    <section id={'settings-' + id} className="sec" ref={ref} aria-labelledby={'settings-' + id + '-t'}>
      <div className={'sset sset-headed' + (flashing ? ' sset-flash' : '')} onAnimationEnd={flashEnd}>
        <div className="sec-intro sset-hd">
          <div>
            <h2 id={'settings-' + id + '-t'} className="sset-title">{title}</h2>
            {note && <p className="sset-note">{note}</p>}
          </div>
          {action}
        </div>
        {React.Children.toArray(children).length > 0 && <div className="sset-body">{children}</div>}
      </div>
    </section>
  );
  return (
    <section id={'settings-' + id} className="sec" ref={ref} aria-labelledby={'settings-' + id + '-t'}>
      <div className="sec-intro">
        <div>
          {React.createElement(head ? 'h1' : 'h2', { id: 'settings-' + id + '-t', className: 'sset-title' + (head ? ' sset-head' : '') }, title)}
          {note && <p className="sset-note">{note}</p>}
        </div>
        {action}
      </div>
      <div className={(bare ? 'sset-cards' : 'sset') + (flashing ? ' sset-flash' : '')}
           onAnimationEnd={flashing ? (e) => { if (e.animationName === 'sset-flash') flash.done(); } : undefined}>
        {bare ? children : <div className="sset-body">{children}</div>}
      </div>
    </section>
  );
}

// One line of a Settings card: its name and a note under it at the left, its control at the
// right (action, in actionClass's box). lead: before the name (a card's logo). children: after
// the row's parts, such as the dialog its button opens. hidden: a loading outline.
function SettingRow({ label, note, action, actionClass = 'conn-actions', lead, id, className = '', hidden, children }) {
  return (
    <div className={'conn-row' + (className ? ' ' + className : '')} id={id} aria-hidden={hidden || undefined}>
      {lead}
      <div className="conn-text">
        <div className="conn-user">{label}</div>
        {note != null && note !== false && <div className="conn-meta">{note}</div>}
      </div>
      {action && <div className={actionClass}>{action}</div>}
      {children}
    </div>
  );
}

// A plant under its login: the name, then its state (children).
function PlantLine({ name, children }) {
  return (
    <div className="login-plant">
      <div className="conn-user plant-nm">{name}</div>
      {children}
    </div>
  );
}

// Billing (SOLAR-641): the plan, the card, the payments and the cancel, all from the account's
// state (useAccount, api_account_state) and in the text catalog's words (AT, link.jsx). The
// server works out every count, price, plan name and date; these only lay them out.
// Changes for the billing date go through bookChange; payments through startPlan (link.jsx).

// The Plan card: name and price, its one status line, the places, then what needs doing.
function PlanSection({ acct, onPlans }) {
  const [busy, setBusy] = React.useState(false);
  const [choosing, setChoosing] = React.useState(false);
  // Past due (SOLAR-644): read again every minute while on screen, and when the morning's try
  // window closes, so a try that didn't run or a charge that landed shows without a reload.
  // Coming back to the tab, and the 15 s read while the bank answers, are the shell's (useAccountWatch).
  const due = acct?.state === 'past_due', win = due ? acct.retry_window_ends_at : null;
  React.useEffect(() => {
    if (!due) return;
    const on = () => { if (!document.hidden) reloadAccount().catch(() => {}); };
    const t = setInterval(on, 60000);
    const left = win ? Date.parse(win) - Date.parse(acct.at || new Date().toISOString()) - (Date.now() - (acct._got || Date.now())) : -1;
    const w = left > 0 && setTimeout(on, left + 1000);
    return () => { clearInterval(t); clearTimeout(w); };
  }, [due, win]); // eslint-disable-line react-hooks/exhaustive-deps
  if (!acct) return (
    // spans: the head puts them in its h2 and p
    <SettingsSection id="plan" title={<Skeleton as="span" w={110} h={20} r={6} style={{ display: 'inline-block' }} />}
      note={<Skeleton as="span" w={90} h={14} r={5} style={{ display: 'inline-block' }} />}
      action={<Skeleton w={112} h={34} r={9} />}>
      <Skeleton w={280} h={12} r={5} style={{ maxWidth: '100%' }} />
    </SettingsSection>
  );
  const running = acct.state === 'active' || acct.state === 'past_due';
  const note = acct.state === 'past_due' ? AT.pastDueNote(acct) : AT.owedNote(acct);
  const booked = AT.bookedChange(acct);
  const must = AT.mustChoose(acct);
  const undo = async () => {
    setBusy(true);
    const ok = await bookChange(acct.booked ? { action: 'cancel', unpaid: acct.unpaid_plan } : acct.cancel_at ? { action: 'undo_cancel' }
      // the plan and the interval booked with it are undone together (SOLAR-675)
      : acct.next_plan && acct.next_plan !== acct.plan ? { action: 'downgrade', plan: acct.plan, drop: [], period: acct.interval }
      : { action: 'interval', period: acct.interval }, acct.booked ? { name: 'plan_booking_cancelled', props: { plan: acct.booked.plan, period: acct.booked.interval } } : { name: 'plan_change_undone', props: { plan: acct.plan } });
    setBusy(false);
    if (ok) toast(AT.pay.undone);
  };
  // The card's head (SOLAR-955): the plan's name, its price under it, or with no price its one
  // dated line ("Free until…", "Home ended on…"). "Renews on" is left to Next payment, said once.
  const sub = acct.state === 'ended' || acct.state === 'trialing' ? AT.planStatus(acct)
    : AT.planPrice(acct) ?? (acct.state === 'past_due' ? null : AT.planStatus(acct));
  const action = acct.state === 'past_due' || acct.owed_minor ? null   // every plan change is refused while unpaid or owed
    : acct.cancel_at ? null     // a cancelled plan changes only after Keep, in its note (SOLAR-949)
    : running ? <button type="button" className="ghost-btn" onClick={onPlans}>{acct.plan ? AT.billing.changePlan : AT.billing.seePlans}</button>
    : <button type="button" className="save-btn" onClick={onPlans}>{AT.billing.seePlans}</button>;
  const bad = note && acct.past_due_reason !== 'checking';
  return (
    <SettingsSection id="plan" title={AT.planTitle(acct)} note={sub} action={action}>
      {/* a payment to make comes first, with its one button (SOLAR-955) */}
      {note && (
        <PlanNote tone={bad ? 'bad' : 'warn'} head={bad && AT.accountAlert(acct, false)}
          acts={note.button && <button type="button" className="save-btn" onClick={() => settlePayment(acct.due_bill?.id)}>{note.button}</button>}>
          {note.text}
        </PlanNote>
      )}
      {must && (
        <PlanNote tone="warn" acts={<button type="button" className="save-btn" onClick={() => setChoosing(true)}>{must.button}</button>}>{must.body}</PlanNote>
      )}
      {/* plants to choose leave Plants out: with no Next payment either, no list */}
      {(running || acct.state === 'trialing') && (!must || acct.state === 'active') && (
        // the plan's facts, label left and value right, as billing pages list them (SOLAR-949, SOLAR-955)
        <dl className="plan-facts">
          {/* plants to choose: the note above says how many */}
          {!must && <div><dt>Plants</dt><dd>{AT.placesLine(acct)}{AT.placesFrom(acct) && <span className="plan-fact-sub">{AT.placesFrom(acct)}</span>}</dd></div>}
          {/* kept beside a booked change's note: the note says what changes, this what is charged (SOLAR-949) */}
          {acct.state === 'active' && <div><dt>Next payment</dt><dd>{AT.nextPayment(acct)}</dd></div>}
        </dl>
      )}
      {acct.state === 'ended' && !AT.planLink.waiting(acct) && acct.history_kept_until && <p className="plan-meta">{AT.payScreen(acct, !!note)?.body}</p>}
      {booked && (
        <PlanNote tone="warn" acts={<button type="button" className="ghost-btn" disabled={busy} aria-busy={busy} onClick={undo}>{booked.button}</button>}>
          {booked.text}
        </PlanNote>
      )}
      {choosing && <ChooseDialog acct={acct} from="billing" onDone={() => setChoosing(false)} />}
    </SettingsSection>
  );
}

// A tinted note in the Plan card, its text left and its buttons right, as billing pages show a
// scheduled change or a failed payment (SOLAR-512). tone: 'warn' | 'bad'. head: a bold first line.
function PlanNote({ tone, head, acts, children }) {
  return (
    <div className={'plan-note ' + tone}>
      <div className="plan-note-t">{head && <b className="plan-note-h">{head}</b>}{children}</div>
      {acts && <div className="plan-acts">{acts}</div>}
    </div>
  );
}
// The saved card. Change card opens Paystack's card page for the market's smallest charge,
// which goes back once the card is saved. Past due: Pay with another card in Plan does both.
// Its button: Change card on a running plan with a card, Add card on one with none (a card
// switched off after a decline), nothing otherwise.
const cardAction = (a) => a.state !== 'active' || !(a.plan || a.booked) ? null : a.card ? AT.billing.changeCard : AT.billing.addCard;
export { cardAction };
function CardSection({ acct }) {
  const [busy, setBusy] = React.useState(false);
  const [asking, setAsking] = React.useState(false);
  if (!acct || (!acct.card && !acct.had_plan)) return null;
  // a card refused for good stays on show, marked as one we can't charge
  const c = acct.card || acct.refused_card;
  const label = cardAction(acct);
  // first a step saying what the card page charges and that it comes back (SOLAR-955)
  const t = AT.cardCheck(acct);
  const answer = (choice) => window.track('card_check_review_done', { choice, card: acct.card ? 'saved' : 'none' });
  // the step shuts first: the opening note takes over until the card page opens
  const go = async () => { answer('continue'); setAsking(false); setBusy(true); await changeCard(); setBusy(false); };
  const action = label && <>
    <button type="button" className="ghost-btn" disabled={busy || asking} onClick={() => setAsking(true)}>{label}</button>
    {asking && <ConfirmCard modal danger={false} label={t.title} title={t.title} text={t.text} action={t.button} busy={busy} onConfirm={go} onCancel={() => { answer('cancel'); setAsking(false); }} />}
  </>;
  return (
    <SettingsSection id="payments" title={AT.billing.cardHead} action={action}>
      {c ? <SettingRow lead={<CardLogo brand={c.card_type} />} label={AT.cardLine(acct, c)} note={AT.cardSub(acct)} />
        : <div className="field-note">{AT.billing.noCard}</div>}
    </SettingsSection>
  );
}

// The brand's own mark, as card lists in other apps show it. Paystack takes Visa, Mastercard and
// Amex; anything else keeps the name in text.
function CardLogo({ brand }) {
  const b = (brand || '').toLowerCase();
  if (b === 'visa') return (
    <svg className="pay-card pay-logo" viewBox="0 0 46 30" aria-hidden="true">
      <rect width="46" height="30" rx="5" fill="#fff" />
      <text x="23" y="19.5" textAnchor="middle" fill="#1a1f71" fontFamily="Arial, sans-serif" fontSize="12.5" fontWeight="800" fontStyle="italic">VISA</text>
    </svg>
  );
  if (b === 'mastercard') return (
    <svg className="pay-card pay-logo" viewBox="0 0 46 30" aria-hidden="true">
      <rect width="46" height="30" rx="5" fill="#1c1c1c" />
      <circle cx="18.5" cy="15" r="8" fill="#eb001b" /><circle cx="27.5" cy="15" r="8" fill="#f79e1b" />
      <path d="M23 8.4a8 8 0 0 1 0 13.2 8 8 0 0 1 0-13.2z" fill="#ff5f00" />
    </svg>
  );
  if (b === 'american express' || b === 'amex') return (
    <svg className="pay-card pay-logo" viewBox="0 0 46 30" aria-hidden="true">
      <rect width="46" height="30" rx="5" fill="#016fd0" />
      <text x="23" y="19" textAnchor="middle" fill="#fff" fontFamily="Arial, sans-serif" fontSize="10" fontWeight="800" fontStyle="normal" letterSpacing=".5">AMEX</text>
    </svg>
  );
  return <span className="pay-card" aria-hidden="true">{(brand || 'card').toUpperCase().slice(0, 4)}</span>;
}

// The last six payments, each from its frozen bill (SOLAR-489). No PDF yet (SOLAR-265).
function BillsSection({ acct }) {
  if (!acct || !acct.bills.length) return null;
  return (
    <SettingsSection id="invoices" title={AT.billing.billsHead}>
      {/* one row a payment: the date over the plan, the amount right with a refund under it,
          the same on a phone and a laptop (SOLAR-955) */}
      <ul className="bill-rows">
        {acct.bills.map(b => {
          const r = AT.billRow(acct, b);
          return (
            <li key={b.id} className="bill-row">
              <span>{r.when}<small>{r.what}</small></span>
              <span className="bill-amt">{r.amount}{r.note && <small>{r.note}</small>}</span>
            </li>
          );
        })}
      </ul>
    </SettingsSection>
  );
}

// Cancel plan, last on Billing as on most billing pages: a running plan not already ending.
// What happens when comes from the catalog; the history date from the server.
function CancelSection({ acct }) {
  const [busy, setBusy] = React.useState(false);
  const [asking, setAsking] = React.useState(false);
  if (!acct || (acct.unpaid_plan ? !acct.may_cancel_unpaid : acct.state !== 'active') || !acct.plan || acct.cancel_at) return null;
  const t = AT.cancelDialog(acct);
  const go = async () => {
    setBusy(true);
    const first = !!acct.may_cancel_unpaid;
    const a = await bookChange({ action: 'cancel', ...(first && { unpaid: acct.unpaid_plan }) }, { name: 'plan_cancel_done', props: { plan: acct.plan, first } });
    if (first && a?.state === 'ended') return location.reload();   // the pay screen takes over
    setBusy(false); setAsking(false);
  };
  return (
    // the head row alone: its name and the button (SOLAR-955)
    <SettingsSection id="cancel" title={AT.billing.cancelHead} action={<>
      <button type="button" className="danger-btn" disabled={busy || asking} onClick={() => setAsking(true)}>{AT.billing.cancelPlan}</button>
      {asking && (
        <ConfirmCard modal title={t.title} action={t.button} cancelLabel={t.keep} busy={busy} onConfirm={go} onCancel={() => setAsking(false)}>
          <div className="pay-review-box cancel-steps">{t.steps.map(([k, v]) => <div key={k}><b>{k}</b>{v}</div>)}</div>
        </ConfirmCard>
      )}
    </>} />
  );
}

// The plans the pop-up shows for the monthly/yearly switch: every plan at the switch's interval.
// A move takes that interval with it (SOLAR-675): monthly to yearly on the same or a bigger plan
// starts the year at the payment, yearly to monthly turns monthly at the billing date; a smaller plan books both.
const planRunning = (a) => !!a && (a.state === 'active' || a.state === 'past_due') && !!a.plan;
const planRows = (a, view) => a.prices.filter(p => p.interval === view);
export { planRows };
// What a plan's button does first: 'book' (on a free plan: booked for its end, the pick only when more
// plants are chosen than it has), 'interval' (the same plan, yearly to monthly: booked), 'year'
// (the same plan, monthly to yearly: paid now with the plants it has, SOLAR-761), 'keep' (a
// smaller plan: which plants stay) or 'checkout' (the final pick, then pay). pick false: the
// pick would list no plant (an ended account with no login), so it goes on with none.
const planStep = (a, row) => {
  const running = planRunning(a);
  if (running && row.plan === a.plan) return { mode: row.interval === 'year' && a.interval === 'month' ? 'year' : 'interval', pick: false };
  if (a.free_until && !a.plan) return { mode: 'book', pick: a.plants.filter(p => p.chosen).length > row.places };
  const cur = running ? a.prices.find(p => p.plan === a.plan)?.places ?? a.places : 0;
  const mode = running && row.places < cur ? 'keep' : 'checkout';
  return { mode, pick: pickLogins(a, mode).length > 0 };
};
export { planStep };

// The plans pop-up (SOLAR-953): what both plans give, a monthly/yearly switch, then one row per
// plan with a circle, priced for this account (a running plan keeps its launch price), and one
// button. The plan that fits every linked plant starts picked, else the running one.
// A first plan, a restart and an upgrade ask for the final plant choice, then pay. A smaller
// plan asks which plants it keeps, then is booked for the billing date.
function PlansDialog({ acct, onClose }) {
  const { useState, useEffect } = React;
  const running = planRunning(acct);
  const [view, setView] = useState(() => (running ? acct.interval : 'month'));
  const [sel, setSel] = useState(null);   // the picked plan's name; null: the fitting or running one
  const [pick, setPick] = useState(null);   // { row, mode: 'checkout' | 'keep' }
  const [busy, setBusy] = useState(false);
  useEffect(() => { window.track('plan_page_shown', { state: acct?.state }); }, []);
  // the website's pricing named a plan: its pick opens once the state is here
  useEffect(() => {
    if (!acct || running) return;
    const want = takeWantPlan();
    const row = want && acct.prices.find(p => p.plan === want.plan && p.interval === want.period);
    if (row) { setView(row.interval); setSel(row.plan); window.track('website_plan_done', { plan: row.plan, period: row.interval }); choose(row); }
  }, [!!acct]);
  const head = acct ? AT.plansHead(acct) : { title: 'Plans', sub: null };
  // keep: a click beside the pop-up doesn't close it (the plant pick step: ticks would be lost)
  const pop = (body, keep = false) => <Dialog size="mid" keep={keep} label={head.title} busy={busy} onClose={() => !busy && onClose()}>{body}</Dialog>;
  if (!acct) return pop(
    <div className="settings-page plan-pop">
      <div className="page-head"><h1>{head.title}</h1></div>
      <div className="plan-rows" aria-hidden="true">{[0, 1].map(i => <Skeleton key={i} h={76} r={14} />)}</div>
    </div>
  );
  const rows = planRows(acct, view);
  function choose(row) {
    if (acct.state === 'past_due') return toast(AT.refused('past_due'), { error: true });
    // a cancelled plan changes nothing until the cancel is undone (Keep on Billing)
    if (acct.cancel_at) return toast(AT.refused('the plan is cancelled'), { error: true });
    const { mode, pick: ask } = planStep(acct, row);
    if (mode === 'interval') {
      // the same plan, yearly to monthly: from the billing date
      return bookChange({ action: 'interval', period: row.interval }, { name: 'yearly_switch_done', props: { plan: row.plan, interval: row.interval } })
        .then(a => { if (a) { toast(AT.pay.booked); onClose(); } });
    }
    if (mode === 'year') {
      return startPlan(acct, row.plan, row.interval, acct.plants.filter(p => p.chosen).map(p => p.plant),
        { paidEvent: { name: 'yearly_switch_done', props: { plan: row.plan, interval: row.interval } } });
    }
    if (ask) return setPick({ row, mode });
    picked(mode === 'book' ? acct.plants.filter(p => p.chosen).map(p => p.plant) : [], { row, mode });
  }
  async function picked(ids, now = pick) {
    const { row, mode } = now;
    setPick(null);
    if (!ids) return;
    if (mode === 'keep') {
      setBusy(true);
      const drop = acct.plants.filter(p => p.chosen && !ids.includes(p.plant)).map(p => p.plant);
      const a = await bookChange({ action: 'downgrade', plan: row.plan, drop, period: row.interval }, { name: 'downgrade_done', props: { plan: row.plan, drop: drop.length, interval: row.interval } });
      setBusy(false);
      if (a) { toast(AT.pay.booked); onClose(); }
      return;
    }
    window.track('checkout_pick_done', { plan: row.plan, count: ids.length });
    startPlan(acct, row.plan, row.interval, ids, { newCard: !running && mode !== 'book' });
  }
  const cards = rows.map(row => ({ row, c: AT.planCard(acct, row) }));
  const own = acct.booked ?? acct;   // the plan it has stays picked at the other interval too
  const on = cards.find(x => x.row.plan === sel) || cards.find(x => x.c.fits) || cards.find(x => x.c.current)
    || ((acct.state === 'active' || acct.state === 'past_due') && cards.find(x => x.row.plan === own.plan)) || cards[0];
  const step = on && planStep(acct, on.row);
  // the plant pick: a step in this pop-up, Back to the plans (SOLAR-959)
  if (pick) return pop(<ChooseDialog acct={acct} mode={pick.mode === 'book' ? 'keep' : pick.mode} plan={{ name: pick.row.name, places: pick.row.places }} from="plans" onDone={picked} onBack={() => setPick(null)} />, true);
  return pop(
    <div className="settings-page plan-pop">
      <div className="page-head"><h1>{head.title}</h1>{head.sub && <p>{head.sub}</p>}</div>
      <Segmented block className="plan-period" label="Billing" value={view} onChange={setView}
                 options={[{ value: 'month', label: AT.plans.monthly }, { value: 'year', label: AT.plans.yearly }]} />
      <div className="plan-rows" role="radiogroup" aria-label={head.title}>
        {cards.map(({ row, c }) => (
          <label key={row.plan} className={'plan-row' + (on.row === row ? ' on' : '')}>
            <input type="radio" name="plan-pick" checked={on.row === row} disabled={busy} onChange={() => setSel(row.plan)} />{/* reuse-check: allow: one plan of two, a circle (SOLAR-953) */}
            <span className="plan-row-id">
              <b>{c.name}{' '}{c.current ? <span className="plan-mine">{AT.plans.current}</span> : c.fits && <span className="plan-fits">{AT.plans.fits}</span>}</b>
              <span>{c.places}</span>
            </span>
            <span className="plan-row-price">
              <span><b>{c.price}</b> {c.per}</span>
              {c.offer && <span>{c.was && <><s>{c.was}</s>{' '}</>}<span className="plan-offer">{c.offer}</span></span>}
            </span>
          </label>
        ))}
      </div>
      <p className="plan-inc">{AT.plans.include}</p>
      {on.c.next && on.c.button && step.pick && <p className="plan-next">{on.c.next}</p>}
      <button type="button" className="save-btn plan-go" disabled={busy || !on.c.button} onClick={() => choose(on.row)}>
        {on.c.button ? (step.pick ? AT.plans.pick : AT.plans.go) : AT.plans.current}
      </button>
      <p className="plan-fine">{AT.plans.fine}{on.c.offer && <><br />{AT.plans.keepPrice}</>}</p>
    </div>
  );
}

// Plants: the signed-in user's SunSynk logins, each with its plants and their state, one row each with its plants, a reconnect in
// place when the token has died, and a remove. Adding or removing a login changes
// which plants the app can see, so the app reloads its plant list afterwards; when
// the last login goes there is nothing left to show and the app turns to its empty pages.
// `links` is the gate's own list (LinkGate), already read before the page opened, so the
// section draws at once and its changes reach the rest of the app (SOLAR-96).
// Plant states (stopped, deleted) and their buttons were on Billing from SOLAR-250, on Plants since SOLAR-513.
// A login's quiet actions: change its password, remove it (SOLAR-251). The header's menus
// (usePopover, MenuList in app.jsx) do the opening, closing and arrow keys.
function LoginMenu({ email, busy, onPassword, onRemove, removeLabel = 'Remove login' }) {
  const [open, setOpen, ref] = usePopover();
  const pick = (fn) => () => { setOpen(false); fn(); };
  return (
    <div className="login-more" ref={ref}>
      {/* a word, not three dots, so it reads as a button (SOLAR-285) */}
      <button type="button" className="login-manage" aria-haspopup="menu" aria-expanded={open} aria-label={'Manage login ' + email}
              disabled={busy} aria-busy={busy} onClick={() => setOpen(o => !o)}>
        Manage login
        <Icon id="chevron" />
      </button>
      {open && (
        <MenuList className="login-menu" label={email}>
          {onPassword && <button type="button" role="menuitem" onClick={pick(onPassword)}>Change password</button>}
          <button type="button" role="menuitem" className="menu-danger" onClick={pick(onRemove)}>{removeLabel}</button>
        </MenuList>
      )}
    </div>
  );
}

// acct: the account's state (useAccount): which plants are chosen, locked or waiting to be
// deleted, and whether a login may be added. With no plan nothing is read, so no fault words
// and no Add plant; Billing's See plans is the way on (SOLAR-578).
function SunSynkConnectionSection({ onChanged, links, acct, head }) {
  const noPlan = acct?.state === 'ended';
  const { useState } = React;
  const { accounts, error, refresh } = links;
  const [busy, setBusy] = useState(null);
  const fail = (text) => toast(text, { error: true }); // SOLAR-166
  // null | 'add' | account_id being reconnected. An email's Add your plant opens on 'add' (SOLAR-473):
  // read while rendering, taken once on screen, as React can throw away a first render.
  const [mode, setMode] = useState(() => (addAsked() ? 'add' : null));
  React.useEffect(() => { if (mode === 'add') takeAddAsk(); }, []);
  const live = accounts.filter(a => a.status !== 'disabled');
  // Reconnect asked (email or header, SOLAR-893): the plant on screen's stopped login opens its form,
  // once the logins are in; a login that works again opens nothing. The header asks again while here.
  const ds = usePlantStore();
  const [asks, setAsks] = useState(0);
  React.useEffect(() => { const on = () => setAsks(n => n + 1); window.addEventListener('ps-reconnect', on); return () => window.removeEventListener('ps-reconnect', on); }, []);
  const mine = live.find(a => (a.plants || []).some(p => String(p.plant_id) === String(ds.plant)) && a.kind !== 'share');
  React.useEffect(() => {
    if (!live.length || ds.plant == null || !reconnectAsked()) return;
    if (mine?.status === 'needs_reconnect') setMode(mine.account_id); else reconnectDone();
  }, [live.length, ds.plant, mine?.status, asks]); // eslint-disable-line react-hooks/exhaustive-deps
  // A failed read with nothing listed says nothing about the logins; "No login connected"
  // would be a guess. Try again re-reads.
  const unread = !!error && !live.length;
  const [checking, setChecking] = useState(false);
  const retry = async () => { setChecking(true); await refresh(); setChecking(false); };
  // "read 2 min ago": freshness is what a login row is for, not the calendar date
  // at its plants' zone, which needn't be the one on screen's; plants in two zones: no date (SOLAR-769)
  const ago = (acc) => {
    const zones = new Set((acc.plants || []).map(p => ds.states?.[p.plant_id]?.state?.tz || null));
    return fmtAgo(new Date(acc.last_ok_at), undefined, zones.size === 1 ? [...zones][0] : null);
  };
  // Waits for the fresh list, so the form's "Connecting…" holds until the login is listed.
  const changed = async (linked) => {
    const wasAdding = mode === 'add';
    const readError = await refresh();
    setMode(null); reconnectDone(); onChanged && onChanged(linked, wasAdding);
    if (readError) { toast('Connected. Reload the page to see it here.'); return; }
    const paused = new Set((linked?.paused || []).map(Number));
    const on = (linked?.plants || []).filter(p => !paused.has(Number(p.id)));
    const off = (linked?.plants || []).filter(p => paused.has(Number(p.id)));
    toast(wasAdding ? 'Login added.' : 'Login reconnected.');
  };
  // " Plant 495944 is now in your plant list." for one plant, "… and … are …" for more
  const plantsLine = (plants, what) => {
    const names = (plants || []).map(p => plantLabel(p));
    if (!names.length) return '';
    const list = names.length > 1 ? names.slice(0, -1).join(', ') + ' and ' + names[names.length - 1] : names[0];
    return ' ' + list + (names.length > 1 ? ' are ' : ' is ') + what + '.';
  };
  // Removing asks once, inline under the row, in the app's own language rather than a
  // browser dialog. 'confirming' holds the account_id whose card is open.
  const [confirming, setConfirming] = useState(null);
  const [leaving, setLeaving] = useState(null); // account_id folding away after a remove
  // Remove login: which chosen plants go with it and whether each one's history is deleted
  // now or kept by another account (the catalog, from the account's state).
  const removeText = (acc) => (acct ? AT.removeLogin(acct, acc.account_id, acc.kind === 'share') : []).map(l => <div key={l} className="confirm-text">{l}</div>);
  // The plants that go, in the pay pop-up's darker box, a panel before each (SOLAR-368).
  const removeList = (acc) => !!acc.plants?.length && (
    <div className="remove-plants">
      {acc.plants.map(p => (
        <div key={p.plant_id} className="remove-plant"><Icon id="panel" />{plantLabel(p)}</div>
      ))}
    </div>
  );
  const remove = async (acc) => {
    const last = live.length === 1;
    setConfirming(null);
    setBusy(acc.account_id);
    try {
      await saveLinkRemove(acc.account_id);
      window.track('login_remove_done');
      reloadAccount().catch(() => {});
      // The last login: re-reading the list leaves no plant, so the app turns to its empty
      // pages in place. A reload here blanked the screen first (SOLAR-98).
      const gone = 'Login removed.' + plantsLine(acc.plants, 'no longer in your plant list');
      if (last) { await refresh(); toast(gone); return; }
      setBusy(null); setLeaving(acc.account_id);
      // The row stays folded until the fresh list drops it; clearing it first popped it back.
      // If that read fails the old list stays, so the row stays folded rather than showing
      // a login that is gone. Not changed(): an Add form open meanwhile keeps its fields.
      const [readError] = await Promise.all([refresh(), new Promise(r => setTimeout(r, 240))]); // matches .conn-row.leaving
      onChanged && onChanged();
      if (readError) toast('Removed. Reload the page to update this list.'); else { setLeaving(null); toast(gone); }
    } catch (e) { fail('Couldn’t remove the login. Try again.'); setBusy(null); setLeaving(null); }
  };
  // Each plant once, with its state from the account: chosen and read, locked, reconnect, or
  // waiting to be deleted (its "kept until" only when it has a delete date).
  const plantOk = {};
  live.forEach(a => (a.plants || []).forEach(p => { plantOk[p.plant_id] = plantOk[p.plant_id] || a.status === 'ok'; }));
  const allPlants = [...new Map(live.flatMap(a => a.plants || []).map(p => [p.plant_id, p])).values()];
  const stateOf = (id) => acct?.plants.find(x => x.plant === Number(id));
  // the brand's name for "<brand> down", from a plant's answer (the screen's plant's, else the menu's)
  const brandOf = (ps) => ps.map(p => String(ds.plant) === String(p.plant_id) ? ds.snap?.state?.brand : ds.states?.[p.plant_id]?.state?.brand).find(Boolean);
  const [choosing, setChoosing] = useState(false);
  // How each running plant is doing, in the plant menu's words (StatusPill), asked again as the logins change
  React.useEffect(() => { requestStates(); }, [accounts]);
  // A plant: a panel, its name, then its state at the right, its detail under it (StatusPill quiet);
  // Live says nothing (SOLAR-954). skip: the reason its login's line says.
  const plantRow = (p, shared, ok, skip) => {
    const ps = stateOf(p.plant_id);
    const tag = acct && ps ? AT.plantTag(acct, ps) : null, kept = acct && ps ? AT.plantKept(acct, ps) : null;
    const name = plantLabel(p);
    return (
      <PlantLine key={p.plant_id} name={<><Icon id="panel" />{name}</>}>
        {/* gone from SunSynk: the owner removed the share (SOLAR-310), or the login no longer lists it */}
        {p.share_gone ? <span className="pm-state status-offline">{shared ? 'Share removed' : 'Not in SunSynk'}</span>
          : kept ? <span className={'pm-state' + (ps.purged ? '' : ' status-delayed')}>{kept}</span>
          : tag ? <span className="pm-state">{tag}</span>
          /* a login that stopped says so once, on its own line above */
          : !ok && !shared ? null
          : <StatusPill id={p.plant_id} quiet skip={skip} />}
      </PlantLine>
    );
  };
  // Choose plants opens the one pop-up every change of chosen plants goes through; the line
  // under the title is the places and the chosen plants, in the catalog's words.
  return (
    <SettingsSection id="connection" title="Plants" head={head} bare
      note={acct && acct.may_choose && acct.state !== 'none' && AT.plantsHead(acct)}
      action={!unread && <div className="plants-acts">
        {mayPick(acct) && <button type="button" className="ghost-btn" onClick={() => setChoosing(true)}>{AT.billing.choosePlants}</button>}
        {acct?.may_add_login && <button type="button" className="save-btn" onClick={() => setMode('add')}>Add plant</button>}
      </div>}>
      {!unread && mode === 'add' && (
        // A form over the page (SOLAR-286). Cancel re-reads too: a login with no plant yet is saved but not listed.
        <LinkDialog title="Add plant"
          onLinked={changed} onCancel={() => { setMode(null); refresh(); }} />
      )}
      {unread ? (
        <div className="sset"><SettingRow label="Couldn’t load your logins" note={NBSP}
          action={<BusyButton className="ghost-btn" onClick={retry} busy={checking} busyText="Checking…">Try again</BusyButton>} /></div>
      ) : !live.length ? (
        <div className="sset"><div className="field-note">No login connected.</div></div>
      ) : (
        // A card per login (SOLAR-954): a shaded head with the email and Manage login, its plants
        // as rows under it. The login's state shows, on one line under the email, only when it
        // needs something; never again on its plants.
        <>
          {choosing && <ChooseDialog acct={acct} from="plants" onDone={(ids) => { setChoosing(false); if (ids) { refresh(); onChanged && onChanged({ plants: ids.map(id => ({ id })) }, true); } }} />}
          {live.map(acc => {
            const ok = acc.status === 'ok';
            const plants = acc.plants || [];
            // Plants shared to our login (SOLAR-310): the login is ours, so no password to change.
            const shared = acc.kind === 'share';
            const who = shared ? 'Shared plants' : acc.username;
            const at = shared ? 0 : who.indexOf('@') + 1; // 0 when there is no @
            // The login's word is the server's (SOLAR-705 R4), the one its plants' reason is made
            // from. A login with no plant on is never read, so only a refusal is news there
            // (SOLAR-285, SOLAR-483).
            const read = !noPlan && plants.some(p => stateOf(p.plant_id)?.read_now);
            const word = acc.word === 'needs_reconnect' || read ? loginWord(acc.word, brandOf(plants)) : null;
            // a stopped login: "Disconnected · Reconnect", the link opening its form
            const fix = !ok && !shared;
            const line = word || (fix ? loginWord('needs_reconnect', brandOf(plants)) : null);
            return (
              <div key={acc.account_id} className={'sset login-grp pl-card' + (leaving === acc.account_id ? ' leaving' : '')}>
                <div className="pl-head">
                  {/* a narrow card breaks a long email after the @, not mid-word */}
                  <span className="pl-who"><Icon id="account" /><span>{at ? <>{who.slice(0, at)}<wbr />{who.slice(at)}</> : who}</span></span>
                  {line && <span className={'pl-line ' + line[1]}>
                    <Tip text={acc.last_ok_at ? 'Last reading ' + ago(acc) : null}>{line[0]}</Tip>
                    {fix && <> · <button type="button" className="pl-link" aria-label={'Reconnect ' + who} onClick={() => setMode(acc.account_id)}>Reconnect</button></>}
                    {acc.word === 'reconnected' && ' · First reading in about a minute'}
                  </span>}
                  <LoginMenu email={who} busy={busy === acc.account_id} removeLabel={shared ? 'Remove plants' : undefined}
                    onPassword={ok && !shared ? () => setMode(acc.account_id) : null}
                    onRemove={() => setConfirming(acc.account_id)} />
                </div>
                {mode === acc.account_id && (
                  <LinkDialog title={ok ? 'Change SunSynk password' : 'Reconnect'} relink changing={ok}
                    initialUsername={acc.username} onLinked={changed} onCancel={() => { setMode(null); reconnectDone(); }} />
                )}
                {confirming === acc.account_id && (
                  <ConfirmCard modal
                    title={<>Remove <b>{who}</b>?</>}
                    action={shared ? 'Remove plants' : 'Remove login'} onConfirm={() => remove(acc)} onCancel={() => setConfirming(null)}>
                    {removeText(acc)}{removeList(acc)}
                  </ConfirmCard>
                )}
                {plants.length ? plants.map(p => plantRow(p, shared, ok, word && LOGIN_REASON[acc.word]?.[0])) : <div className="login-plant conn-meta">No plant shared with this login.</div>}
              </div>
            );
          })}
        </>
      )}
    </SettingsSection>
  );
}

// Per-plant numbers live in plant_config and are the user's to edit. Timezone and
// currency arrive from SunSynk at link time; the rest are theirs. The roof is not asked
// for: the planned best-day line (BEST_DAY_CURVE.md) would learn from the plant's readings.
// One form, three sections, one floating save bar. The fields are First steps' own
// (StepField, SumBox in app.jsx, SOLAR-170), so a value is entered the same way in both.
// SOLAR-884: Settings' export rows (wording drafts, to control)
const EXPORT_RATE = { title: 'Export rate', how: 'What you’re paid per unit.' };
const SHOW_EXPORT = { title: 'Show export', how: 'Adds Exported and Earned to Live.' };
// Plant settings in four groups, titled as the data pages' cards (SOLAR-943); the first keeps the
// id the deep links (system, steps, tariff…) scroll to. Battery and panels name their total.
const PLANT_SECS = [['system', 'Money'], ['system-grid', 'Grid'], ['system-battery', 'Battery'], ['system-panels', 'Solar panels']];
const sumTitle = (title, kind, now) => <>{title}<span aria-live="polite">{now?.value > 0
  && <> · <span className={'sec-sum ' + kind}>{stepFix(now.value)} {STEP_SUMS[kind].unit}</span></>}</span></>;
function PlantGroups({ sums, children }) {
  return PLANT_SECS.map(([id, title], i) => (
    <SettingsSection key={id} id={id} title={i === 2 ? sumTitle(title, 'size', sums?.[0]) : i === 3 ? sumTitle(title, 'panels', sums?.[1]) : title}>
      {children[i]}
    </SettingsSection>
  ));
}
function PlantSections({ me, plantId, onSaved, onDirty, switchBlocked }) {
  const { useState, useEffect } = React;
  const plant = (me?.plants || []).find(p => p.id === plantId) || (me?.plants || [])[0];
  const cfg = plant?.config || {};
  // Battery and panels open on By size when rows are saved (battery_groups, panel_groups),
  // else on Total.
  const fromCfg = (c) => {
    const t = cfgFields(c);
    // SOLAR-884: the export rate opens empty at R0; the overview's Exported switch as saved
    return { rate: t.rate, expRate: c?.tariff_export > 0 ? String(c.tariff_export) : '', showExp: !!c?.show_export,
      grid: (c || {}).usesGrid !== false, res: t.reserve, bMode: t.bGroups ? 'rows' : 'total', bTot: t.size, bRows: rowsFrom(t.bGroups, 'kwh'),
      pMode: t.groups || !t.panels ? 'rows' : 'total', pTot: t.panels, pRows: rowsFrom(t.groups) };
  };
  const [f, setF] = useState(() => fromCfg(cfg));
  const [busy, setBusy] = useState(false);
  const [tried, setTried] = useState(false);   // Save pressed with a box still wrong: its line shows
  // Another plant, or its saved values changed: the boxes take them in this render, not in an
  // effect after it, which drew one frame of the old boxes as unsaved changes and flashed the save bar.
  const shownCfg = (plant?.id ?? '') + JSON.stringify(plant?.config || {});
  const [loaded, setLoaded] = useState(shownCfg);
  if (loaded !== shownCfg) { setLoaded(shownCfg); setF(fromCfg(plant?.config)); setTried(false); }
  const set = (k) => (v) => setF(x => ({ ...x, [k]: v }));
  const n = stepNum;
  const batt = sumOf('size', f.bMode, f.bTot, f.bRows);
  const pan = sumOf('panels', f.pMode, f.pTot, f.pRows);
  // An empty rate is 0 (savings show as zero). A stored reserve outside 0..50, left alone, is kept.
  const rateOk = f.rate === '' || n(f.rate) >= 0;
  const expRateOk = f.expRate === '' || n(f.expRate) >= 0;
  // An empty reserve keeps what is stored (the 20 stand-in, until the owner sets one).
  const resOk = f.res === '' || wholeNum(f.res, 0, 50) || n(f.res) === (cfg.battery_reserve_pct ?? 20);
  // What Save sends: the way on screen for battery and panels, empty meaning none
  /** @type {Record<string, any>} */
  const patch = {
    tariff_import: f.rate === '' ? 0 : n(f.rate),
    tariff_export: f.expRate === '' ? 0 : n(f.expRate),
    show_export: f.showExp,
    battery_reserve_pct: f.res === '' ? (cfg.battery_reserve_pct ?? 20) : n(f.res),
    ...sumPatch('size', batt, f.bMode),
    ...sumPatch('panels', pan, f.pMode),
    // only a change is the owner's answer; untouched, the 24 h rule keeps deciding (G3)
    ...(f.grid !== (cfg.usesGrid !== false) ? { has_grid: f.grid } : {}),
  };
  const bad = { rate: !rateOk, expRate: !expRateOk, res: !resOk, batt: !batt.ok, pan: !pan.ok };
  // Numbers are compared as numbers, not as typed: 12.60 over a stored 12.6 is not a change.
  // Switching Total and By size alone is not a change unless what would be saved differs.
  const groupsOf = (g) => JSON.stringify(Array.isArray(g) && g.length ? g.map(x => ({ count: Number(x.count), each: Number(x.watts ?? x.kwh) })) : null);
  const battMoved = patch.battery_kwh !== (cfg.battery_kwh ?? null) || groupsOf(patch.battery_groups) !== groupsOf(cfg.battery_groups);
  const dirty = Object.values(bad).some(Boolean) || 'has_grid' in patch
    || patch.tariff_import !== (cfg.tariff_import ?? 0) || battMoved
    || patch.tariff_export !== (cfg.tariff_export ?? 0) || patch.show_export !== !!cfg.show_export
    || patch.battery_reserve_pct !== (cfg.battery_reserve_pct ?? 20) || patch.system_kwp !== (cfg.system_kwp ?? null)
    || groupsOf(patch.panel_groups) !== groupsOf(cfg.panel_groups);
  // App holds the plant still while there are unsaved changes; a switch asked for meanwhile
  // says so in the save bar until the changes are saved or discarded.
  useEffect(() => { onDirty && onDirty(dirty); }, [dirty]);
  useEffect(() => () => onDirty && onDirty(false), []);
  const [blocked, setBlocked] = useState(false);
  useEffect(() => { if (switchBlocked && dirty) setBlocked(true); }, [switchBlocked]);
  useEffect(() => { if (!dirty) setBlocked(false); }, [dirty]);

  // South Africa only, for now: no currency or timezone to set. Those columns keep what
  // SunSynk reported at link time and are never sent from here.
  const save = async () => {
    if (!plant) return;
    // A box still wrong: Save stays pressable (the bar is shared) and instead shows each
    // wrong box's line and puts focus on the first
    if (Object.values(bad).some(Boolean)) {
      setTried(true);
      setTimeout(() => document.querySelector('.settings-page .fs-in.bad input, .settings-page .sset-err')?.closest('.sset-row')?.querySelector('input')?.focus());
      return;
    }
    // The toast names what changed, read before the reload replaces cfg
    const num = (x) => String(+x.toFixed(2));
    const said = [];
    if (patch.tariff_import !== (cfg.tariff_import ?? 0)) said.push('rate ' + moneySymbol() + patch.tariff_import.toFixed(2) + ' a unit');
    if (patch.tariff_export !== (cfg.tariff_export ?? 0)) said.push('export rate ' + moneySymbol() + patch.tariff_export.toFixed(2) + ' a unit');
    if (patch.show_export !== !!cfg.show_export) said.push(patch.show_export ? 'export shown' : 'export hidden');
    if ('has_grid' in patch) said.push(patch.has_grid ? 'uses the grid' : 'no grid');
    if (patch.battery_reserve_pct !== (cfg.battery_reserve_pct ?? 20)) said.push('reserve ' + patch.battery_reserve_pct + '%');
    if (battMoved) said.push(patch.battery_kwh == null ? 'no battery size' : 'battery ' + num(patch.battery_kwh) + ' kWh');
    if (patch.system_kwp !== (cfg.system_kwp ?? null) || groupsOf(patch.panel_groups) !== groupsOf(cfg.panel_groups))
      said.push(patch.system_kwp == null ? 'no panel size' : 'panels ' + num(patch.system_kwp) + ' kW');
    setBusy(true);
    // Failed: the bar keeps the edits, the red toast says so
    // A reserve set here is confirmed for First steps too (SOLAR-247)
    const send = patch.battery_reserve_pct !== (cfg.battery_reserve_pct ?? 20) ? { ...patch, battery_reserve_confirmed: true } : patch;
    try { await savePlantConfig(plant.id, send); }
    catch (e) { toast('Couldn’t save. Try again.', { error: true }); setBusy(false); return; }
    setTried(false);
    // Saving… holds until the reload closes the bar, so the toast takes its place
    await Promise.resolve(onSaved && onSaved()).catch(() => {});
    toast(said.length ? 'Saved: ' + said.join(', ') + '.' : 'Saved.');
    setBusy(false);
  };

  // The plant list is still on its way: the section with its words, and a shimmer in
  // each box's place at its size, so nothing moves when the values land (SOLAR-221).
  if (!me) {
    const row = (label, meta, sum) => (
      <SettingRow className="sset-row" label={label} note={meta} actionClass={sum ? 'sset-sum' : 'conn-actions sset-one'}
        action={sum
          ? <div className="fs-sum">
              {/* the Total / By size switch is words only, so it draws for real, locked */}
              <div className="fs-sumhead"><Segmented size="sm" label="How to enter it" value="total" onChange={() => {}} options={SUM_MODES} disabled /><b className="fs-val mono">{NBSP}</b></div>
              <Skeleton className="fs-in" w="" h={41} r={9} />
            </div>
          : <Skeleton className="fs-in" w="" h={41} r={9} />} />
    );
    return (
      <PlantGroups>
        {[<>{row(STEPS.rate.title, STEPS.rate.how)}{row(EXPORT_RATE.title, EXPORT_RATE.how)}
          <SettingRow className="sset-row" label={SHOW_EXPORT.title} note={SHOW_EXPORT.how} actionClass="conn-actions sset-one" action={<Switch loading />} /></>,
        row('Connected', STEPS.grid.how),
        <>{row('Size', STEPS.size.how, true)}{row('Reserve', STEPS.reserve.how)}</>,
        row('Size', STEPS.panels.how, true)]}
      </PlantGroups>
    );
  }
  if (!plant) return <SettingsSection id="system" title="Your system"><div className="field-note">No plant connected yet.</div></SettingsSection>;
  const sym = moneySymbol ? moneySymbol() : (cfg.currency || '');
  const err = (on, text) => on && tried ? <p className="sset-err" role="alert">{text}</p> : null;
  return (
    <>
      {/* First steps' order (SOLAR-250), in four groups (SOLAR-943) */}
      <PlantGroups sums={[batt, pan]}>{[<>
        {/* A unit is a kWh: it is what a South African bill calls one, so the rate is per unit */}
        <SettingRow className="sset-row" label={STEPS.rate.title} note={STEPS.rate.how} actionClass="conn-actions sset-one"
          action={<>
            <StepField value={f.rate} onChange={set('rate')} label="Electricity rate" pre={sym} unit="/unit" inputMode="decimal" ph={STEPS.rate.ph} invalid={tried && bad.rate} />
            {err(bad.rate, 'Enter a price, like 3.40.')}
          </>} />
        {/* SOLAR-884: export as a feature; not in Finish setup */}
        <SettingRow className="sset-row" label={EXPORT_RATE.title} note={EXPORT_RATE.how} actionClass="conn-actions sset-one"
          action={<>
            <StepField value={f.expRate} onChange={set('expRate')} label={EXPORT_RATE.title} pre={sym} unit="/unit" inputMode="decimal" ph={STEPS.rate.ph} invalid={tried && bad.expRate} />
            {err(bad.expRate, 'Enter a price, like 3.40.')}
          </>} />
        <SettingRow className="sset-row" label={SHOW_EXPORT.title} note={SHOW_EXPORT.how} actionClass="conn-actions sset-one"
          action={<Switch on={f.showExp} onChange={set('showExp')} label={SHOW_EXPORT.title} />} /></>,
        <SettingRow className="sset-row" label="Connected" note={STEPS.grid.how} actionClass="conn-actions sset-one"
          action={<Segmented size="sm" label={STEPS.grid.title} value={f.grid} onChange={set('grid')} options={YES_NO} />} />,
        <><SettingRow className="sset-row" label="Size" note={STEPS.size.how} actionClass="sset-sum"
          action={<>
            <SumBox kind="size" mode={f.bMode} onMode={set('bMode')} tot={f.bTot} onTot={set('bTot')} rows={f.bRows} onRows={set('bRows')} label="Battery size" />
            {err(bad.batt, f.bMode === 'total' ? 'Enter more than 0 kWh.' : 'Enter whole batteries and the kWh of one.')}
          </>} />
        <SettingRow className="sset-row" label="Reserve" note={STEPS.reserve.how} actionClass="conn-actions sset-one"
          action={<>
            <StepField value={f.res} onChange={set('res')} label="Reserve" unit="%" inputMode="numeric" ph={STEPS.reserve.ph} invalid={tried && bad.res} />
            {err(bad.res, 'Enter 0 to 50.')}
          </>} /></>,
        <SettingRow className="sset-row" label="Size" note={STEPS.panels.how} actionClass="sset-sum"
          action={<>
            <SumBox kind="panels" mode={f.pMode} onMode={set('pMode')} tot={f.pTot} onTot={set('pTot')} rows={f.pRows} onRows={set('pRows')} label="Solar panels" />
            {err(bad.pan, f.pMode === 'total' ? 'Enter more than 0 kW.' : 'Enter whole panels and 50 to 1000 W each.')}
          </>} />]}
      </PlantGroups>

      {dirty && (
        <div className="save-bar dirty" role="status">
          <span className="save-text">{blocked ? 'Save or discard before switching plant.' : 'Unsaved changes'}</span>
          <button type="button" className="ghost-btn" onClick={() => { setF(fromCfg(cfg)); setTried(false); }} disabled={busy}>Discard</button>
          <BusyButton className="save-btn" onClick={save} busy={busy} busyText="Saving…">Save</BusyButton>
        </div>
      )}
    </>
  );
}

// Change password (SOLAR-155), for a user with an email login; Google-only users have no
// password, so the section doesn't show. The current password is checked by signing in
// with it, which also gives the fresh session Supabase wants before a password change.
// Saving signs out every other device, so whoever had the old password is out.
// "Reset password" in the password-changed email (?reset=1) arrives with it already open.
function PasswordRow({ email }) {
  const { useState, useEffect } = React;
  // Account mounts again once the plant list arrives, so the ask is only peeked here and
  // cleared when the form closes.
  const [open, setOpen] = useState(() => resetAsked());
  const [cur, setCur] = useState('');
  const [pw, setPw] = useState('');
  const [pw2, setPw2] = useState('');
  const { bad, setBad, flag, edited } = useFieldErrors();
  const [busy, setBusy] = useState(false);
  const bot = React.useRef(null);
  useEffect(() => { if (open) document.getElementById('pw-current')?.focus(); }, [open]);

  const close = () => { takeResetAsk(); setOpen(false); setCur(''); setPw(''); setPw2(''); setBad({}); };
  const check = () => {
    const out = {};
    if (!cur) out['pw-current'] = 'Enter your password';
    // Matches the minimum set in Supabase (Auth → Email) and supabase/config.toml.
    if (!pw) out['pw-new'] = 'Choose a password';
    else if (pw.length < 8) out['pw-new'] = 'Use at least 8 characters';
    // No "same as current" check here: matching boxes don't mean the current one is
    // right. Supabase answers in order: wrong current password, then same_password.
    if (!pw2) out['pw-confirm'] = 'Confirm your password';
    else if (pw !== pw2) out['pw-confirm'] = 'Passwords don’t match';
    return out;
  };

  const submit = async (e) => {
    e.preventDefault();
    const problems = check();
    if (Object.keys(problems).length) return flag(problems);
    setBusy(true); setBad({});
    try {
      const { error: wrong } = await sb.auth.signInWithPassword({ email, password: cur, options: { captchaToken: await bot.current?.() } });
      if (wrong?.code === 'invalid_credentials') return flag({ 'pw-current': 'Wrong password' });
      if (wrong) throw wrong;
      const { error } = await sb.auth.updateUser({ password: pw });
      if (error) throw error;
      window.track('password_change_done');
      const { error: others } = await sb.auth.signOut({ scope: 'others' }).catch(ex => ({ error: ex }));
      close();
      toast(others ? 'Password changed. Other devices are still signed in.' : 'Password changed. Other devices signed out.');
    } catch (ex) {
      const x = explainAuthError(ex);
      if (x.field) flag({ 'pw-new': x.text });
      else toast(x.text, { error: true });
    } finally {
      setBusy(false);
    }
  };

  const field = (id, text, value, set, autoComplete, hint, also = []) => (
    <div className={'field' + (id === 'pw-confirm' ? ' link-last' : '')}>
      <FieldLabel id={id} label={text} error={bad[id]} hint={hint} />
      <PasswordInput id={id} className="input" autoComplete={autoComplete} value={value}
                            onChange={(v) => { set(v); edited(id, ...also); }} aria={invalidProps(id, bad[id])} />
    </div>
  );
  return (
      <SettingRow id="settings-password" label="Change password" note="Signs out your other devices."
        action={<button type="button" className="ghost-btn" onClick={() => setOpen(true)}>Change</button>}>
        {open && (
          <Dialog keep busy={busy} label="Change password" onClose={close}>
          <div className="confirm-title">Change password</div>
          <div className="confirm-text">Signs out your other devices.</div>
          <form className="conn-form link-form" onSubmit={submit} noValidate aria-busy={busy}>
            {/* The email, unseen, so a password manager knows which login to update. */}
            <input type="email" autoComplete="username" value={email || ''} readOnly hidden />
            {field('pw-current', 'Current password', cur, setCur, 'current-password')}
            {field('pw-new', 'New password', pw, setPw, 'new-password', '8+ characters', ['pw-confirm'])}
            {field('pw-confirm', 'Confirm password', pw2, setPw2, 'new-password')}
            {/* checking the current password is a sign-in, so it needs the bot check's token */}
            <BotCheck hold={bot} quiet />
            <div className="conn-form-actions">
              <button type="button" className="ghost-btn" onClick={close} disabled={busy}>Cancel</button>
              <BusyButton type="submit" className="save-btn" busy={busy} busyText="Saving…">Save password</BusyButton>
            </div>
          </form>
          </Dialog>
        )}
      </SettingRow>
  );
}

// One end of a range: a field-sized button reading "Fri 2 Oct" that opens the app's calendar.
function DayField({ id, value, todayStr, earliest, latest, bad, blank, onPick }) {
  const [open, setOpen, ref] = usePopover();
  const close = React.useCallback(() => setOpen(false), []);
  return (
    <div className="pick" ref={ref}>
      <button type="button" id={id} disabled={blank} className={'fs-in pick-btn' + (bad ? ' bad' : '')} aria-haspopup="dialog" aria-expanded={open}
              onClick={() => setOpen(o => !o)} {...invalidProps(id, bad, 'dl-err')}>
        <CalIcon /><span className="pick-val day-face" style={blank ? { visibility: 'hidden' } : undefined}>{dayText(value, { day: 'numeric', month: 'short', year: 'numeric' })}</span>
      </button>
      {open && <CalendarPop date={value} todayStr={todayStr} earliest={earliest} latest={latest} allDays onPick={onPick} onClose={close} />}
    </div>
  );
}

// A plant's readings for any range of days as one CSV (SOLAR-191). api_export
// builds the file; a year at most. Full history (paid) once plans exist: SOLAR-104.
// On Account, so it picks its own plant, starting on the one on screen; one plant, no picker.
function DownloadSection({ plants, plantId, ready }) {
  const { useState } = React;
  // The plant on screen until one is picked; it's still loading when a reload opens Account.
  const [picked, setPlant] = useState(null);
  const plant = plants.some(p => p.id === picked) ? picked : plants.some(p => p.id === plantId) ? plantId : plants[0].id;
  useNow(15000); // a plant not on screen has no midnight of its own here
  // the picked plant's day: another than the one on screen has its own zone (SOLAR-769)
  const tz = plants.find(p => p.id === plant).tz;
  const today = plant === plantId ? plantDayNow() : plantDateStr(tz, new Date(serverClock.now()));
  const known = ready && (plant === plantId ? dayKnown() : !!tz && serverClock.known());
  // one Dates list (SOLAR-950): a range back from today, or Custom with its From and To;
  // 12 months, not all history: a file holds a year at most (api_export)
  const [range, setRange] = useState('7');
  const [pickFrom, setFrom] = useState(null), [pickTo, setTo] = useState(null); // Custom: null is the last week
  const back = { 7: 6, 30: 29, 365: 364 }[range];
  const from = range === 'year' ? today.slice(0, 4) + '-01-01' : back != null ? shiftDate(today, -back) : pickFrom ?? shiftDate(pickTo ?? today, -6);
  const to = range === 'custom' ? pickTo ?? today : today;
  const [bad, setBad] = useState(null);
  const [busy, setBusy] = useState(false);
  const days = (a, b) => Math.round((+new Date(b) - +new Date(a)) / 86400000);

  const submit = async () => {
    if (!from || !to) return setBad('Pick both dates.');
    if (to < from) return setBad('Pick a To date after From.');
    if (days(from, to) > 365) return setBad('Pick a year or less.');
    setBad(null); setBusy(true);
    try {
      const { data, error } = await sb.rpc('api_export', { p_from: from, p_to: to, p_plant: plant });
      if (error) throw error;
      if (!data || data.indexOf('\n') === data.length - 1) { toast('No readings for those days.', { error: true }); return; }
      const a = document.createElement('a');
      a.href = URL.createObjectURL(new Blob([data], { type: 'text/csv' }));
      a.download = `prince-solar-${from}-to-${to}.csv`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
      // no resolution: which rows are minutes is the server's, not a guess from the dates (SOLAR-794)
      window.track('data_download_done', { days: days(from, to) + 1, range });
    } catch (ex) {
      toast('Couldn’t download. Try again.', { error: true });
    } finally {
      setBusy(false);
    }
  };

  // Plant and Dates side by side, Custom's From and To under them, side by side on a phone too; Download
  // bottom right. The two calendars keep the range in order and a year at most; a day with no readings is still a fine end.
  const field = (id, text, value, set, earliest, latest) => (
    <div className="dl-field">
      <label htmlFor={id} className="conn-meta">{text}</label>
      <DayField id={id} value={value} todayStr={today} earliest={earliest} latest={latest} bad={bad} blank={!known}
                onPick={(k) => { set(k); setBad(null); }} />
    </div>
  );
  const yearTo = shiftDate(from, 365);
  return (
    <SettingsSection id="download" title="Your data" note="A CSV file of your plant's readings.">
      <div className="dl-row">
        {plants.length > 1 && (
          <div className="dl-field">
            <label htmlFor="dl-plant" className="conn-meta">Plant</label>
            {/* which plant is on screen comes with api_me: until then the picker shimmers */}
            {!ready ? <Skeleton className="fs-in" w="" h={41} r={9} />
              : <PickMenu id="dl-plant" label="Plants" value={plant} onPick={setPlant}
                          options={plants.map(p => ({ value: p.id, label: plantLabel(p) }))} />}
          </div>
        )}
        <div className={'dl-field' + (plants.length > 1 ? '' : ' dl-plant')}>
          <label htmlFor="dl-range" className="conn-meta">Dates</label>
          <PickMenu id="dl-range" label="Dates" value={range} onPick={(v) => { setRange(v); setBad(null); }}
                    options={[['7', 'Last 7 days'], ['30', 'Last 30 days'], ['year', 'This year'], ['365', 'Last 12 months'], ['custom', 'Custom']].map(([value, label]) => ({ value, label }))} />
        </div>
        {range === 'custom' && (
          <div className="dl-pair">
            {field('dl-from', 'From', from, setFrom, shiftDate(to, -365), to)}
            {field('dl-to', 'To', to, setTo, from, yearTo < today ? yearTo : today)}
          </div>
        )}
      </div>
      {bad && <p className="sset-err" id="dl-err" role="alert">{bad}</p>}
      <div className="conn-form-actions">
        {/* api_me hasn't answered yet, so the plants it may read aren't known: the button's place shimmers */}
        {!known ? <Skeleton className="skel-btn" w={152} h="" r={9} style={{ flex: 'none' }} />
          : <BusyButton className="save-btn" onClick={submit} busy={busy} busyText="Preparing…">Download</BusyButton>}
      </div>
    </SettingsSection>
  );
}

// Delete account is off while a paid plan runs, a payment failed or one is going through: cancel
// or pay on Billing first (SOLAR-250; the server refuses too, 0130, 0297). A plan already cancelled doesn't block it.
/** @type {[RegExp, string, string?][]} */
const DELETE_REFUSED = [
  [/owed/, 'Pay the overdue payment in Billing first.'],
  [/payment is open|payment is in progress/, 'A payment is still going through. Try again tomorrow.'],
  [/cancel your plan|plan is running/, 'Cancel your plan first.', 'cancel'],
  [/dispute is open/, 'A payment is still going through. Try again tomorrow.'],
];
// A refused delete: what we showed was stale, so read the account again. Still blocked: the
// fresh reason (the pop-up shows it, deleteBlocked); else the refusal's own words.
const deleteRefusal = async (msg) => {
  // a read already on its way may have started before the refusal: let it land, then read again
  const pending = accountLoading();
  if (pending) await pending.catch(() => null);
  const fresh = await reloadAccount().catch(() => null);
  if (fresh && AT.deleteBlocked(fresh)) return { blocked: true };
  const why = DELETE_REFUSED.find(([re]) => re.test(msg || ''));
  return { text: why ? why[1] : 'Couldn’t delete the account. Try again.', cancel: why?.[2] === 'cancel' };
};
export { deleteRefusal };
function DeleteAccountRow({ email, acct, onBilling }) {
  const { useState } = React;
  // the server says when an account may go (account_state may_delete): nothing running, nothing owed;
  // why not, and where to go, from the catalog
  const why = acct ? AT.deleteBlocked(acct) : null;
  const blocked = !!why;
  const [busy, setBusy] = useState(false);
  const [confirming, setConfirming] = useState(false);
  // The word to type before the red button deletes (SOLAR-517). Focus starts in its field:
  // the next thing to do, and Enter there with nothing typed deletes nothing.
  const [word, setWord] = useState('');
  const { bad, setBad, flag, edited } = useFieldErrors();
  const asking = confirming && !blocked;
  // After the pop-up's own timer, which takes focus back from whatever a mouse opened it onto.
  React.useEffect(() => {
    if (!asking) return;
    const t = setTimeout(() => document.getElementById('del-word')?.focus({ preventScroll: true }));
    return () => clearTimeout(t);
  }, [asking]);
  const close = () => { setConfirming(false); setWord(''); setBad({}); };
  const del = async () => {
    if (word.trim().toUpperCase() !== 'DELETE') return flag({ 'del-word': 'Doesn’t match' });
    close();
    setBusy(true);
    // The account is gone; signing out here is what moves the screen to sign-in, once.
    // No reload after it: that blanked the page and drew sign-in again (SOLAR-98).
    try { await deleteAccount(); await signOutHere(); toast('Account deleted.'); }
    catch (e) {
      const r = await deleteRefusal(e?.message);
      setBusy(false);
      // still blocked on the fresh state: the pop-up says why and where to go
      if (r.blocked) return setConfirming(true);
      // a running plan links to where it is cancelled (SOLAR-361)
      const toCancel = r.cancel && { label: 'Go to Billing', onClick: () => onBilling('cancel') };
      toast(r.text, { error: true, ...(toCancel && { action: toCancel }) });
    }
  };
  // its own last section (SOLAR-950). Blocked: why, up front, with where to go, or nothing to
  // press while only waiting; no Delete to find out (was a pop-up on Delete, SOLAR-292)
  const go = why?.action && <button type="button" className="ghost-btn" onClick={() => onBilling(why.to === 'cancel' ? 'cancel' : undefined)}>{why.action}</button>;
  return (
    <SettingsSection id="delete" title="Delete account">
    <SettingRow label={blocked ? why.title : 'Deletes your logins, settings and history for plants only you use.'}
      note={blocked ? why.text : 'This can’t be undone.'}
      action={blocked ? go : <BusyButton className="danger-btn" onClick={() => setConfirming(c => !c)} busy={busy} busyText="Deleting…" disabled={confirming}>Delete</BusyButton>}>
      {/* a refused delete that is still blocked on a fresh read: why, in a pop-up (SOLAR-274) */}
      {blocked && confirming && (
        <ConfirmCard modal danger={false} label={why.title} title={why.title} text={why.text}
          cancelLabel="Close" action={why.action}
          onConfirm={() => onBilling(why.to === 'cancel' ? 'cancel' : undefined)}
          onCancel={() => setConfirming(false)} />
      )}
      {!blocked && confirming && (
        <ConfirmCard modal title={<>Delete <b>{email || 'this account'}</b>?</>} text="Shared plants keep their history."
          action="Delete account" onConfirm={del} onCancel={close}>
          <div className="conn-form link-form">
            <div className="field link-last">
              <FieldLabel id="del-word" label="Type DELETE to confirm" error={bad['del-word']} />
              <input id="del-word" className="input" type="text" autoComplete="off" autoCapitalize="characters" autoCorrect="off" spellCheck={false}
                     value={word} onChange={(e) => { setWord(e.target.value); edited('del-word'); }}
                     onKeyDown={(e) => { if (e.key === 'Enter') del(); }} {...invalidProps('del-word', bad['del-word'])} />
            </div>
          </div>
        </ConfirmCard>
      )}
    </SettingRow>
    </SettingsSection>
  );
}

// Settings: the plant on screen.
// The First steps card once hidden (SOLAR-170): here only while it has steps left.
function FirstStepsSection({ me, plantId, onSaved }) {
  const [busy, setBusy] = React.useState(false);
  const fs = firstSteps(me, plantId);
  if (!fs || !fs.mine.hidden || !fs.left.length) return null;
  // Done, the card is back on screen; failed, the red toast says so
  const show = () => {
    setBusy(true);
    saveFirstSteps(me, plantId, { hidden: false }).then(() => { window.track('first_steps_shown_done'); return onSaved(); })
      .catch(() => toast('Couldn’t show First steps. Try again.', { error: true })).finally(() => setBusy(false));
  };
  return (
    <SettingsSection id="steps" title="First steps">
      <SettingRow className="sset-row" label="Finish setup" note={fs.left.length === 1 ? '1 step left.' : fs.left.length + ' steps left.'}
        action={<button type="button" className="ghost-btn" onClick={show} disabled={busy}>Show</button>} />
    </SettingsSection>
  );
}

// Notifications (SOLAR-402, rebuilt in SOLAR-952): one switch per alert or report. It goes to
// every way that carries it: email always, a pop-up where pop-ups are on (pop-ups carry alerts
// only). A new way (a phone app, WhatsApp) is one more entry in NOTIF_CHANNELS: the kinds it
// carries, its fetch and save. The switches only stop sending: every alert stays under the bell
// (api_alerts). A tap saves at once and flips back if a save fails. "Reconnect needed" and
// account and billing emails have no switch. The footer of every report and alert email opens
// this (section=notifications).
const NOTIF_CHANNELS = [
  { id: 'email', kinds: EMAIL_KINDS, fetch: fetchEmailPrefs, save: saveEmailPref },
  // push_prefs are the account's: they apply on every device with pop-ups on
  { id: 'push', kinds: PUSH_KINDS, fetch: fetchPushPrefs, save: savePushPref },
];
// brand: the brands of the user's plants, as their answers name them (SOLAR-731)
const notifAlerts = (brand) => [
  ['grid', 'Grid', 'Goes off or comes back'],
  ['battery', 'Battery', 'Too hot or charging unevenly'],
  ['panels', 'Panels', 'A string stops'],
  ['readings', 'No readings', 'For an hour'],
  ['brand', brand, brand.includes(' and ') ? 'An online service is down' : 'Its online service is down']];
const NOTIF_REPORTS = [['weekly', 'Weekly'], ['monthly', 'Monthly'], ['yearly', 'Yearly']];
// reminders: every email that offers a plan, the one its Unsubscribe link turns off (SOLAR-569)
const NOTIF_US = [['reminders', 'Offers and reminders']];
// Low battery (SOLAR-862): a level per plant, in plant_config (battery_alert_pct, null: off). Its own
// row; the level is its on/off, the Battery switch doesn't silence it (SOLAR-957, 0452). Steps of 5.
const LOW_OPTS = [{ value: 'off', label: 'Off' }, ...Array.from({ length: 17 }, (_, i) => 10 + i * 5).map(v => ({ value: v, label: 'Below ' + v + '%' }))];
function NotificationsSection({ userId, me, onPlantSaved }) {
  const { useState, useEffect } = React;
  // "<brand> is down": each brand of the user's plants once, from their answers; none read yet: "Inverter cloud"
  const ds = usePlantStore();
  useEffect(() => { requestStates(); }, []);
  const brands = [...new Set([ds.snap?.state?.brand, ...Object.values(ds.states || {}).map(x => x?.state?.brand)].filter(Boolean))];
  const alerts = notifAlerts(brands.length ? brands.join(' and ') : 'Inverter cloud');
  // each channel's switches, by channel id; missing while on its way
  const [prefs, setPrefs] = useState({});
  const [failed, setFailed] = useState(false);
  // per channel and kind (and per plant for low battery): saves go one after another, so they
  // land in the order tapped; the last value saved; the number of the latest tap
  const queue = React.useRef({});
  const inTurn = (key, fn) => (queue.current[key] = (queue.current[key] || Promise.resolve()).catch(() => {}).then(fn));
  const saved = React.useRef({});
  const tries = React.useRef({});
  // Pop-ups on this browser (SOLAR-244)
  const [push, setPush] = useState(null); // on | off | blocked | ios | none | asking | stopping
  // a retry starts clean; answers to an older load are dropped
  const loads = React.useRef(0);
  const load = () => {
    const n = ++loads.current;
    setFailed(false);
    setPrefs({});
    saved.current = {};
    NOTIF_CHANNELS.forEach(ch => ch.fetch(userId).then(p => { if (loads.current === n) setPrefs(s => ({ ...s, [ch.id]: p })); })
      .catch(() => { if (loads.current === n) setFailed(true); }));
  };
  useEffect(() => { if (userId) load(); }, [userId]);
  useEffect(() => { pushState().then(setPush).catch(() => setPush('off')); }, []);
  const carriers = (kind) => NOTIF_CHANNELS.filter(ch => ch.kinds.includes(kind));
  // a row is ready once every way that carries it has loaded (Reports don't wait for pop-ups)
  const ready = (kind) => carriers(kind).every(ch => prefs[ch.id]);
  // on while any way that carries it is on; a tap sets them all. A save that works shows nothing
  // more than the switch; one that fails, if it was the latest tap, puts that way back to its
  // last saved value and names it in the red toast (SOLAR-166).
  const isOn = (kind) => carriers(kind).some(ch => prefs[ch.id]?.[kind]);
  const flip = (kind, on, name) => carriers(kind).forEach((ch) => {
    const key = ch.id + ':' + kind;
    const set = (v) => setPrefs(s => ({ ...s, [ch.id]: { ...s[ch.id], [kind]: v } }));
    if (!(key in saved.current)) saved.current[key] = !!prefs[ch.id][kind];
    const n = tries.current[key] = (tries.current[key] || 0) + 1;
    set(on);
    inTurn(key, () => ch.save(userId, kind, on)).then(() => { saved.current[key] = on; }, () => {
      if (tries.current[key] !== n) return;
      set(saved.current[key]);
      toast('Couldn’t save ' + name + '. Try again.', { error: true });
    });
  });
  // the pop-ups row keeps what it said while a Turn on or Turn off is under way
  const shown = React.useRef(null);
  if (push !== 'asking' && push !== 'stopping') shown.current = push;
  const state = shown.current;
  const togglePush = async () => {
    const was = push;
    setPush(was === 'on' ? 'stopping' : 'asking');
    try { setPush(await (was === 'on' ? pushTurnOff() : pushTurnOn())); }
    catch { setPush(was); toast('Couldn’t turn pop-ups ' + (was === 'on' ? 'off' : 'on') + '. Try again.', { error: true }); }
  };
  // Low battery: plants with a battery, not an admin's view of others'; the level as picked here
  // until me reloads with it
  const battPlants = (me?.plants || []).filter(p => !p.view && p.config?.has_battery !== false);
  const [low, setLow] = useState({});
  const lowOf = (p) => (p.id in low ? low[p.id] : p.config?.battery_alert_pct) ?? 'off';
  // the last pick per plant: an older save that fails late doesn't undo a newer pick
  // and a failure goes back to the last level saved, not to a pick that failed too
  const lowTry = React.useRef({});
  const lowSaved = React.useRef({});
  const pickLow = async (p, v) => {
    const n = (lowTry.current[p.id] || 0) + 1;
    lowTry.current[p.id] = n;
    setLow(s => ({ ...s, [p.id]: v }));
    try {
      await inTurn('low:' + p.id, () => savePlantConfig(p.id, { battery_alert_pct: v === 'off' ? null : v }));
      lowSaved.current[p.id] = v;
      window.track('battery_alert_level_done', { on: v !== 'off', level: v === 'off' ? null : v });
      onPlantSaved && onPlantSaved();
    } catch {
      if (lowTry.current[p.id] !== n) return;
      const back = p.id in lowSaved.current ? lowSaved.current[p.id] : (p.config?.battery_alert_pct ?? 'off');
      setLow(s => ({ ...s, [p.id]: back }));
      toast('Couldn’t save low battery for ' + plantLabel(p) + '. Try again.', { error: true });
    }
  };
  // r: [kind, label, hint?]
  const row = (r) => { const [kind, label, hint] = r; return (
    <SettingRow key={kind} label={label} note={hint}
      action={<Switch loading={!ready(kind)} on={isOn(kind)} label={label} onChange={(on) => flip(kind, on, label.toLowerCase())} />} />
  ); };
  // Low battery's own row (SOLAR-957): one plant, its level on that row; more, a row per plant
  // under it at the same left edge
  const pick = (p) => <PickMenu id={'low-' + p.id} label={'Low battery for ' + plantLabel(p)} value={lowOf(p)} options={LOW_OPTS}
                                       onPick={(v) => pickLow(p, v)} />;
  const oneBatt = battPlants.length === 1;
  const lowRows = battPlants.length > 0 && <React.Fragment key="low">
    <SettingRow className="notif-low" label="Low battery" note="When it drops below the level you pick" action={oneBatt && pick(battPlants[0])} />
    {!oneBatt && battPlants.map(p => <SettingRow key={p.id} className="notif-low notif-low-plant" label={plantLabel(p)} action={pick(p)} />)}
  </React.Fragment>;
  // Pop-ups on this browser (SOLAR-957): the first row of Alerts, a switch like the rest. Blocked or
  // an iPhone not yet on the Home Screen: one line saying what to do (the iPhone: no switch). A
  // browser that can't show them: no row.
  const popNote = state === 'blocked' ? 'Blocked by your browser. Allow notifications for this site, then turn on.'
    : state === 'ios' ? 'On iPhone, add this app to your Home Screen first: Share, then Add to Home Screen.'
    : 'Alerts show on this device too';
  const moving = push === 'asking' || push === 'stopping';
  const popRow = state !== 'none' && (
    <SettingRow key="popups" className="notif-pop" label="Pop-ups on this browser" note={state === null ? <SkelLine w={160} /> : popNote}
      action={state !== 'ios' && <Switch loading={state === null} label="Pop-ups on this browser" on={moving ? push === 'asking' : state === 'on'}
        disabled={moving} busy={moving} onChange={togglePush} />} />
  );
  return (
    <>
      <div className="page-head">
        <h1>Notifications</h1>
        <p>You can always find your alerts under the bell.</p>
      </div>
      {failed ? (
        <SettingsSection id="notifications" title="Alerts">
          {popRow}
          <SettingRow label="Couldn’t load your notification settings" action={<button type="button" className="ghost-btn" onClick={load}>Try again</button>} />
          {/* low battery's levels are the plants' own settings, not these switches: still there */}
          {lowRows}
        </SettingsSection>
      ) : (<>
        <SettingsSection id="notifications" title="Alerts" note="By email, and by pop-up when it’s on.">
          {popRow}
          {alerts.map(a => a[0] === 'battery' ? <React.Fragment key="battery">{row(a)}{lowRows}</React.Fragment> : row(a))}
        </SettingsSection>
        <SettingsSection id="reports" title="Reports" note="By email only.">
          {NOTIF_REPORTS.map(row)}
        </SettingsSection>
        <SettingsSection id="plan-emails" title="Plan emails">
          {NOTIF_US.map(row)}
        </SettingsSection>
      </>)}
    </>
  );
}

// ---------------------------------------------------------------- SETTINGS AREA
// One area, four pages, all the account's (SOLAR-250, split in SOLAR-513): Account (the
// person), Notifications, Plants (SunSynk logins and plants) and Billing (plan, card,
// invoices). The plant on screen has its own page in the list
// (PlantSettings). A side menu on a desktop. On a phone 'prefs' is that menu as a list you
// tap into, and each page has a back link to it; on a desktop 'prefs' shows Account. Adjust
// plan ('plans') opens over Billing, or over Plants when a plant's Collect opened it. The plan is read once here: Billing shows it,
// Account's Delete needs it.
// the note shows on the phone's list only, so the rows read as what each holds (SOLAR-411)
const SETTINGS_NAV = [['account', 'Account', 'Password, theme, your data'], ['notifications', 'Notifications', 'Emails and pop-ups'],
  ['plants', 'Plants', 'SunSynk logins, plants on or off'], ['billing', 'Billing', 'Plan, card, payment history']];
function SettingsArea({ page, onPage, me, plantId, onPlantConfigSaved, links, flash, onFlashed }) {
  const { useState, useEffect } = React;
  const [user, setUser] = useState(null);
  useEffect(() => { sb.auth.getSession().then(({ data }) => setUser(data?.session?.user || null)).catch(() => {}); }, []);
  // The account's state, shared with the rest of the app (useAccount, link.jsx).
  const acct = useAccount();
  // The page the plans pop-up opened over, and goes back to.
  const [planFrom, setPlanFrom] = useState('billing');
  // Back from a payment: billingReturn says how it went (checked before this page loaded its data).
  useEffect(() => { reloadAccount().then(a => billingReturn(a)).then(r => r === 'card' && reloadAccount()).catch(() => {}); }, []);
  // Every plant on the logins once (a plant can be on two).
  const live = (links?.accounts || []).filter(a => a.status !== 'disabled');
  const plants = [...new Map(live.flatMap(a => a.plants || []).map(p => [p.plant_id, p])).values()];
  // Account's Your data: the chosen plants, from the logins, which are here before api_me answers.
  // With no plan nothing is read, so none.
  const onPlants = acct?.state === 'ended' ? [] : plants.filter(p => !p.paused).map(p => ({ id: Number(p.plant_id), name: p.plant_name,
    tz: (me?.plants || []).find(m => m.id === Number(p.plant_id))?.config?.timezone || null }));
  // a payment the bank is still answering needs nothing from the owner: no dot. A dead login has
  // none either: the login's own row in Plants is red (SOLAR-899)
  const dot = { billing: (acct?.state === 'past_due' && acct.past_due_reason !== 'checking') || !!acct?.must_choose };
  const shown = page === 'prefs' ? 'account' : page === 'plans' ? planFrom : page;
  const plans = (from) => { setPlanFrom(from); onPage('plans'); };
  return (
    <SettingsFlash.Provider value={flash ? { id: flash, done: onFlashed } : null}>
      <div className={'set-area' + (page === 'prefs' ? ' set-list' : '')}>
        <PickAfterPay onDone={(r) => { links?.refresh?.(); onPlantConfigSaved && onPlantConfigSaved(r, true); }} />
        <nav className="set-nav" aria-label="Settings">
          <h1 className="set-nav-title">Settings</h1>
          <div className="set-nav-list">{SETTINGS_NAV.map(([id, label, note]) => (
            <button key={id} type="button" aria-current={shown === id ? 'page' : undefined} onClick={() => onPage(id)}>
              <span className="set-nav-text"><span>{label}</span><small className="set-nav-note">{note}</small></span>
              {dot[id] && <span className="dot" aria-label={AT.accountAlert(acct, false) || 'Choose plants'} />}
              <Icon id="next" className="set-chev" />
            </button>
          ))}</div>
        </nav>
        <div className="set-main">
          <button type="button" className="back-link set-back" onClick={() => onPage('prefs')}><Icon id="back" />Settings</button>
          {shown === 'account' && <AccountPage user={user} acct={acct} plants={onPlants} plantId={plantId} ready={!!me} onBilling={(section) => onPage('billing', section)} />}
          {shown === 'notifications' && <div className="settings-page"><NotificationsSection userId={user?.id} me={me} onPlantSaved={onPlantConfigSaved} /></div>}
          {shown === 'plants' && links && (
            <div className="settings-page">
              <SunSynkConnectionSection head onChanged={onPlantConfigSaved} links={links} acct={acct} />
            </div>
          )}
          {shown === 'billing' && <BillingPage acct={acct} onPlans={() => plans('billing')} />}
          {/* the plans pop-up opens over Billing or Plants, not as a page of its own (SOLAR-292) */}
          {page === 'plans' && <PlansDialog acct={acct} onClose={() => { onPage(planFrom); setPlanFrom('billing'); }} />}
        </div>
      </div>
    </SettingsFlash.Provider>
  );
}

// Account: the person. Email and sign-in method, emails, their plants' readings as a file,
// then the account's actions. ready: api_me has answered, so Your data knows its plants.
const HAD_PASSWORD = 'synsynk.hasPassword';
const hadPassword = () => { try { return localStorage.getItem(HAD_PASSWORD) !== '0'; } catch (e) { return true; } };
// Dark, Light or the device's (SOLAR-318). Kept on this device by theme.js, not the account.
function AppearanceSection() {
  const [theme, setTheme] = React.useState(window.getTheme());
  // another tab on this device changed it (theme.js fires ps-theme)
  React.useEffect(() => {
    const sync = () => setTheme(window.getTheme());
    window.addEventListener('ps-theme', sync);
    return () => window.removeEventListener('ps-theme', sync);
  }, []);
  const pick = (v) => { setTheme(v); window.setTheme(v); window.track('theme_changed', { theme: v }); };
  return (
    <SettingsSection id="appearance" title="Appearance">
      <SettingRow label="Theme" note="On this device."
        action={<Segmented size="sm" label="Theme" value={theme} onChange={pick}
          options={[{ value: 'device', label: 'Device' }, { value: 'light', label: 'Light' }, { value: 'dark', label: 'Dark' }]} />} />
    </SettingsSection>
  );
}

function AccountPage({ user, acct, plants, plantId, ready, onBilling }) {
  const email = user?.email || null;
  const providers = user?.app_metadata?.providers || [];
  React.useEffect(() => { if (user) try { localStorage.setItem(HAD_PASSWORD, providers.includes('email') ? '1' : '0'); } catch (e) {} }, [user]);
  const method = providers.includes('google') ? (providers.includes('email') ? 'Google or password' : 'Google') : 'password';
  return (
    <div className="settings-page">
      <div className="page-head">
        <h1>Account</h1>
        <p>{email ? <>{email}<span className="set-method"> · Signs in with {method}</span></> : <SkelLine w={260} />}</p>
      </div>
      <AppearanceSection />
      {plants.length > 0 && <DownloadSection plants={plants} plantId={plantId} ready={ready} />}
      <SettingsSection id="actions" title="Account actions">
        {email && providers.includes('email') && <PasswordRow email={email} />}
        {/* the session is still being read: the row a password account had last time, held */}
        {!user && hadPassword() && (
          <SettingRow hidden label="Change password" note="Signs out your other devices." action={<Skeleton className="skel-btn" w={152} h="" r={9} />} />
        )}
        <SettingRow label="Sign out" note="On this device." action={<SignOutButton className="ghost-btn" />} />
      </SettingsSection>
      <DeleteAccountRow email={email} acct={acct} onBilling={onBilling} />
      <div className="app-version mono">
        {window.APP_VERSION} · <a href="terms.html" target="_blank" rel="noopener">Terms</a> · <a href="privacy.html" target="_blank" rel="noopener">Privacy</a>
      </div>
    </div>
  );
}

// Billing: the money only. The plants and their logins have their own page (SOLAR-513).
function BillingPage({ acct, onPlans }) {
  return (
    <div className="settings-page">
      <div className="page-head"><h1>{AT.billing.title}</h1></div>
      <PlanSection acct={acct} onPlans={onPlans} />
      <CardSection acct={acct} />
      <BillsSection acct={acct} />
      <CancelSection acct={acct} />
    </div>
  );
}

// Plant settings: the plant on screen (picked in the header), a page in the list beside
// Equipment rather than in the account's Settings. Titled with the plant's name.
function PlantSettings({ me, plantId, onSaved, onDirty, switchBlocked, flash, onFlashed }) {
  const plant = (me?.plants || []).find(p => p.id === plantId);
  return (
    <SettingsFlash.Provider value={flash ? { id: flash, done: onFlashed } : null}>
      <div className="settings-page">
        {/* the header names the plant: no heading of its own (SOLAR-943) */}
        <div className="page-head"><p>Changes apply to everyone on this plant.</p></div>
        <PlantSections me={me} plantId={plantId} onSaved={onSaved} onDirty={onDirty} switchBlocked={switchBlocked} />
        <FirstStepsSection me={me} plantId={plantId} onSaved={onSaved} />
      </div>
    </SettingsFlash.Provider>
  );
}

// Welcome tour (SOLAR-963, Brynne 13 Dec, Astra's version): a welcome box, then a tip at each
// part of Live in page order. A stop whose part isn't on screen is left out (one plant: no
// plant menu; setup done or hidden: no setup stop). App opens it once per account, the first
// time Live has a reading after the first plant, or again from the account menu.
// onEnd(finished, stop): the stop it ended on, counted from 1; 0 = Not now.
const TOUR_STOPS = [
  { id: 'overview', sel: ['.overview-section'], title: 'Overview', text: 'Today’s totals. Tap Week or Month to compare.' },
  { id: 'flow', sel: ['.flow-card'], title: 'Power flow', text: 'Where your power comes from and goes, right now.' },
  { id: 'pages', sel: ['.phonebar', '.rail .nav > button'], title: 'Explore your system', text: 'Solar, Home and Grid show each part in detail.' },
  { id: 'plants', sel: ['.head button.plant-btn'], title: 'Your plants', text: 'Switch between your plants here.' },
  { id: 'setup', sel: ['.fs-phone .fs-card', '.fs-rail .fs-card', '.fs-rail .fs-mini'], title: 'Finish setup' },
];
// the box round every shown element of the first selector that has one
const tourRect = (sels) => {
  for (const sel of sels) {
    const rs = [...document.querySelectorAll(sel)].map(el => el.getBoundingClientRect()).filter(r => r.width > 0 && r.height > 0);
    if (!rs.length) continue;
    const top = Math.min(...rs.map(r => r.top)), left = Math.min(...rs.map(r => r.left));
    return { top, left, width: Math.max(...rs.map(r => r.right)) - left, height: Math.max(...rs.map(r => r.bottom)) - top };
  }
  return null;
};
function WelcomeTour({ plantName, hasBatt, onEnd }) {
  const [at, setAt] = React.useState(-1);   // -1: the welcome box
  const [stops, setStops] = React.useState([]);
  const [box, setBox] = React.useState(null);
  const ref = React.useRef(null);
  const tip = React.useRef(null);
  const next = React.useRef(null);
  const [tipH, setTipH] = React.useState(0);
  const stop = stops[at];
  const start = () => {
    const shown = TOUR_STOPS.filter(st => tourRect(st.sel));
    if (!shown.length) return onEnd(true, 0);
    setStops(shown); setAt(0);
  };
  React.useEffect(() => { if (at >= 0 && !ref.current?.open) ref.current?.showModal(); }, [at >= 0]);
  // Next/Done takes focus each stop, after showModal (autoFocus fires first and showModal moves it to Skip)
  React.useEffect(() => { if (at >= 0) next.current?.focus({ preventScroll: true }); }, [at]);
  // each stop: into view, then measured; again as the page scrolls or the window resizes
  React.useEffect(() => {
    if (!stop) return;
    const el = stop.sel.flatMap(sel => [...document.querySelectorAll(sel)]).find(e => e.getClientRects().length);   // the shown one
    const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
    const r0 = tourRect(stop.sel);
    if (el && r0 && (r0.top < 72 || r0.top + Math.min(r0.height, 240) > innerHeight - 72)) el.scrollIntoView({ block: r0.height > innerHeight * 0.6 ? 'start' : 'center', behavior: still ? 'auto' : 'smooth' });
    const measure = () => setBox(tourRect(stop.sel));
    measure();
    window.addEventListener('scroll', measure, true); window.addEventListener('resize', measure);
    const t = setTimeout(measure, 400);   // after a smooth scroll lands
    return () => { clearTimeout(t); window.removeEventListener('scroll', measure, true); window.removeEventListener('resize', measure); };
  }, [stop]);
  React.useLayoutEffect(() => { if (tip.current) setTipH(tip.current.offsetHeight); }, [stop, box]);
  if (at < 0) return (
    <Dialog label="Welcome to Prince Solar Hub" onClose={() => onEnd(false, 0)}>
      <div className="tour-art" aria-hidden="true">
        <svg className="tour-pic" viewBox="0 0 200 56"><circle cx="30" cy="28" r="11" className="tour-sun" />
          <path d="M46 28 H152" className="tour-line" /><path d="M160 22 L172 12 L184 22 V40 H160 Z" className="tour-home" /></svg>
      </div>
      <div className="confirm-title">Welcome to Prince Solar Hub</div>
      <div className="confirm-text">{plantName ? plantName + ' is connected. ' : ''}Take a quick look around?</div>
      <div className="conn-form-actions">
        <button type="button" className="ghost-btn" onClick={() => onEnd(false, 0)}>Not now</button>
        <button type="button" className="save-btn" onClick={start}>Show me around</button>
      </div>
    </Dialog>
  );
  const last = at === stops.length - 1;
  const text = stop.id === 'setup' ? (hasBatt ? 'Enter your electricity rate and battery size.' : 'Enter your electricity rate.') : stop.text;
  // the tip under the part where it fits, else over it, else (a part taller than the screen) at
  // the foot of the screen; a phone's tip spans the screen
  const pad = 8, gap = 12;
  const below = box && box.top + box.height + gap + tipH < innerHeight - pad;
  const above = box && box.top - gap - tipH > pad;
  const want = !box ? innerHeight / 2 : below ? box.top + box.height + gap : above ? box.top - gap - tipH : innerHeight - tipH - pad;
  const top = Math.max(pad, Math.min(want, innerHeight - tipH - pad));   // never off screen, mid-scroll too
  const left = !box || innerWidth < 600 ? pad : Math.min(Math.max(pad, box.left), Math.max(pad, innerWidth - 320 - pad));
  return (
    <dialog ref={ref} className="tour" aria-label={stop.title} onCancel={(e) => { e.preventDefault(); onEnd(false, at + 1); }}>
      {box && <div className="tour-hole" style={{ top: box.top - 4, left: box.left - 4, width: box.width + 8, height: box.height + 8 }} />}
      <div className="tour-tip" ref={tip} style={{ top, left }} aria-live="polite">
        <div className="tour-title">{stop.title}</div>
        <p className="tour-text">{text}</p>
        <div className="tour-btns">
          <span className="tour-n mono">{at + 1} of {stops.length}</span>
          {!last && <button type="button" className="ghost-btn" onClick={() => onEnd(false, at + 1)}>Skip</button>}
          <button type="button" className="save-btn" ref={next} onClick={() => (last ? onEnd(true, at + 1) : setAt(at + 1))}>{last ? 'Done' : 'Next'}</button>
        </div>
      </div>
    </dialog>
  );
}

export { WelcomeTour, DownloadSection, LiveTab, SolarTab, HomeTab, GridTab, InvertersTab, SettingsArea, PlansDialog, PlantSettings, MiniStat, FsEnterIcon, TabSkeleton, useShownDay, trendWhen, TrendBadge, EqPanelsCard, EqBatteryCard };
