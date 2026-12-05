// ============================================================================
// tabs.jsx — the individual views. Live / Solar / Battery / Grid / Inverters / Settings
// (History lives in chart.jsx as <HistoryView/>)
// Week/Month/Year aggregates come from the live `energy` cache owned by <App>;
// `onNeedEnergy(period)` asks App to lazily fetch a period it hasn't loaded yet.
// ============================================================================
import React from 'react';
import { Icon, MenuList, TrashIcon, StatusPill, requestStates, useUpdates, PickMenu, STEPS, SUM_MODES, YES_NO, usesGrid, StepField, SumBox, WallStatus, cfgFields, firstSteps, fmtAgo, plantStatus, readAgo, REASON_WORD, rowsFrom, saveFirstSteps, stepNum, sumOf, sumPatch, toast, useNow, usePlantStore, usePopover, wholeNum } from './app.jsx';
import { BotCheck, FieldLabel, PasswordInput, SignOutButton, explainAuthError, invalidProps, resetAsked, signOutHere, takeResetAsk, useFieldErrors } from './auth.jsx';
import { CalIcon, CalendarPop, DAY_LAST, DateBar, EQ_HOT_AC, EQ_HOT_DC, GapHatch, HEAT_WARM, HM, HistoryView, InverterHistoryChart, Legend, OutagePill, OutageTipRow, dayFace, gapRuns, gridOffMinutes, gridOffRuns, niceScale, outageAt, seriesArea, seriesPath, tipLeftFor, useChartSize, useDayPicker, usePickedDay } from './chart.jsx';
import { BusyButton, COLORS as CC, Card, InfoDot, LockIcon, SectionTitle, Segmented, SkelLine, Skeleton, StatTile, Switch, Tip, TipRow, Toggle, cleanTemp, dayText, fmtDuration, fmtEnergyParts, fmtEnergySmart, fmtGridPower, fmtGridPowerParts, fmtKwh, fmtPlantTime, fmtPower, fmtPowerParts, gridWord, fmtRand, fmtRandSmart, fmtTime,  moneySymbol, plantDateStr, plantHour, plantLabel, shiftDate } from './components.jsx';
import { EMAIL_KINDS, PUSH_KINDS, READ_FRESH_MS, dayFor, dayKnown, dayPeak, deleteAccount, emptyText, fetchEarliest, fetchEmailPrefs, fetchGridToday, fetchHourly, fetchInverterHistory, fetchInverters, fetchPushPrefs, fetchStringHealth, isStale, plantNow, plantToday as plantDayNow, pushState, pushTurnOff, pushTurnOn, realPoints, saveEmailPref, saveLinkRemove, savePlantConfig, savePushPref, syncProgress, withInverters } from './data.jsx';
import { plantTime, serverClock } from './plant-day.mjs';
import { PowerFlow, useFlowMobile } from './flow.jsx';
import { AT, ChooseDialog, Dialog, LinkDialog, PickAfterPay, accountLoading, addAsked, billingReturn, bookChange, changeCard, mayPick, pickLogins, reloadAccount, settlePayment, startPlan, takeAddAsk, takeWantPlan, useAccount } from './link.jsx';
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
  grid: 'No grid connection. Everything the home uses comes from solar and the battery.',
  saved: 'An estimate: what your home used that didn’t come from the grid, at your electricity rate.',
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
function DayChartSkeleton({ legend }) {
  const pick = useDayPicker(null);
  return (
    <>
      <DateBar pick={pick} earliest={null} locked />
      {legend && <Legend hold />}
      <PlotSkeleton heights={[220, 300]} />
    </>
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
function WiwBodySkeleton() {
  return (
    <div className="pie-wrap" aria-hidden="true">
      <svg className="pie" viewBox="0 0 150 150"><circle className="pie-track" cx="75" cy="75" r="61" /></svg>
      <div className="pie-figs">
        {[0, 1].map(i => <div key={i}><span>{NBSP}</span><b><Skeleton w="4.5em" h="1em" r={6} style={{ display: 'inline-block', verticalAlign: 'top' }} /></b></div>)}
      </div>
    </div>
  );
}

// A readout whose number hasn't arrived. The label is static and draws for real.
function skelVal(w) {
  return <Skeleton w={w} h={19} r={5} style={{ display: 'inline-block', verticalAlign: 'top', marginTop: 3 }} />;
}

// cfg: the plant's saved settings from api_me, so the row holds the cards LiveTab will draw
const RATE_ASK = 'Add your rate to see this'; // Saved's line with no rate set, also in its skeleton
function LiveSkeleton({ cfg }) {
  const grid = cfg?.has_grid !== false;
  const exp = grid && cfg?.tariff_export > 0;
  const rateSet = cfg ? cfg.tariff_import > 0 || cfg.tariff_export > 0
    : (() => { try { return localStorage.getItem('synsynk.rateSet') !== '0'; } catch (e) { return true; } })();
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
          <MiniStat loading label="Independence" info={OV_INFO.suff} />
          {grid ? <MiniStat loading label="Imported" info={OV_INFO.imp} /> : <MiniStat loading label="Grid" info={OV_INFO.grid} />}
          {exp && <MiniStat loading label="Exported" info={OV_INFO.exp} />}
          {/* no rate: the live card's "Add your rate" line, so the row lands at its height (SOLAR-429) */}
          <MiniStat loading label="Saved" info={OV_INFO.saved}
            sub={rateSet ? undefined : <button type="button" className="mini-link" disabled>{RATE_ASK}</button>} />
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
        <HistoryView today={null} refreshKey={0} locked />
      </div>
    </div>
  );
}

// before the first reading a figure is a dash with this under it, not 0 (SOLAR-623)
const WAITING = 'Waiting for the first reading';

function LiveTab({ snap, today, refreshKey, onOpenSettings }) {
  const a = todayAgg(snap);
  const feat = snap.features || {};
  const hasBatt = feat.hasBattery !== false;
  const hasGrid = feat.hasGrid !== false;
  const tz = snap.config?.timezone;
  // Typical charge at this hour, from complete days over the last week
  // (same default window as Trends). Fetched on mount / manual refresh —
  // the 24-hour profile barely moves, and the live snapshot tick (60s) is
  // enough to roll the displayed hour at :00.
  const [hourly, setHourly] = React.useState(null);
  React.useEffect(() => {
    let alive = true;
    fetchHourly(undefined, refreshKey).then((d) => { if (alive) setHourly(d); }).catch(() => {});
    return () => { alive = false; };
  }, [refreshKey]);
  const hourNow = plantHour(tz, snap.updated);
  const typicalRow = (hourly && hourly.hours || []).find((h) => Number(h.hour) === hourNow);
  const typicalSoc = typicalRow && typicalRow.soc != null && Number.isFinite(Number(typicalRow.soc))
    ? Math.round(Number(typicalRow.soc)) : null;
  const typicalHour = typicalSoc != null ? hourNow : null;
  // ---- battery runtime estimate (at current draw, down to the configured reserve) ----
  // Pack figures come from app_config via the snapshot, so these agree with the
  // phone alerts by construction. The literals are only a pre-first-fetch fallback.
  const RESERVE = snap.config?.reserve ?? 20;
  // null until the owner sets the pack size in Settings; no guessing another plant's pack
  const cap = snap.config?.battCapacity ?? null;
  // over a day, hours and minutes stop reading as a time: "about 5 days" (SOLAR-630)
  const fmtDur = (hrs) => hrs >= 24 ? (Math.round(hrs / 24) > 1 ? 'about ' + Math.round(hrs / 24) + ' days' : 'about a day') : fmtDuration(Math.round(hrs * 60));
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
  const isAgg = period === 'week' || period === 'month' || period === 'year' || period === 'lifetime';
  // a week to a lifetime: the server's figures, as the Solar, Home and Grid tabs show them (SOLAR-715)
  const heavy = isAgg ? figs(snap)?.[period] || null : null;
  const pending = isAgg && !heavy;
  const rate = snap.config?.tariffImport ?? 0;
  const rateExp = snap.config?.tariffExport ?? 0;
  // remembered for the skeleton, which draws before the plant's settings arrive
  React.useEffect(() => { try { localStorage.setItem('synsynk.rateSet', rate > 0 || rateExp > 0 ? '1' : '0'); } catch (e) {} }, [rate, rateExp]);
  let pPv, pLoad, pImp, pExp;
  // today's figures are the server's (D3); none before the day's first reading: 0 while the plant
  // is sending (todayAgg), else a dash (D2)
  if (period === 'today') { pPv = a.pvToday; pLoad = a.loadToday; pImp = hasGrid ? a.gridFromToday : 0; pExp = hasGrid ? a.gridToToday : 0; }
  // stored import even when the grid is off now: a year or lifetime still holds the
  // months it was on (SOLAR-418)
  else if (heavy) { pPv = heavy.pv; pLoad = heavy.load; pImp = heavy.imp; pExp = hasGrid ? heavy.exp : 0; }
  else { pPv = pLoad = pImp = pExp = null; } // aggregate period still loading
  // Independence = 1 - imported / home, 0 to 100%, once home is above 0; Saved = (home -
  // imported) x rate, no export income (D3). Every period's are the server's (SOLAR-715).
  const isToday = period === 'today';
  const suffNow = isToday ? a.independenceToday : heavy ? heavy.independence : null;
  const pSuff = suffNow != null ? Math.round(suffNow) : null;
  const pSaved = isToday ? a.savedToday : rate > 0 && heavy ? heavy.saved : null;
  // Show an Exported tile when this plant sells (a feed-in rate is set, or it has exported)
  // Only plants paid for export get an Exported tile. Every grid-tied inverter leaks a
  // few Wh of backflow, so a non-zero counter alone is not a sign the site sells.
  const showExport = hasGrid && rateExp > 0;
  // grid off now, but a period that imported still shows how much (SOLAR-420)
  const showImp = hasGrid || pImp > 0;
  // The trend against the period before: today against yesterday up to the same plant minute,
  // week, month and year their whole finished days (SOLAR-793); the server's, sent with the
  // figures (D4). { none } when too little to compare. The card then shows no trend line; its (?)
  // says why (SOLAR-713).
  const tr = period === 'today' && !snap.state?.today ? null : snap.state?.trends?.[period] || null; // no badge on a day with no figure
  const pick = (k) => (!tr ? null : tr.none ? NO_TREND : tr[k] || null);
  const tGen = pick('pv'), tCon = pick('load'), tImp = pick('imp'), tSuff = pick('independence'), tSaved = rate > 0 ? pick('saved') : null;
  const cmpVs = { today: 'vs yesterday', week: 'vs last week', month: 'vs last month', year: 'vs last year' }[period];
  // the (?)'s second line (SOLAR-713): when the trend compares with and the figure then, both
  // the server's (trends are worked out every 5 minutes, the figures every minute), or why
  // there is no trend
  const when = trendWhen(period, tr, plantDayNow(tz), tz);
  const note = (t, fmt) => !t || !when ? null : t.none ? when : t.prev == null ? null : when + ': ' + fmt(t.prev);
  const kwh = (v) => fmtEnergyParts(v).join(' ');
  // Lifetime here splits the days it has rows for, not the inverters' own totals: from when (SOLAR-789)
  const lifeFrom = period === 'lifetime' ? lifetimeStart(figs(snap)?.since) : null;
  const nGen = note(tGen, kwh) || lifeFrom, nCon = note(tCon, kwh) || lifeFrom, nImp = note(tImp, kwh) || lifeFrom, nSaved = note(tSaved, fmtRandSmart);
  const nSuff = note(tSuff, (v) => Math.round(v) + '%');

  // Overview's cards, drawn under the chart and, in fullscreen, above the flow (SOLAR-309)
  const strip = (
    <div className="today-strip" data-today={period === 'today' || undefined}>
      <MiniStat loading={pending} label="Made" value={fmtEnergyParts(pPv)} color={CC.pv} trend={tGen} trendVs={cmpVs} trendNote={nGen}
        info={OV_INFO.made} />
      <MiniStat loading={pending} label="Home" value={fmtEnergyParts(pLoad)} color={CC.load} trend={tCon} trendInvert trendVs={cmpVs} trendNote={nCon}
        info={OV_INFO.home} />
      <MiniStat loading={pending} label="Independence" value={pSuff != null ? [pSuff, '%'] : '—'} color={CC.soc} trend={tSuff} trendVs={cmpVs} trendNote={nSuff}
        info={OV_INFO.suff} />
      {showImp && <MiniStat loading={pending} label="Imported" value={fmtEnergyParts(pImp)} color={CC.grid} trend={tImp} trendInvert trendVs={cmpVs} trendNote={nImp}
        info={OV_INFO.imp} />}
      {!showImp && <MiniStat loading={pending} label="Grid" value="Off" color={CC.grid}
        info={OV_INFO.grid} />}
      {/* after Imported, the order Power flow uses */}
      {showExport && <MiniStat loading={pending} label="Exported" value={fmtEnergyParts(pExp)} color={CC.grid}
        info={OV_INFO.exp} />}
      <MiniStat loading={pending} label="Saved" color="var(--money)"
        value={rate > 0 && pSaved != null ? fmtRandSmart(pSaved) : '—'}
        trend={tSaved} trendDeltaFmt={fmtRandSmart} trendVs={cmpVs} trendNote={nSaved}
        // no rate yet: the line under the dash opens Settings on Tariff
        sub={!(rate > 0) ? <button type="button" className="mini-link" onClick={() => onOpenSettings('tariff')}>{RATE_ASK}</button> : undefined}
        info={OV_INFO.saved} />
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
        {isAgg && histLoading() && <p className="overview-loading">{HIST_LOADING}: these totals grow as it comes in.</p>}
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
          <PowerFlow agg={a} inverters={(snap.state.total || 0) - (snap.state.notReporting || 0)} total={snap.state.total || 0} battInfo={battInfo} onBattInfo={hasBatt && !cap && !wall ? () => onOpenSettings('battery') : undefined} typicalSoc={typicalSoc} typicalHour={typicalHour} features={feat} wall={wall} waiting={ps.none} silentSince={silent ? readAgo(ps.last.getTime()) : null}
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
// with nothing to compare, why. tr: the period's trends; day: the plant's YYYY-MM-DD; tz: its zone.
// A month (a year) back is the same day of the month as yesterday; the server sends why 'no-day'
// where there was none (on 31 Mar, no 30 Feb).
function trendWhen(period, tr, day, tz) {
  const word = { today: 'yesterday', week: 'last week', month: 'last month', year: 'last year' }[period];
  if (!word || !tr) return null;
  if (tr.none && tr.why === 'no-day') {
    // week, month, year compare to yesterday (SOLAR-793): on 31 Mar there was no 30 Feb
    const [y, m, d] = shiftDate(day, -1).split('-').map(Number);
    const back = period === 'year' ? [y - 1, m] : m === 1 ? [y - 1, 12] : [y, m - 1];
    const mon = dayText(back[0] + '-' + String(back[1]).padStart(2, '0') + '-01', { month: 'short' });
    return 'No trend: there was no ' + d + ' ' + mon + (period === 'year' ? ' last year.' : '.');
  }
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
  if (!t || t.none) return null;
  const v = t.as === 'delta' ? t.delta : t.pct;
  if (v == null) return null;
  const mag = Math.abs(v);
  // the server compares the figures as shown, so the same figure both sides is 0 (SOLAR-729), but
  // Saved's %: that is the shown kWh's, so the same rand both sides may carry one (SOLAR-754)
  if (t.as === 'pct' && mag < 0.05) return <span className="trend-badge flat">0{unit}</span>; // dead flat: neutral, no arrow
  const up = v >= 0;
  const good = invert ? !up : up;
  // 200% or more (or from nothing): the server sends the kWh (or money) change instead
  const label = t.as === 'delta'
    ? (deltaFmt ? deltaFmt(mag) : (mag < 10 ? mag.toFixed(1) : String(Math.round(mag))) + ' kWh')
    : (mag < 1 ? mag.toFixed(1) : String(Math.round(mag))) + unit; // decimal under 1% so a tiny change isn't shown as "0%"
  // over 200% but the same rand both times (R 0 and R 0): "R 0", no arrow
  if (mag === 0) return <span className="trend-badge flat">{label}</span>;
  return <span className={'trend-badge ' + (good ? 'good' : 'bad')}>{up ? '▲' : '▼'} {label}</span>;
}
// value: text, or [number, unit] (fmtEnergyParts) for the number, then a smaller unit, so the figure reads first
const unitSplit = (v) => (Array.isArray(v) && v[1] ? <>{v[0]}<span className={'mv-unit' + (v[1] === '%' ? ' pct' : '')}>{v[1]}</span></> : Array.isArray(v) ? v[0] : v);
// trendVs: the short words after the trend, "vs yesterday". trendNote: the (?)'s second line,
// when the trend compares with or why there is none (SOLAR-713)
function MiniStat({ label, value, color, sub, info, trend, trendUnit, trendInvert, trendVs, trendDeltaFmt, trendNote, loading }) {
  const arrow = !loading && trend != null && !trend.none;
  const note = !loading && trendNote;
  return (
    <Card className="mini-stat">
      <div className="mini-label">
        {/* the whole label opens the (?)'s bubble, so a phone, which has no room for the
            dot, still opens it with a tap (SOLAR-348) */}
        <Tip className="ml-text" text={info && (note ? <>{info}<span className="ib-note">{note}</span></> : info)}>
          {label}{info && <InfoDot bare />}</Tip>
      </div>
      {/* a shimmer beats an em-dash: switching to Week/Month refetches, and "—" reads as
          "no data" rather than "fetching" */}
      {loading
        ? <div className="mini-value mono" style={{ position: 'relative' }}>{NBSP}<Skeleton w="70%" h="auto" style={{ position: 'absolute', top: 0, bottom: 0, left: 0 }} /></div>
        : <div className="mini-value mono" style={{ color }}><span className="mv-num">{unitSplit(value)}</span></div>}
      {/* the trend line always keeps its height, empty while loading or with nothing to
          compare, so switching period doesn't make the row jump (SOLAR-429) */}
      <div className="mini-trend">{arrow ? <><TrendBadge t={trend} unit={trendUnit} invert={trendInvert} deltaFmt={trendDeltaFmt} />{trendVs}</> : NBSP}</div>
      {sub && <div className="mini-sub">{sub}</div>}
    </Card>
  );
}


// ---------------------------------------------------------------- SOLAR
// What the panels made (now, today, week, month, year, lifetime), a day's solar line
// with its peak, where that solar went, when the battery fills, the strings as they
// read now, and the last 30 days.


// Two kWh figures with one unit when they share it ("6.0 of 12.0 kWh"), each its own when one
// passes 1,000 kWh ("600.0 kWh of 1.20 MWh")
function kwhPair(a, b, sep) {
  const [x, u] = fmtEnergyParts(a), [y, v] = fmtEnergyParts(b);
  return (u === v || !u ? x : x + ' ' + u) + sep + y + (v ? ' ' + v : '');
}
// SOLAR-715: every energy figure is the server's, from one function (plants.now_figures, in
// the plant's answer): a period's totals, flows, saved and independence, and the last 30 days.
const figs = (snap) => snap.state?.figures || null;
// Today on the cards while a sending plant waits for its day's first reading: 0.0 kWh and R0, not a
// dash (Brynne, SOLAR-753); independence stays a dash. Until when: App's todayZeroUntil.
const todayZero = (snap) => serverClock.now() < (snap.todayZeroUntil || 0);
const todayAgg = (snap) => (todayZero(snap) ? { ...snap.aggregate, pvToday: 0, loadToday: 0, gridFromToday: 0, gridToToday: 0, savedToday: 0 } : snap.aggregate);
// a figure for Week to Lifetime: { week, month, year, lifetime }, null each until the answer. The
// Lifetime tile's is the inverters' own counters when the server has them (lifetime.own, SOLAR-789)
const periodFig = (snap, key) => Object.fromEntries(['week', 'month', 'year', 'lifetime'].map(k =>
  [k, (k === 'lifetime' ? figs(snap)?.lifetime?.own?.[key] : null) ?? figs(snap)?.[k]?.[key] ?? null]));
const FIG_KEYS = ['pv', 'load', 'imp', 'exp', 'chg', 'dischg'];
const FLOW_KEYS = ['pvHome', 'pvBatt', 'pvGrid', 'battHome', 'battGrid', 'gridHome', 'gridBatt'];
// The last 30 days, today last: { date, pv … dischg, flows, measured }; null until the answer
function useFigDays(snap) {
  const days = figs(snap)?.days;
  return React.useMemo(() => (!days ? null : days.map(r => ({
    date: r[0], ...Object.fromEntries(FIG_KEYS.map((k, i) => [k, r[1 + i]])),
    flows: Object.fromEntries(FLOW_KEYS.map((k, i) => [k, r[7 + i]])), measured: !!r[14],
  }))), [days]);
}
// A past day's figures: its own day row (plants.day_energy), sent with the day's reply, or the
// 30 days' row for it while that loads; today's is the 30 days' last row (SOLAR-715)
const dayRow = (day, daily, date) => (day && day.figures && day.date === date ? day.figures : null)
  || (daily || []).find(r => r.date === date) || null;
// A day's flows: the server's, else (no day row: before the plant's history) worked out from its 5-minute points
const shownFlows = (day, daily, date, points) => (dayRow(day, daily, date) || {}).flows || dayFlows(points);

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
// The Lifetime tile's second line and (?): no since line on the inverters' own counters (SOLAR-789)
const lifetimeLines = (snap, earliest, key) => figs(snap)?.lifetime?.own?.[key] != null
  ? [null, false, 'Each inverter’s own total since it was installed.']
  : [lifetimeSince(figs(snap)?.since, earliest), false, lifetimeInfo(figs(snap)?.since)];

// The day's flows from its 5-minute points, worked out once so Solar, Home and Grid show the
// same number for the same flow (SOLAR-332; each card used to scale its own estimate to its
// own counter, so solar to the house read 11.4 kWh on Solar and 14.5 on Home). Solar serves
// the house first, then the battery, then the grid; the house takes solar, then the battery,
// then the grid. Day series: battery + = discharging, grid + = imported. Each flow is capped
// by what was measured, so the parts come in under the counters by the inverter's losses.
function dayFlows(points) {
  const f = { pvHome: 0, pvBatt: 0, pvGrid: 0, battHome: 0, battGrid: 0, gridHome: 0, gridBatt: 0 };
  const kwh = 5 / 60 / 1000;
  points.forEach(p => {
    if (p.load == null) return;
    const pv = Math.max(0, p.pv || 0), load = Math.max(0, p.load);
    const chg = p.batt != null && p.batt < 0 ? -p.batt : 0, dis = p.batt != null && p.batt > 0 ? p.batt : 0;
    const imp = p.grid != null && p.grid > 0 ? p.grid : 0, exp = p.grid != null && p.grid < 0 ? -p.grid : 0;
    const pvHome = Math.min(pv, load);
    const pvBatt = Math.min(pv - pvHome, chg);
    const battHome = Math.min(load - pvHome, dis);
    const gridHome = Math.min(load - pvHome - battHome, imp);
    f.pvHome += pvHome * kwh; f.pvBatt += pvBatt * kwh;
    const pvGrid = Math.min(pv - pvHome - pvBatt, exp);
    f.pvGrid += pvGrid * kwh;
    f.battHome += battHome * kwh; f.gridHome += gridHome * kwh;
    f.battGrid += Math.min(dis - battHome, exp - pvGrid) * kwh;
    f.gridBatt += Math.max(0, Math.min(imp - gridHome, chg - pvBatt)) * kwh;
  });
  // unrounded: dayShares rounds each flow once (SOLAR-714)
  return f;
}
const WIW_INFO = {
  // the inverters' own use is the gap to the Home, Solar and battery figures (SOLAR-675)
  solar: 'Solar goes to the house first, then the battery, then the grid. The inverters use some energy themselves, so this can differ from Home and the battery figures.',
  home: 'The house uses solar first, then the battery, then the grid. The inverters use some energy themselves, so this can differ from Solar and the battery figures.',
  grid: 'Imported power goes to the house first, then the battery. Power sent out came from solar first, then the battery. Worked out from readings every 5 minutes, so it can come in a little under Today.',
};
// Where a day's energy went or came from (SOLAR-332): a hollow pie of its parts
// ([name, kWh, colour]) with their sum in the middle, and each part's kWh beside it.
// empty: the note for a day with nothing to share out; the ring stays, bare, so the card
// keeps its shape beside the 30 days instead of leaving a blank box (SOLAR-345).
function SharePie({ parts, word, empty, whole }) {
  // whole: [the day total the bar shows, the page's colour]. A day with that total but no
  // readings to split it still shows the total, as one ring with no parts beside it (SOLAR-387).
  const only = empty && whole && whole[0] >= 0.05 ? whole : null;
  if (empty) parts = only ? [['', only[0], only[1]]] : [];
  const total = parts.reduce((t, d) => t + d[1], 0);
  const R = 61, C = 2 * Math.PI * R, gap = parts.length > 1 ? 3 : 0;
  const [n, u] = fmtEnergyParts(total);
  let at = 0;
  return (
    <div className={'pie-wrap' + (only ? ' whole' : empty ? ' empty' : '')}>
      <svg className="pie" viewBox="0 0 150 150" role="img" aria-hidden={empty && !only ? 'true' : undefined} aria-label={word + ' ' + fmtKwh(total) + (only ? '' : ': ' + parts.map(d => d[0] + ' ' + fmtKwh(d[1])).join(', '))}>
        <circle className="pie-track" cx="75" cy="75" r={R} />
        {parts.map(([l, v, c]) => {
          const len = v / total * C;
          const arc = <circle key={l} cx="75" cy="75" r={R} stroke={c} strokeDasharray={Math.max(0, len - gap) + ' ' + C} strokeDashoffset={-at} transform="rotate(-90 75 75)" />;
          at += len;
          return arc;
        })}
        <text x="75" y="74" className="pie-num">{n}<tspan className="pie-u" dx="3">{u}</tspan></text>
        <text x="75" y="94" className="pie-word">{word}</text>
      </svg>
      {empty ? <div className="solar-note">{empty}</div> : <div className="pie-figs" aria-hidden="true">
        {parts.map(([l, v, c]) => {
          const [a, b] = fmtEnergyParts(v);
          return <div key={l}><span>{l}</span><b style={{ color: c }}>{a}<span className="u">{b}</span></b></div>;
        })}
      </div>}
    </div>
  );
}
// Solar, Home and Grid's last-30-days card body: why there are no bars yet, or the bars.
function DaysPanel({ daily, onRetry, rows, ...bars }) {
  if (daily === false) return <div className="solar-note">Couldn’t load. <button type="button" className="mini-link" onClick={onRetry}>Try again</button></div>;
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

// ---------------------------------------------------------------- PANELS
// Is every panel string doing its usual share? (SOLAR-51, mocked with all ten states first.)
// Each string's share of the solar is steady day to day, so a string well below its usual
// share by this time of day, on a day with real sun, is worth naming. Volts, amps and the old
// "check" badge (which lit on empty inputs floating near 1.5 V) are gone.
const PANELS_MIN_KWH = 2;      // below this today, nothing is judged yet
const PANELS_MIN_DAYS = 7;     // days of history before shares mean anything
const PANELS_LOW = 2 / 3;      // today's share under two thirds of usual is "less than usual"

export function invName(inv) {
  return inv.alias && inv.alias !== inv.sn ? inv.alias : 'Inverter ' + inv.sn;
}

// The verdict from api_string_health plus the snapshot: which state, the alerts, and per
// inverter what its line says. Pure, so every state can be checked without a screen.
export function panelsVerdict(h, snap, now) {
  const tz = (snap.config || {}).timezone;
  const hour = plantHour(tz, new Date(now));
  const night = (hour >= 18 || hour < 6) && !(snap.aggregate.pvNow > 20);
  const bySn = Object.fromEntries((h.inverters || []).map(i => [i.sn, i]));
  const used = (h.inverters || []).reduce((n, i) => n + i.strings.length, 0);
  // a silent inverter: not reporting, the server's word (SOLAR-705 R1)
  const silent = snap.inverters.filter(inv => inv.status === 'offline');
  const alerts = [];
  let compared = 0, skipped = 0;
  const broken = {};
  if (used > 1 && h.historyDays >= PANELS_MIN_DAYS && h.todayKwh >= PANELS_MIN_KWH) {
    (h.inverters || []).forEach(hi => {
      const multi = hi.strings.length >= 2;
      // A full battery turns the panels down, so "less than usual" means nothing that day;
      // "made nothing" still does (healthy strings made 4.6 kWh or more on full days).
      const full = !multi && hi.battFull;
      if (full) skipped++;
      hi.strings.forEach(st => {
        const usual = multi ? st.usualInvShare : st.usualPlantShare;
        const today = multi ? st.todayInvShare : st.todayPlantShare;
        if (usual == null || usual < 0.02) return;
        if (!full) compared++;
        const inv = snap.inverters.find(x => x.sn === hi.sn) || { sn: hi.sn };
        if (st.todayKwh < 0.05) {
          alerts.push({ kind: 'nothing', inv, no: st.no, usual, multi });
          broken[hi.sn] = (broken[hi.sn] || 0) + 1;
        } else if (!full && today != null && today / usual < PANELS_LOW) {
          alerts.push({ kind: 'low', inv, no: st.no, usual, today, multi });
        }
      });
    });
  }
  let state;
  if (used === 0) state = 'none';
  else if (silent.length) state = 'silent';
  else if (used === 1) state = 'single';
  else if (h.historyDays < PANELS_MIN_DAYS) state = 'learning';
  else if (h.todayKwh < PANELS_MIN_KWH) state = night ? 'dull' : 'early';
  else if (alerts.length) state = 'alert';
  else if (!compared && skipped) state = 'unchecked';
  else state = night ? 'resting' : 'normal';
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
function DayLineChart({ points, field, color, label, pct, reserve, empty, sums, importScale, outages, blank }) {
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
  let body = null, tip = null;
  if (has.length || blank) {
    const i0 = 0, i1 = points.length - 1;
    const m = { l: mobile ? 32 : 38, r: 12, t: 24, b: 30 };
    const innerW = Math.max(40, width - m.l - m.r), innerH = height - m.t - m.b;
    let dmin = 0, dmax = 0;
    for (let i = i0; i <= i1; i++) { const val = v(i); if (val != null) { dmax = Math.max(dmax, val); dmin = Math.min(dmin, val); } }
    const { lo, hi, ticks } = pct ? { lo: 0, hi: 100, ticks: [0, 25, 50, 75, 100] }
      : importScale ? (() => {
          const up = niceScale(0, Math.max(2000, dmax), 3);
          const step = up.ticks[1] - up.ticks[0];
          const down = step * Math.max(1, Math.round(up.hi / 3 / step));
          const t = [];
          for (let v = -down; v <= up.hi + step / 2; v += step) t.push(Math.round(v));
          return { lo: -down, hi: up.hi, ticks: t };
        })()
      : niceScale(dmin, dmax, 4);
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
      let pos = 0, neg = 0;
      for (let i = a; i <= b; i++) {
        const val = v(i); if (val == null) continue;
        const nx = points[i + 1], dt = (nx && nx.t > points[i].t ? nx.t - points[i].t : 5) / 60;
        if (val > 0) pos += val / 1000 * dt; else neg += -val / 1000 * dt;
      }
      const mins = points[b].t - points[a].t;
      const dur = mins >= 60 ? `${Math.floor(mins / 60)}h ${String(mins % 60).padStart(2, '0')}m` : `${mins}m`;
      tip = (
        <div className="chart-range">
          <div className="cr-head"><span className="tip-time">{HM(points[a].t)} – {HM(points[b].t)} · {dur}</span><button className="cr-x" onClick={() => setSel(null)} aria-label="Clear">×</button></div>
          <TipRow color={color} label={sums[0]}>{pos.toFixed(2)} kWh</TipRow>
          {sums[1] && <TipRow color={color} label={sums[1]}>{neg.toFixed(2)} kWh</TipRow>}
        </div>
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

// The day with the most `field` in `rows`. Today is still running, so it counts only once
// it has already passed every finished day: its total can only grow, so it is the record.
function bestDay(rows, field, today) {
  const past = rows.filter(r => r.date !== today);
  const best = past.length ? past.reduce((b, r) => ((r[field] || 0) > (b[field] || 0) ? r : b)) : null;
  const now = rows.find(r => r.date === today);
  return now && (now[field] || 0) > (best ? best[field] || 0 : 0) ? now : best;
}

// One reading per day for the last 30 days (solar made, grid bought, battery gave out).
// The biggest day is solid (today too, once it has passed the rest); the bar under the
// pointer brightens and shows its date and total; clicking one opens that day in the chart
// above, whose day is outlined here.
// `rgb` is `color` as "r,g,b", for the lighter fills.
function DaysBars({ rows, field, color, rgb, word, label, today, selected, earliest, onPick }) {
  const [ref, width, height] = useChartSize([170, 220]);
  const [hover, setHover] = React.useState(null);
  const mobile = width < 560;
  const m = { l: 30, r: 4, t: 22, b: 24 };
  const innerW = Math.max(40, width - m.l - m.r), innerH = height - m.t - m.b;
  const { lo, hi, ticks } = niceScale(0, Math.max(10, ...rows.map(r => r[field] || 0)), 2);
  const y = v => m.t + innerH - ((v - lo) / (hi - lo)) * innerH;
  const slot = innerW / rows.length, bw = Math.max(3, slot * 0.66);
  const best = bestDay(rows, field, today);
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
    <div className="chart-area" ref={ref} style={{ position: 'relative', height }}>
      <svg width={width} height={height} className="chart-svg" role="img" aria-label={label}
        style={{ cursor: h && can(h) ? 'pointer' : 'default' }}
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
          const cx = m.l + slot * i + slot / 2, top = y(r[field] || 0), isToday = r.date === today;
          return (
            <rect key={r.date} x={cx - bw / 2} y={top} width={bw} height={Math.max(0, y(0) - top)} rx={Math.min(2, bw / 2)}
              fill={r === best ? color : isToday ? fill(0.16) : hover === i ? fill('var(--bar-hover-a)') : fill('var(--bar-a)')}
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
function useShownDay(pick, today, refreshKey, rev) {
  const loaded = usePickedDay(pick.date, pick.isToday, refreshKey, rev); // { date, data }
  const shownRef = React.useRef(null);
  // today's series from before the plant's midnight is yesterday's: none yet, as on first load
  const ready = pick.isToday ? { isToday: true, date: pick.date, data: dayFor(today, pick.date) }
    : loaded && loaded.date === pick.date ? { isToday: false, date: pick.date, data: loaded.data } : null;
  if (ready) shownRef.current = ready;
  const view = ready || shownRef.current || { isToday: pick.isToday, date: pick.date, data: null };
  // data-today: old readings grey today's day and leave history in colour (SOLAR-386)
  const dim = { 'aria-busy': !ready, 'data-today': view.isToday || undefined, style: { opacity: ready ? 1 : 0.45, transition: 'opacity var(--dur-fast) var(--ease-out)' } };
  const day = view.data;
  // The day's total as its 30-day bar has it: the inverter's own counter, or the live figure
  // today; undefined outside the 30. The total of the day on screen, not the day picked: while
  // a picked day loads, the old day's split stays, and the new day's total put wrong figures
  // in Where it went for a moment (SOLAR-710). While a Refresh or a saved setting loads the
  // 30 days again (null), the last ones stay: without them the split showed its unscaled
  // 5-minute sums and Grid dropped its Sent out line until they came back.
  // Today's total is Power flow's Today figure itself (plants.now), not today's 30-day row:
  // that row is missing until the 30 days load again after the plant's midnight, and the
  // split then showed its unscaled sums against Power flow's figure (SOLAR-714).
  const lastDaily = React.useRef(null);
  const total = (daily, field, live) => {
    if (daily) lastDaily.current = daily; else if (daily === null) daily = lastDaily.current;
    if (view.isToday && view.date === pick.todayStr) return live ?? 0;
    return (dayRow(day, daily, view.date) || {})[field];
  };
  // a today held past the plant's midnight, while a picked day loads, is yesterday by name
  return { view, dim, day, total, points: (day && day.points) || [], dayWord: view.isToday && view.date === pick.todayStr ? 'today' : dayText(view.date) };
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

// A tab's bars, with today's taking the live total its TODAY tile shows: the bars load once
// a visit, the tile every minute, so today's bar would otherwise freeze where it opened.
function withLiveToday(daily, today, field, live) {
  // no live figure yet reads 0, as Power flow's Today does; rows that end yesterday (loaded
  // before the plant's midnight) get a Today bar, the oldest day making room (SOLAR-714)
  const rows = (daily || []).filter(r => r.date).map(r => (r.date === today ? { ...r, [field]: live ?? 0 } : r));
  return !daily || rows.some(r => r.date === today) ? rows : [...rows.slice(1), { date: today, [field]: live ?? 0 }];
}
// Where it went on every card, from one set of flows (SOLAR-714). Each flow (solar to the
// home, battery to the grid, ...) is worked out and rounded once, so the same flow reads the
// same on Solar, Home and Grid: solar to the home read 20.3 on Solar and 20.1 on Home. A card's
// rows never pass its total, and a set of flows never passes the day's figure Power flow shows
// for it (solar into the battery read 14.8 against 14.7 charged). The server brings the flows
// down to the totals (plants.day_split, SOLAR-715); a set rounded above its total gives back
// what rounded up most. Each card's rows add up to its total with a Not measured row for the rest: what the
// 5-minute readings miss (14 Oct read 0.05 kWh imported against the counter's 0.2,
// SOLAR-387), or the whole total on a day with no readings, never a guess. A flow is rounded
// at the coarsest step it is shown at (0.1 kWh, or 0.01 MWh from 1,000 kWh, as
// fmtEnergyParts), so the rows as shown add up. With no day total (a past day outside the
// 30) a card's total is its rows' sum. Rows: [name, kWh, colour], hidden ones left out.
/** @type {Record<string, [string, string[][]]>} */
const SHARE_SETS = {
  solar: ['pv', [['Home', 'pvHome', 'load'], ['Battery', 'pvBatt', 'batt'], ['Grid', 'pvGrid', 'grid']]],
  home: ['load', [['Solar', 'pvHome', 'pv'], ['Battery', 'battHome', 'batt'], ['Grid', 'gridHome', 'grid']]],
  grid: ['imp', [['Home', 'gridHome', 'load'], ['Battery', 'gridBatt', 'batt']]],
  out: ['exp', [['Solar', 'pvGrid', 'pv'], ['Battery', 'battGrid', 'batt']]],
  chg: ['chg', [['', 'pvBatt'], ['', 'gridBatt']]],
  dischg: ['dischg', [['', 'battHome'], ['', 'battGrid']]],
};
function dayShares(raw, totals, has) {
  const sets = Object.entries(SHARE_SETS).map(([card, [key, rows]]) => ({ card, key, ks: rows.map(r => r[1]), rows, T: /** @type {number|null} */ (null) }));
  const off = (k) => (!has.batt && /batt/i.test(k)) || (!has.grid && /grid/i.test(k));
  const f = {}, g = {}, step = {};
  sets.forEach(c => c.ks.forEach(k => { f[k] = off(k) ? 0 : Math.max(0, (raw && raw[k]) || 0); }));
  const stepOf = (t) => (t >= 10000 ? 100 : 1); // in tenths: 10 kWh is 0.01 MWh
  sets.forEach(c => { // the total as shown, in tenths; null with none
    const v = totals[c.key], t = v != null && v >= 0 ? Math.round(v * 10) : null;
    c.T = t == null ? null : Math.round(t / stepOf(t)) * stepOf(t);
  });
  Object.keys(f).forEach(k => {
    step[k] = Math.max(1, ...sets.filter(c => c.ks.includes(k) && c.T != null).map(c => stepOf(c.T)));
    g[k] = Math.round(Math.round(f[k] * 10) / step[k]) * step[k];
  });
  for (let n = 0, over = true; n < 50 && over; n++) {
    over = false;
    sets.forEach(c => {
      if (c.T == null) return;
      for (let extra = c.ks.reduce((a, k) => a + g[k], 0) - c.T; extra > 0; over = true) {
        const k = c.ks.filter(x => g[x] > 0).sort((a, b) => (g[b] - f[b] * 10) - (g[a] - f[a] * 10))[0];
        g[k] -= step[k]; extra -= step[k];
      }
    });
  }
  const out = { total: {} };
  sets.filter(c => c.rows[0][0]).forEach(c => {
    const rows = c.rows.filter(r => !off(r[1])).map(([name, k, col]) => [name, g[k] / 10, CC[col]]);
    const sum = c.ks.reduce((a, k) => a + g[k], 0), T = c.T == null ? sum : c.T;
    out.total[c.card] = T / 10;
    out[c.card] = T > sum ? [...rows, [NOT_MEASURED, (T - sum) / 10, 'var(--muted)']] : rows;
  });
  return out;
}
// The day's totals a tab's split needs, each as Power flow and the 30 days have it.
const dayTotals = (total, daily, a) => ({
  pv: total(daily, 'pv', a.pvToday), load: total(daily, 'load', a.loadToday), imp: total(daily, 'imp', a.gridFromToday),
  exp: total(daily, 'exp', a.gridToToday), chg: total(daily, 'chg', a.battChgToday), dischg: total(daily, 'dischg', a.battDischgToday),
});
const NOT_MEASURED = 'Not measured';

// Scroll a tab's day card into view after a bar picked its day.
function scrollToDay(id) {
  const reduce = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  const card = document.getElementById(id); // scroll-margin-top leaves the gap above it
  card && card.scrollIntoView({ behavior: reduce ? 'auto' : 'smooth', block: 'start' });
}

const titled = (title, word) => <>{title} · <span style={{ color: 'var(--text)' }}>{word}</span></>;

// A tab's week, month or year trend for one figure: the server's (D4), as on Live's overview.
// "▲ 12% vs last month"; a jump the server sends as kWh reads "▲ 14 kWh more than last month".
function periodTrend(snap, period, key, word, invert) {
  const r = snap.state?.trends?.[period];
  if (!r) return null;
  if (r.none) return null; // nothing to compare: no line (SOLAR-713)
  const t = r[key];
  if (!t) return null;
  const words = t.as === 'delta' ? (t.delta >= 0 ? ' more than ' : ' less than ') + word : ' vs ' + word;
  return <><TrendBadge t={t} invert={invert} />{words}</>;
}

// Solar, Home and Grid while their first answer is on its way: six tiles, the day's chart, the
// last 30 days' bars and where the day went. Solar's PANELS is left out: a plant may report no
// strings at all, and the card sits below the fold anyway. The first tile holds two lines where
// the live one runs to two on a phone ("30% of your 15.9 kW of panels", "40% from solar right
// now"); Solar without a panel size says "Set panel capacity", one line: the tab remembers which.
const GRID_DAY_INFO = 'Above the line is power imported from the grid; below it is power exported.';
function EnergySkeleton({ tab }) {
  const word = tab.toUpperCase(), grid = tab === 'grid';
  const two = tab === 'home' || (tab === 'solar' && (() => { try { return localStorage.getItem('synsynk.kwpSet') !== '0'; } catch (e) { return true; } })());
  return (
    <div className="stack solar-tab">
      <div className="solar-stats">
        {[word + ' NOW', 'TODAY', 'THIS WEEK', 'THIS MONTH', 'THIS YEAR', 'LIFETIME']
          .map((l, i) => <StatTile key={l} label={l} loading sub={i === 0 && two ? <span className="sub-hold-2">{NBSP}</span> : NBSP} />)}
      </div>
      <Card className={grid ? 'grid-day' : undefined}>
        <SectionTitle right={grid ? NBSP : undefined}>{titled(word, 'today')}{grid && <InfoDot text={GRID_DAY_INFO} />}</SectionTitle>
        <DayChartSkeleton />
      </Card>
      <div className="solar-row">
        <Card className="wiw">
          <SectionTitle>{titled(tab === 'home' ? 'WHERE IT CAME FROM' : 'WHERE IT WENT', 'today')}<InfoDot text={WIW_INFO[tab]} /></SectionTitle>
          <WiwBodySkeleton />
        </Card>
        <Card>
          <SectionTitle right={RIGHT_HOLD}>{titled(word, 'last 30 days')}</SectionTitle>
          <PlotSkeleton heights={[170, 220]} r={10} />
        </Card>
      </div>
    </div>
  );
}

function SolarTab({ snap, today, refreshKey, onOpenSettings }) {
  const a = todayAgg(snap);
  const cfg = snap.config || {};
  const feat = snap.features || {};
  const tz = cfg.timezone;
  const plantToday = plantDayNow(tz);
  const hasGrid = feat.hasGrid !== false;
  const hasBatt = feat.hasBattery !== false;

  // ---- totals ----
  const [earliest, setEarliest] = React.useState(null);
  React.useEffect(() => { fetchEarliest().then(setEarliest); }, []);
  const tot = periodFig(snap, 'pv');
  // Every tile keeps its second line, empty or not: the trends and the since-date land after
  // the totals, and a row whose tiles had none yet was 29px short until they did.
  const tile = totalTile(CC.pv);
  const trend = (k, word) => periodTrend(snap, k, 'pv', word);
  const kwp = cfg.systemKwp;
  React.useEffect(() => { try { localStorage.setItem('synsynk.kwpSet', kwp > 0 ? '1' : '0'); } catch (e) {} }, [kwp]);
  const [nowN, nowU] = fmtPowerParts(a.pvNow);

  // ---- last 30 days (also the day totals Where it went scales to) ----
  const daily = useFigDays(snap);

  // ---- the day on the chart ----
  const pick = useDayPicker(earliest, plantToday); // the plant's date, as the totals and bars use
  const { view, dim, day, total, points, dayWord } = useShownDay(pick, today, refreshKey, snap.state.dayRev);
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
  // the Today tile always shows today's peak, whichever day the chart is on, so the tiles
  // keep their height and a scroll to the chart lands where it aimed
  const todayPeak = peakOf(snap.state.today && dayFor(today, plantToday) && !today.approx ? today : null);
  const flows = React.useMemo(() => shownFlows(day, daily, view.date, points), [daily, view.date, day]); // eslint-disable-line react-hooks/exhaustive-deps
  // A destination is shown only once it holds something: a 0.0 kWh column would be a
  // zero-width segment under a full-width label, and "the battery got none of it" is said
  // better by its absence than by a zero.
  const shares = dayShares(flows, dayTotals(total, daily, a), { batt: hasBatt, grid: hasGrid });
  const shownTotal = shares.total.solar;
  const dests = shares.solar.filter(d => d[1] >= 0.05);
  const splitTotal = dests.reduce((t, d) => t + d[1], 0);
  // The percentages were a permanent column until 2026-09-19; the bar says the same thing,
  // so they moved to the bar's hover title rather than being printed twice.
  // No money on this card. It answers one question — where the day's sun went — and the parts
  // sum to the day's solar, grid included (left out until SOLAR-49, so they didn't). Est. saved is (load - import) x rate, which is the electricity the
  // house USED and did not buy; it cannot divide into a generation split, so beside these rows
  // it reads as a third unexplained number. It lives on Live, where Home and Imported sit on
  // the same strip and the subtraction is on screen, and on the Grid tab, which spells today's
  // sum out in a sentence. Rejected here on 2026-09-19 after trying it three ways.

  // ---- last 30 days ----
  const bars = withLiveToday(daily, plantToday, 'pv', a.pvToday);
  const best = bestDay(bars, 'pv', plantToday);
  const openDay = (d) => { pick.setDate(d); scrollToDay('solar-day'); };

  return (
    <div className="stack solar-tab">
      <div className="solar-stats">
        <StatTile label="SOLAR NOW" value={silent || ps.none ? '—' : nowN} unit={silent || ps.none ? '' : nowU} accent={CC.pv}
          sub={ps.none ? WAITING : silent ? 'Last reading ' + readAgo(ps.last.getTime()) : kwp > 0 ? <><b>{Math.round(a.pvNow / 10 / kwp)}%</b> of your {kwp} kW of panels</>
            : <button type="button" className="mini-link" onClick={() => onOpenSettings('plant')}>Add your panels to see this</button>} />
        {tile('TODAY', a.pvToday, todayPeak ? <>Peak <b>{fmtPower(todayPeak.pv)}</b> at <b>{HM(todayPeak.t)}</b></> : null, ps.none)}
        {tile('THIS WEEK', tot.week, trend('week', 'last week'))}
        {tile('THIS MONTH', tot.month, trend('month', 'last month'))}
        {tile('THIS YEAR', tot.year)}
        {tile('LIFETIME', tot.lifetime, ...lifetimeLines(snap, earliest, 'pv'))}
      </div>

      <Card id="solar-day">
        <SectionTitle right={day && !noReadings && !view.isToday && peak ? <>Peak <b>{fmtPower(peak.pv)}</b> at <b>{HM(peak.t)}</b></> : !pick.isToday ? RIGHT_HOLD : null}>
          {titled('SOLAR', dayWord)}
        </SectionTitle>
        <DateBar pick={pick} earliest={earliest} />
        {!day ? <PlotSkeleton heights={[220, 300]} />
          : <div {...dim}><DayLineChart key={pick.date} points={noReadings ? [] : points} field="pv" color={CC.pv} label="Solar" sums={['Made']} blank={view.isToday && !points.length && !noReadings} empty={noReadings || (view.isToday ? 'No solar yet today.' : 'No solar on this day.')} /></div>}
      </Card>

      {/* Where it went beside the 30 days, under the day it describes (SOLAR-332): a hollow
          pie of the day's solar with each part's kWh beside it, in its own colour. */}
      <div className="solar-row">
        <Card className="wiw" {...dim}>
          <SectionTitle>{titled('WHERE IT WENT', dayWord)}<InfoDot text={WIW_INFO.solar} /></SectionTitle>
          {!day ? <WiwBodySkeleton />
            : <SharePie parts={dests} word="Made" whole={[shownTotal, CC.pv]} empty={(day.failed || splitTotal < 0.05) && (noReadings || (view.isToday ? 'No solar yet today.' : 'No solar on this day.'))} />}
        </Card>
        <Card>
          <SectionTitle right={best ? <>Best <b>{fmtKwh(best.pv)}</b> on {dayText(best.date)}</> : RIGHT_HOLD}>
            {titled('SOLAR', 'last 30 days')}
          </SectionTitle>
          <DaysPanel daily={daily} rows={bars} field="pv" color={CC.pv} rgb="61,220,132" word="Solar" label="Solar per day for the last 30 days"
            today={plantToday} selected={pick.date} earliest={earliest} onPick={openDay} />
        </Card>
      </div>
    </div>
  );
}

// ---------------------------------------------------------------- HOME
// Built like Solar, for what the house used (SOLAR-151): now, today, week, month, year,
// lifetime, the day's home power, the last 30 days, and where the day's use came from.

function HomeTab({ snap, today, refreshKey }) {
  const a = todayAgg(snap);
  const cfg = snap.config || {};
  const feat = snap.features || {};
  const plantToday = plantDayNow(cfg.timezone);
  const hasGrid = feat.hasGrid !== false;
  const hasBatt = feat.hasBattery !== false;

  // ---- totals ----
  const [earliest, setEarliest] = React.useState(null);
  React.useEffect(() => { fetchEarliest().then(setEarliest); }, []);
  const tot = periodFig(snap, 'load');
  const tile = totalTile(CC.load);
  // less used is better, as on Grid
  const trend = (k, word) => periodTrend(snap, k, 'load', word, true);
  const [nowN, nowU] = fmtPowerParts(a.loadNow);
  const ps = plantStatus(snap);
  const silent = ps.status === 'offline' || !!snap.loginCut; // a dead login: dashes now (SOLAR-386)
  const solarNow = a.loadNow > 50 ? Math.round(Math.min(a.loadNow, Math.max(0, a.pvNow || 0)) / a.loadNow * 100) : null;
  const peakOf = (d) => { const pk = dayPeak(d, 'load'); return pk && pk.load > 20 ? pk : null; };
  const todayPeak = peakOf(snap.state.today && dayFor(today, plantToday) && !today.approx ? today : null);

  // ---- the day on the chart ----
  const daily = useFigDays(snap);
  const pick = useDayPicker(earliest, plantToday);
  const { view, dim, day, total, points, dayWord } = useShownDay(pick, today, refreshKey, snap.state.dayRev);
  const noReadings = dayProblem(view, day, points, silent);
  const peak = peakOf(day);

  // ---- where it came from: the same flows Solar and Grid show (SOLAR-332) ----
  const flows = React.useMemo(() => shownFlows(day, daily, view.date, points), [daily, view.date, day]); // eslint-disable-line react-hooks/exhaustive-deps
  const shares = dayShares(flows, dayTotals(total, daily, a), { batt: hasBatt, grid: hasGrid });
  const shownTotal = shares.total.home;
  const srcs = shares.home.filter(d => d[1] >= 0.05);
  const splitTotal = srcs.reduce((t, d) => t + d[1], 0);

  // ---- last 30 days ----
  const bars = withLiveToday(daily, plantToday, 'load', a.loadToday);
  const most = bestDay(bars, 'load', plantToday);
  const openDay = (d) => { pick.setDate(d); scrollToDay('home-day'); };

  return (
    <div className="stack solar-tab">
      <div className="solar-stats">
        <StatTile label="HOME NOW" value={silent || ps.none ? '—' : nowN} unit={silent || ps.none ? '' : nowU} accent={CC.load}
          sub={ps.none ? WAITING : silent ? 'Last reading ' + readAgo(ps.last.getTime()) : solarNow != null ? <><b>{solarNow}%</b> from solar right now</> : NBSP} />
        {tile('TODAY', a.loadToday, todayPeak ? <>Peak <b>{fmtPower(todayPeak.load)}</b> at <b>{HM(todayPeak.t)}</b></> : null, ps.none)}
        {tile('THIS WEEK', tot.week, trend('week', 'last week'))}
        {tile('THIS MONTH', tot.month, trend('month', 'last month'))}
        {tile('THIS YEAR', tot.year)}
        {tile('LIFETIME', tot.lifetime, ...lifetimeLines(snap, earliest, 'load'))}
      </div>

      <Card id="home-day">
        <SectionTitle right={day && !noReadings && !view.isToday && peak ? <>Peak <b>{fmtPower(peak.load)}</b> at <b>{HM(peak.t)}</b></> : !pick.isToday ? RIGHT_HOLD : null}>
          {titled('HOME', dayWord)}
        </SectionTitle>
        <DateBar pick={pick} earliest={earliest} />
        {!day ? <PlotSkeleton heights={[220, 300]} />
          : <div {...dim}><DayLineChart key={pick.date} points={noReadings ? [] : points} field="load" color={CC.load} label="Home" sums={['Used']} blank={view.isToday && !points.length && !noReadings} empty={noReadings || 'No home readings for this day.'} /></div>}
      </Card>

      <div className="solar-row">
        <Card className="wiw" {...dim}>
          <SectionTitle>{titled('WHERE IT CAME FROM', dayWord)}<InfoDot text={WIW_INFO.home} /></SectionTitle>
          {!day ? <WiwBodySkeleton />
            : <SharePie parts={srcs} word="Used" whole={[shownTotal, CC.load]} empty={(day.failed || splitTotal < 0.05) && (noReadings || 'No home readings for this day.')} />}
        </Card>
        <Card>
          <SectionTitle right={most && most.load > 0 ? <>Most <b>{fmtKwh(most.load)}</b> on {dayText(most.date)}</> : RIGHT_HOLD}>
            {titled('HOME', 'last 30 days')}
          </SectionTitle>
          <DaysPanel daily={daily} rows={bars} field="load" color={CC.load} rgb="248,113,113" word="Used" label="Home use per day for the last 30 days"
            today={plantToday} selected={pick.date} earliest={earliest} onPick={openDay} />
        </Card>
      </div>
    </div>
  );
}

// ---------------------------------------------------------------- GRID
// Built like Solar: what was bought (now, today, week, month, year, lifetime), the day's grid
// power both ways, and the last 30 days. The supply's voltage and frequency moved to
// Equipment (SOLAR-71).

function GridTab(props) {
  const a = todayAgg(props.snap);
  if ((props.snap.features || {}).hasGrid === false) {
    const selfSuff = 100;
    return (
      <div className="stack">
        <div className="trio">
          <StatTile label="GRID" value="Off" unit="" accent={CC.grid} sub="Not connected" />
          <StatTile label="INDEPENDENCE" value={selfSuff} unit="%" accent={CC.soc} sub={NBSP} />
          <StatTile label="USED TODAY" value={fmtEnergyParts(a.loadToday)[0]} unit={' ' + fmtEnergyParts(a.loadToday)[1]} accent={CC.load} sub={NBSP} />
        </div>
        <Card>
          <SectionTitle>OFF-GRID</SectionTitle>
          <div className="field-note" style={{ marginTop: 0 }}>No grid for over a day. Figures return when it’s back.</div>
        </Card>
      </div>
    );
  }
  return <GridBody {...props} />;
}

function GridBody({ snap, today, refreshKey, onOpenSettings }) {
  const a = todayAgg(snap);
  const cfg = snap.config || {};
  const tz = cfg.timezone;
  const plantToday = plantDayNow(tz);
  const sells = (cfg.tariffExport ?? 0) > 0; // same rule as the Overview tile: only plants paid for export
  const hasBatt = (snap.features || {}).hasBattery !== false;
  const [earliest, setEarliest] = React.useState(null);
  React.useEffect(() => { fetchEarliest().then(setEarliest); }, []);

  // ---- totals: what was bought ----
  // Today is the logger's own integral, as Live's Imported tile uses: one inverter's CT on a
  // two-inverter plant reads nothing, so the inverters' own counters undercount.
  const tot = periodFig(snap, 'imp');
  const tile = totalTile(CC.grid);
  const trend = (k, word) => periodTrend(snap, k, 'imp', word, true);
  // no sign: the line under it says which way; any power out is exporting, as Live's Grid box
  // says (no deadband, SOLAR-628; SOLAR-791)
  const [nowN, nowU] = fmtGridPowerParts(a.gridPower);
  // Presence is mains voltage, not usage: nothing is bought on a sunny afternoon with the
  // grid live, and a blackout reads 0 W too.
  const nowSub = a.gridPresent === false ? <span style={{ color: 'var(--bad)' }}>The grid is off</span>
    : gridWord(a.gridPower); // zero or not known: no word (SOLAR-791)
  const importPeak = (d) => { const pk = dayPeak(d, 'grid'); return pk && pk.grid > 50 ? pk : null; };
  const todayPeak = importPeak(snap.state.today && dayFor(today, plantToday) && !today.approx ? today : null);
  // A silent plant's last figures aren't now: a dash and when they were read.
  const ps = plantStatus(snap);
  const silent = ps.status === 'offline' || !!snap.loginCut; // a dead login: dashes now (SOLAR-386)

  // ---- the day on the chart: grid power signed, + bought and − exported ----
  const pick = useDayPicker(earliest, plantToday);
  const { view, dim, day, total, points, dayWord } = useShownDay(pick, today, refreshKey, snap.state.dayRev);
  const noReadings = dayProblem(view, day, points, silent);
  const peak = importPeak(day);
  // grid-down runs for the day: the server's minutes (api_grid_today, SOLAR-705 G2), as
  // Equipment's Grid tile and supply chart shade them
  const [gridGot, setGridDay] = React.useState(null);
  const gridDay = gridGot && gridGot.day === pick.date ? gridGot : null;
  React.useEffect(() => {
    let alive = true;
    setGridDay(null);
    fetchGridToday(refreshKey, pick.isToday ? null : pick.date).then(r => { if (alive) setGridDay(r); }).catch(() => { if (alive) setGridDay({ buckets: [], day: pick.date }); });
    return () => { alive = false; };
  }, [pick.date, pick.isToday, refreshKey]);
  // the band is the server's minutes only: unknown minutes are never drawn off (G2)
  const gb = gridDay && gridDay.buckets;
  // drawn once the answer is in, so a reload never shows part of the band first
  const offPending = !gb;
  const outages = offPending ? [] : gridOffRuns(gb);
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
  const daily = useFigDays(snap);
  const flows = React.useMemo(() => shownFlows(day, daily, view.date, points), [daily, view.date, day]); // eslint-disable-line react-hooks/exhaustive-deps
  const shares = dayShares(flows, dayTotals(total, daily, a), { batt: hasBatt, grid: true });
  const shownTotal = shares.total.grid;
  const dests = shares.grid.filter(d => d[1] >= 0.05);
  const splitTotal = dests.reduce((t, d) => t + d[1], 0);
  // What was sent out, and from where (SOLAR-629): the same flows Solar's card shows, the
  // battery's measured too, and Not measured for the rest. The total is Live's Exported.
  const sentOut = shares.total.out;
  const outOf = (name) => (shares.out.find(d => d[0] === name) || [])[1] || 0;
  const battOut = outOf('Battery'), otherOut = outOf(NOT_MEASURED);

  // ---- last 30 days ----
  const bars = withLiveToday(daily, plantToday, 'imp', a.gridFromToday);
  const most = bestDay(bars, 'imp', plantToday);
  const openDay = (d) => { pick.setDate(d); scrollToDay('grid-day'); };

  return (
    <div className="stack solar-tab">
      <div className="solar-stats">
        <StatTile label="GRID NOW" value={silent || ps.none ? '—' : nowN} unit={silent || ps.none ? '' : nowU} accent={CC.grid} sub={ps.none ? WAITING : silent ? 'Last reading ' + readAgo(ps.last.getTime()) : nowSub} />
        {tile('TODAY', a.gridFromToday, sells ? <>Exported <b>{fmtKwh(a.gridToToday)}</b></> : todayPeak ? <>Peak <b>{fmtPower(todayPeak.grid)}</b> at <b>{HM(todayPeak.t)}</b></> : null, ps.none)}
        {tile('THIS WEEK', tot.week, trend('week', 'last week'))}
        {tile('THIS MONTH', tot.month, trend('month', 'last month'))}
        {tile('THIS YEAR', tot.year)}
        {tile('LIFETIME', tot.lifetime, ...lifetimeLines(snap, earliest, 'imp'))}
      </div>

      <Card id="grid-day" className="grid-day">
        {/* the right line is always there (blank today) so the date bar under it never shifts on a phone */}
        <SectionTitle right={day && !noReadings && !view.isToday && peak ? <>Peak <b>{fmtPower(peak.grid)}</b> at <b>{HM(peak.t)}</b></> : NBSP}>
          {titled('GRID', chart ? chart.word : dayWord)}
          <InfoDot text={GRID_DAY_INFO} />
        </SectionTitle>
        <DateBar pick={pick} earliest={earliest}>
          <OutagePill mins={outageMin} what="Grid" />
        </DateBar>
        {/* waits for the grid-off answers too, so no 0 W line shows where the band will be */}
        {!chart ? <PlotSkeleton heights={[220, 300]} />
          : <div aria-busy={chartFaded || undefined} data-today={dim['data-today']} style={{ ...dim.style, opacity: chartFaded ? 0.45 : 1 }}>
              <DayLineChart key={chart.date} points={chart.points} field="grid" color={CC.grid} label="Grid"
                sums={['Imported', 'Exported']} importScale outages={chart.outages} blank={chart.blank} empty={chart.noReadings || 'No grid readings for this day.'} /></div>}
      </Card>

      <div className="solar-row">
        <Card className="wiw" {...dim}>
          <SectionTitle>{titled('WHERE IT WENT', dayWord)}<InfoDot text={WIW_INFO.grid} /></SectionTitle>
          {!day ? <WiwBodySkeleton />
            : <SharePie parts={dests} word="Imported" whole={[shownTotal, CC.grid]} empty={(day.failed || splitTotal < 0.05) && (noReadings || (!points.some(p => p.grid != null) ? 'No grid readings for this day.' : view.isToday ? 'Nothing imported yet today.' : 'Nothing imported on this day.'))} />}
          {day && !day.failed && sentOut >= 0.05 && (
            <p className="wiw-out">Sent out <b>{fmtKwh(sentOut)}</b>: <b style={{ color: CC.pv }}>{fmtKwh(outOf('Solar'))}</b> from solar{battOut >= 0.05 && <>, <b style={{ color: CC.batt }}>{fmtKwh(battOut)}</b> from the battery</>}{otherOut >= 0.05 && <>, <b>{fmtKwh(otherOut)}</b> not measured</>}.</p>
          )}
        </Card>
        <Card>
          <SectionTitle right={most && most.imp > 0 ? <>Most <b>{fmtKwh(most.imp)}</b> on {dayText(most.date)}</> : RIGHT_HOLD}>
            {titled('GRID', 'last 30 days')}
          </SectionTitle>
          <DaysPanel daily={daily} rows={bars} field="imp" color={CC.grid} rgb="250,204,21" word="Imported" label="Energy imported from the grid per day for the last 30 days"
            today={plantToday} selected={pick.date} earliest={earliest} onPick={openDay} />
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
function InvertersSkeleton() {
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
  const rows = (n) => <dl className="eq-rows">{Array.from({ length: n }, (_, i) => <div key={i}><dt>{line(60)}</dt><dd>{line(110)}</dd></div>)}</dl>;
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
        <div className="eq-tiles">{tile('Solar panels')}{tile('Battery')}{tile('Inverter')}{tile('Grid')}</div>
      ) : (
        <>
          <div className="eq-cards">
            <Card className="eq-card">
              <SectionTitle right={NBSP}>SOLAR PANELS</SectionTitle>
              <div className="eq-big mono">{fig}</div>
              <div className="eq-big-sub">{line(140)}</div>
              {rows(4)}
            </Card>
            <Card className="eq-card">
              <SectionTitle right={NBSP}>BATTERY</SectionTitle>
              <div className="eq-big mono">{fig}</div>
              <div className="eq-meter" />
              <div className="eq-meter-scale"><span>{NBSP}</span></div>
              {rows(4)}
            </Card>
          </div>
          <div className="eq-cards">
            <Card className="eq-card"><SectionTitle>INVERTER</SectionTitle>{rows(5)}</Card>
            <Card className="eq-card"><SectionTitle>GRID SUPPLY</SectionTitle>{rows(3)}</Card>
          </div>
          <Card className="chart-card"><SectionTitle>TEMPERATURE</SectionTitle><DayChartSkeleton legend /></Card>
          <Card className="chart-card"><SectionTitle>VOLTAGE</SectionTitle><DayChartSkeleton legend /></Card>
        </>
      )}
    </div>
  );
}

// Everything both views read: who is quiet, the problems, the battery's checks and today's
// solar as it may be shown. Pure, so every state can be checked without a screen.
// An inverter's last temperature today, from SunSynk's day history (SOLAR-393): no live
// reading reaches our key, and recover fetches the history every six hours, so each comes
// with its time. A DC sensor that never moves is absent (the parents' read 25 °C flat).
function invTemps(rows) {
  const out = {};
  (rows || []).forEach(r => {
    const pts = r.points || [];
    for (let i = pts.length - 1; i >= 0; i--) {
      const p = pts[i];
      if (p && p.ac != null) { out[r.sn] = { ac: p.ac, dc: r.dcFlat ? null : p.dc, at: i * 5 }; break; }
    }
  });
  return out;
}

// A login's state in Settings (R4): the plant reason it stands for, worded as the plant's header
// words it (REASON_WORD), and its tone; OK shows nothing (SOLAR-697)
export const LOGIN_REASON = {
  needs_reconnect: ['login_refused', 'bad'], not_answering: ['brand_down', 'warn'],
  couldnt_refresh: ['our_side', 'warn'], reconnected: ['reconnected', 'warn'],
};
export const loginWord = (word, brand) => LOGIN_REASON[word] && [REASON_WORD({ reason: LOGIN_REASON[word][0], brand }), LOGIN_REASON[word][1]];
// The battery's direction in words: the server's, by the brand's sign, no threshold (B1)
const BATT_WORD = { discharging: 'Powering the house', charging: 'Charging', idle: 'Resting' };

export function equipmentState(snap, health, now, invT = {}) {
  const feat = snap.features || {};
  const a = snap.aggregate;
  const tz = (snap.config || {}).timezone;
  const hasBatt = feat.hasBattery !== false, hasGrid = feat.hasGrid !== false;
  const invs = snap.inverters;
  // an inverter not reporting: no upload for 15 min, the server's word (SOLAR-705 R1)
  const quiet = invs.filter(inv => inv.status === 'offline');
  const allQuiet = quiet.length > 0 && quiet.length === invs.length;
  // the plant's last reading is the header's, so every screen gives one time (SOLAR-600)
  const ps = plantStatus(snap, now);
  const lastAt = ps.last ? ps.last.getTime() : null;
  const since = t => t ? 'Since ' + readAgo(t, now) : '';
  const verdict = health && !allQuiet ? panelsVerdict(health, snap, now) : null;
  const hour = plantHour(tz, new Date(now));
  const night = verdict ? verdict.night : (hour >= 18 || hour < 6) && !(a.pvNow > 20);

  const issues = [];
  // The whole plant gone quiet is one problem, not one per inverter. With the grid down at
  // the last reading the router has likely lost power too, so that comes first.
  // a stopped login is the cause, not the inverters (SOLAR-602); a fresh reconnect is waiting for its first reading (SOLAR-606)
  if (snap.loginCut) issues.push({ title: 'Your SunSynk login stopped', since: since(lastAt), todo: 'Reconnect it to get readings again.' });
  else if (ps.waiting) {}
  else if (allQuiet) {
    const check = invs.length === 1 ? 'check the inverter is on and its Wi-Fi dongle shows a light.' : 'check the inverters are on and each Wi-Fi dongle shows a light.';
    issues.push({ title: 'Nothing is reporting', since: since(lastAt),
      todo: hasGrid && a.gridPresent === false
        ? 'The grid was off at the last reading, so your Wi-Fi may be off too. If the power is back, ' + check
        : check[0].toUpperCase() + check.slice(1) });
  } else {
    quiet.forEach(inv => issues.push({ title: invName(inv) + ' isn’t reporting', since: since(inv.readAt), todo: 'Check it is on and its Wi-Fi dongle shows a light.' }));
  }
  if (verdict && verdict.state === 'alert') verdict.alerts.forEach(x => issues.push({
    string: x.kind,
    title: invName(x.inv) + ', string ' + x.no + (x.kind === 'nothing' ? ' made nothing today' : ' is making less than usual'),
    todo: x.kind === 'nothing' ? 'Check its breaker or isolator.' : 'Check for shade, dirt or a tripped breaker.' }));
  // Battery checks read only inverters still reporting; a stale reading proves nothing.
  const withBatt = invs.filter(i => i.numberOfBatteries > 0 || i.battSoc > 0);
  const liveBatt = withBatt.filter(i => !quiet.includes(i));
  const battStale = hasBatt && withBatt.length > 0 && !liveBatt.length;
  const battAt = battStale ? Math.max(0, ...withBatt.map(i => i.readAt || 0)) || null : null;
  // A battery answer that came back empty is stored as unknown (SOLAR-231): it says
  // nothing about the sensor this minute.
  const readBatt = liveBatt.filter(i => i.battSoc != null);
  const temps = readBatt.map(i => cleanTemp(i.battTemp)).filter(t => t != null);
  const battTemp = temps.length ? Math.max(...temps) : null;
  // A shared pack has one sensor; the slaves on it read -100 for good (SOLAR-229), so
  // it is judged only when every inverter on it answered.
  const badSensor = hasBatt && readBatt.length > 0 && (feat.banks === 'shared'
    ? readBatt.length === liveBatt.length && battTemp == null
    : readBatt.some(i => cleanTemp(i.battTemp) == null));
  const hot = hasBatt && battTemp != null && battTemp > 45;
  invs.forEach(inv => {
    const t = invT[inv.sn];
    if (!t) return;
    const hot = t.ac > EQ_HOT_AC ? t.ac : t.dc != null && t.dc > EQ_HOT_DC ? t.dc : null;
    if (hot != null) issues.push({ title: invName(inv) + ' is hot, ' + Math.round(hot) + ' °C', since: 'At ' + HM(t.at),
      todo: 'Make sure air can move around it and it is out of direct sun.' });
  });
  if (badSensor) issues.push({ title: 'A battery temperature sensor isn’t reading', todo: 'Mention it at the battery’s next service.' });
  if (hot) issues.push({ title: 'The battery is hot, ' + Math.round(battTemp) + ' °C', todo: 'Make sure air can move around it.' });

  // Today's solar: as of the last reading when the plant is quiet, none when that was another
  // day (the server sends none for today then, D2).
  const oldDay = allQuiet && a.pvToday == null;
  const pvParts = oldDay ? ['—', ''] : fmtEnergyParts(a.pvToday);
  const pvSub = oldDay ? 'No readings today' : allQuiet ? 'today, by ' + fmtTime(new Date(lastAt)) : night ? 'made today' : 'so far today';

  return { a, tz, hasBatt, hasGrid, invs, quiet, allQuiet, lastAt, ps, verdict, night, issues, invT, state: snap.state,
    withBatt, battStale, battAt, battTemp, badSensor, hot, shared: feat.banks === 'shared', pvParts, pvSub };
}

// Simple names no strings: every string problem folds into one card about the panels.
function simpleIssues(issues) {
  const strs = issues.filter(x => x.string);
  if (!strs.length) return issues;
  const nothing = strs.every(x => x.string === 'nothing');
  const one = { title: nothing ? 'Some panels made nothing today' : 'Some panels are making less than usual',
    todo: nothing ? 'Check the breaker or isolator for your panels.' : 'Check for shade, dirt or a tripped breaker.', since: nothing ? '' : 'Today' };
  let placed = false;
  return issues.flatMap(x => !x.string ? [x] : placed ? [] : (placed = true, [one]));
}

// Simple (SOLAR-397): a tile per part, its figure, one line of what it is doing, and a small
// chart of today under it. Panels, battery and grid from our own minute readings; inverter
// heat from SunSynk's inverter history, which the poller fetches every ten minutes (SOLAR-398).

// A day sparkline: `vals` are [minute, value | null] pairs across 0 to 1440, drawn into a box
// that stretches with the tile. `stroke` is a colour or a heat gradient (`heat`).
function EqSpark({ vals, lo, hi, stroke, fill, heat, outages }) {
  const gid = React.useId().replace(/:/g, '');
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
    : st.quiet.length ? ['stale', 'Not all reporting']
    : alerts.length ? ['warn', 'Needs a look']
    : st.night ? ['ok', 'Resting for the night']
    : ['ok', 'Working'];
  const pvVals = pts.map(p => [p.t, p.pv == null ? null : Math.max(0, p.pv)]);
  const pvMax = Math.max(500, ...pvVals.map(v => v[1] || 0));
  // ---- battery ----
  const battState = st.ps.none ? NONE : st.allQuiet ? QUIET : st.battStale ? ['stale', last(st.battAt)]
    : st.hot || st.badSensor ? ['warn', 'Needs a look']
    : ['ok', BATT_WORD[a.battState] || 'Not known'];
  const battSub = st.battStale ? null : [a.battState === 'discharging' ? fmtPower(a.battPower) + ' out' : a.battState === 'charging' ? fmtPower(a.battPower) + ' in' : null,
    st.battTemp != null ? Math.round(st.battTemp) + ' °C' : null].filter(Boolean).join(' · ');
  // ---- inverters: the warmest one now, and the warmest of them through the day ----
  const n = st.invs.length, live = n - st.quiet.length;
  // before the first reading nothing is known to be on (SOLAR-622)
  const invState = st.ps.none ? NONE : !st.quiet.length ? ['ok', n === 1 ? 'On' : n === 2 ? 'Both on' : 'All on']
    : st.allQuiet ? QUIET
    : ['warn', live + ' of ' + n + ' reporting'];
  const temps = Object.values(st.invT);
  const warm = temps.length ? temps.reduce((x, y) => (y.ac > x.ac ? y : x)) : null;
  const hot = temps.some(t => t.ac > EQ_HOT_AC || (t.dc != null && t.dc > EQ_HOT_DC));
  // the house's use, as Live and Home show it; output_w also counts what goes to the grid (SOLAR-675)
  const out = st.invs.filter(i => !st.quiet.includes(i)).reduce((s, i) => s + (i.load || 0), 0);
  // no temperature yet today (it comes every six hours): the power to the house is the figure, not a dash (SOLAR-407)
  const outParts = !warm && !st.allQuiet && !st.ps.none ? fmtPowerParts(out) : null;
  const heatVals = Array.from({ length: DAY_LAST + 1 }, (_, i) => {
    const vs = rows.map(r => r.points[i] && r.points[i].ac).filter(v => v != null);
    return [i * 5, vs.length ? Math.max(...vs) : null];
  });
  // ---- grid: voltage now, and any time off today, from our own minute readings (SOLAR-398) ----
  const liveInv = st.invs.filter(i => !st.quiet.includes(i));
  const volt = liveInv.map(i => i.gridVolt).find(v => v > 50) || null;
  const gb = (gridDay && gridDay.buckets) || [];
  // the band is the server's minutes, as on the Grid tab (SOLAR-421, G2)
  const outages = gridOffRuns(gb);
  const offMin = gridOffMinutes(gridDay) || 0;
  const gridState = st.allQuiet ? QUIET : a.gridPresent == null ? ['stale', 'Not known']
    : a.gridPresent ? ['ok', 'On'] : ['warn', 'Off'];
  const vVals = gb.map(b => [b.i * 5, b.v]);
  return (
    <div className="eq-tiles">
      <EqTile label="Solar panels" state={pvState} value={st.pvParts[0]} unit={st.pvParts[1]} color={CC.pv} stale={st.allQuiet}
        sub={st.allQuiet ? st.pvSub : st.pvSub + (a.pvNow > 0 ? ' · now ' + fmtPower(a.pvNow) : '')}
        spark={pvVals.length > 1 && <EqSpark vals={pvVals} lo={0} hi={pvMax} stroke={CC.pv} fill={CC.pv} />} />
      {st.hasBatt && <EqTile label="Battery" state={battState} value={a.battSoc ?? '—'} unit={a.battSoc != null ? '%' : null} color={CC.batt} stale={st.battStale || st.allQuiet}
        sub={battSub} spark={pts.some(p => p.soc != null) && <EqSpark vals={pts.map(p => [p.t, p.soc])} lo={0} hi={100} stroke={CC.batt} />} />}
      <EqTile label={n === 1 ? 'Inverter' : 'Inverters'} state={hot && !st.allQuiet ? ['warn', 'Running hot'] : invState}
        value={warm ? Math.round(warm.ac) : outParts ? outParts[0] : '—'} unit={warm ? ' °C' : outParts ? outParts[1] : null} stale={st.allQuiet}
        sub={outParts ? 'to the house now' : [warm && (n > 1 ? 'warmest at ' : 'at ') + HM(warm.at), !st.allQuiet && !st.ps.none && fmtPower(out) + ' to the house'].filter(Boolean).join(' · ')}
        spark={heatVals.some(v => v[1] != null) && <EqSpark vals={heatVals} lo={30} hi={70} heat={EQ_HOT_AC} />} />
      {st.hasGrid && <EqTile label="Grid" state={gridState} value={volt ? Math.round(volt) : '—'} unit={volt ? ' V' : null} color={CC.grid} stale={st.allQuiet || !volt}
        sub={gb.length ? (offMin ? 'Off ' + fmtDuration(offMin) + ' today' : 'No outage today') : null}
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
            const down = st.quiet.includes(inv); // its column reads dashes; the Inverters card says why
            return <th key={inv.sn} scope="col" className={down ? 'down' : undefined}>{invName(inv)}</th>;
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

const eqVolts = v => v != null && v > 0 ? Math.round(v) + ' V' : null;
const eqReadAt = (inv, now) => inv.readAt ? readAgo(inv.readAt, now) : '—';

// Solar panels: today's total, then each inverter's solar now, each string's yield with its
// live volts and amps, today and since installed. A string well below its usual share is red.
function EqPanelsCard({ st, snap, health, now }) {
  const v = st.verdict;
  const hi = (health && health.inverters) || [];
  const invs = snap.inverters;
  const down = inv => st.quiet.includes(inv);
  const nos = [...new Set(invs.flatMap(inv => {
    const h = hi.find(x => x.sn === inv.sn);
    return (h ? h.strings.map(s => s.no) : []).concat((inv.strings || []).map(s => s.no));
  }))].sort((x, y) => x - y);
  const compared = v && (v.state === 'normal' || v.state === 'alert' || v.state === 'resting');
  const stringCell = (inv, no) => {
    const h = hi.find(x => x.sn === inv.sn);
    const hs = h && h.strings.find(s => s.no === no);
    const live = (inv.strings || []).find(s => s.no === no);
    if (!hs && !live) return null;
    if (down(inv)) return { v: '—' };
    const kwh = hs ? hs.todayKwh || 0 : live.today;
    const sub = live && live.v > 0 ? Math.round(live.v) + ' V · ' + (live.i || 0).toFixed(1) + ' A' : null;
    const alert = v && v.state === 'alert' && v.alerts.find(x => x.inv.sn === inv.sn && x.no === no);
    if (!alert) return { v: fmtKwh(kwh), sub };
    const multi = h.strings.length >= 2;
    const share = multi ? hs.usualInvShare : hs.usualPlantShare;
    const usual = compared && share != null ? share * (multi ? h.strings.reduce((n, s) => n + (s.todayKwh || 0), 0) : health.todayKwh) : null;
    return { v: fmtKwh(kwh), cls: 'bad', sub: alert.kind === 'nothing' ? 'Made nothing today' : usual != null ? 'Usually ' + fmtKwh(usual) + ' by now' : 'Less than usual' };
  };
  const toGo = PANELS_MIN_DAYS - ((health && health.historyDays) || 0);
  const note = v && {
    learning: 'String checks start in ' + toGo + (toGo === 1 ? ' day.' : ' days.'),
    early: 'Strings are checked once the panels have made ' + PANELS_MIN_KWH + ' kWh today.',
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
    rows.push(['Now', a.battState === 'discharging' ? 'Powering the house at ' + fmtPower(a.battPower) : a.battState === 'charging' ? 'Charging at ' + fmtPower(a.battPower) : BATT_WORD[a.battState] || 'Not known']);
    if (cap > 0 && a.battSoc != null) rows.push(['Stored', kwhPair(a.battSoc * cap / 100, cap, ' of ')]);
    if (a.battVoltage > 0) rows.push(['Voltage · current', a.battVoltage.toFixed(1) + ' V · ' + Math.abs(a.battCurrent || 0).toFixed(1) + ' A']);
    if (st.badSensor) rows.push(['Temperature', 'Sensor not reading', true]);
    else if (st.battTemp != null) rows.push(['Temperature', Math.round(st.battTemp) + ' °C' + (st.battTemp > 45 ? ', hot' : st.battTemp < 5 ? ', cold' : ''), st.battTemp > 45]);
  }
  if (!st.battStale) rows.push(['In · out today', kwhPair(a.battChgToday, a.battDischgToday, ' · ')]);
  // each figure keeps its unit on its line when the row wraps (SOLAR-411)
  const nb = s => String(s).replace(/ /g, NBSP);
  if (a.battChgTotal > 0) rows.push(['In · out since installed', nb(fmtEnergySmart(a.battChgTotal)) + ' · ' + nb(fmtEnergySmart(a.battDischgTotal))]);
  const modules = st.shared ? Math.max(0, ...st.withBatt.map(i => i.numberOfBatteries || 0)) : st.withBatt.reduce((n, i) => n + (i.numberOfBatteries || 0), 0);
  // each pack under the inverter that reads its sensor: the slaves on a shared pack read -100.
  // One whose answer came back empty this minute is likely it, so it keeps the pack.
  const packInv = st.withBatt.find(i => cleanTemp(i.battTemp) != null) || st.withBatt.find(i => i.battSoc == null) || st.withBatt[0];
  const packLine = (soc, volt, t) => [soc != null ? soc + '%' : '—', volt != null ? volt.toFixed(1) + ' V' : '—', t != null ? Math.round(t) + ' °C' : '—'].join(' · ');
  // a second bank on an inverter is a pack of its own (SOLAR-632)
  const packInvs = st.shared ? [packInv].filter(Boolean) : st.withBatt;
  const packs = packInvs.reduce((n, i) => n + (i.bank2 ? 2 : 1), 0);
  // the big % is the first bank's: with one inverter's two banks it says so and gives the other
  const bank2 = packInvs.length === 1 && packInvs[0].bank2;
  const more = [];
  packInvs.forEach((inv, k, all) => {
    const name = all.length > 1 ? invName(inv) + ', pack' : 'Pack';
    more.push([inv.bank2 ? name + ' 1' : name, packLine(inv.battSoc, inv.battVolt, cleanTemp(inv.battTemp))]);
    if (inv.bank2) more.push([name + ' 2', packLine(inv.bank2.soc, inv.bank2.voltage, cleanTemp(inv.bank2.temperature))]);
  });
  const ah = st.shared ? Math.max(0, ...st.withBatt.map(i => i.battCap || 0)) : st.withBatt.reduce((n, i) => n + (i.battCap || 0), 0);
  if (ah > 0) more.push(['Capacity', Math.round(ah) + ' Ah']);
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
  const rows = [
    ['State', invs.map(inv => st.ps.none ? { v: 'No reading yet' } : down(inv) ? { v: 'Not reporting', cls: 'warn', sub: inv.readAt ? 'Since ' + readAgo(inv.readAt, now) : null }
      : { v: 'On', sub: 'Read ' + eqReadAt(inv, now) })],
    ['To the house now', invs.map(inv => ({ v: down(inv) ? '—' : fmtPower(inv.load) }))],
    ['Temperature', invs.map(inv => {
      const t = st.invT[inv.sn];
      if (!t) return { v: '—' };
      const hot = t.ac > EQ_HOT_AC || (t.dc != null && t.dc > EQ_HOT_DC);
      return { v: Math.round(t.ac) + ' °C', cls: hot ? 'bad' : undefined,
        sub: (t.dc != null ? 'DC side ' + Math.round(t.dc) + ' °C, ' : '') + 'at ' + HM(t.at) };
    })],
    ['Home use today', invs.map(inv => ({ v: down(inv) && st.pvParts[0] === '—' ? '—' : fmtKwh(inv.loadToday) }))],
    ['Model', invs.map(inv => ({ v: inv.model, cls: 'wrap' }))],
    ['Firmware', invs.map(inv => ({ v: inv.soft }))],
  ];
  // per inverter when there are several, so each row says whose it is
  const each = (label, f) => invs.map(inv => [invs.length > 1 ? invName(inv) + ', ' + label.toLowerCase() : label, f(inv)]);
  const more = [
    ...each('Serial number', inv => inv.sn),
    ...each('Wi-Fi dongle', inv => inv.gsn !== '—' ? inv.gsn : null),
    ...each('Screen firmware', inv => inv.hmi !== '—' ? inv.hmi : null),
    ...each('Output voltage', inv => down(inv) ? null : inv.phases.map(p => eqVolts(p.volt)).filter(Boolean).join(' · ') || null),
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
  const live = st.invs.filter(inv => !st.quiet.includes(inv));
  const volts = inv => inv.gridVolts.map(eqVolts).filter(Boolean).join(' · ') || eqVolts(inv.gridVolt) || '—';
  const rows = [['Grid', st.allQuiet || a.gridPresent == null ? '—' : a.gridPresent ? 'On' : 'Off', a.gridPresent === false]];
  if (live.length === 1) rows.push(['Voltage', volts(live[0])]);
  else live.forEach(inv => rows.push([invName(inv) + ', voltage', volts(inv)]));
  rows.push(['Frequency', !st.allQuiet && a.gridFreq > 0 ? a.gridFreq.toFixed(2) + ' Hz' : '—']);
  if (!st.allQuiet && a.gridPf > 0) rows.push(['Power factor', a.gridPf.toFixed(2)]);
  return (
    <Card className="eq-card">
      <SectionTitle>GRID SUPPLY</SectionTitle>
      <dl className="eq-rows">
        {rows.map(([l, val, bad]) => <div key={l}><dt>{l}</dt><dd className={'mono' + (bad ? ' bad' : '')}>{val}</dd></div>)}
      </dl>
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
        <InverterHistoryChart kind="temp" refreshKey={refreshKey} />
      </Card>
      {/* The supply over a day: voltage at each inverter's AC terminal and the grid's frequency,
          from SunSynk's history (two months back). A blackout shows as a shaded band; the
          terminal keeps reading the inverter's own 230 V then, so only the 0 Hz gives it away.
          Off-grid, the inverter's own output takes its place. */}
      <Card className="chart-card">
        {/* not "Grid supply" again: the card above has that name (SOLAR-407) */}
        <SectionTitle>{st.hasGrid ? 'VOLTAGE' : 'OUTPUT'}</SectionTitle>
        <InverterHistoryChart kind={st.hasGrid ? 'ac' : 'output'} refreshKey={refreshKey} />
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
    fetchInverters().then(keep).catch((e) => isStale(e) || keep([]));
  };
  React.useEffect(loadList, [refreshKey]);
  useUpdates(loadList);
  // Panels: today's share of each string against its usual share by this time (0076). Asked on
  // open, on refresh, on coming back and with the store's update every 10 minutes; the shares move slowly.
  const [health, setHealth] = React.useState(null);
  const healthAt = React.useRef(0);
  const loadHealth = () => { healthAt.current = Date.now(); fetchStringHealth().then(setHealth).catch((e) => isStale(e) || setHealth(false)); };
  React.useEffect(loadHealth, [refreshKey]);
  useUpdates((w) => { if (w.wake || Date.now() - healthAt.current >= 600000) loadHealth(); });
  // Today's temperatures: the same answer the Temperature chart asks for, shared, so no extra call
  // (each with its day, so the plant's midnight never shows yesterday's as today's, SOLAR-769)
  const [histGot, setHist] = React.useState(null);
  const hist = histGot && histGot.day === plantDayNow() ? histGot.rows : null;
  const [gridGot, setGridDay] = React.useState(null); // today's grid from our own readings (SOLAR-398)
  React.useEffect(() => {
    let alive = true;
    const day = plantDayNow();
    fetchInverterHistory(day, refreshKey).then(r => { if (alive) setHist({ day, rows: r }); }).catch(() => {});
    fetchGridToday(refreshKey).then(r => { if (alive) setGridDay(r); }).catch(() => {});
    return () => { alive = false; };
  }, [refreshKey, plantDayNow()]);
  // Simple or Detailed is this viewer's own choice, kept across visits
  const [view, setView] = React.useState(() => { try { return localStorage.getItem('synsynk.eqView') === 'detailed' ? 'detailed' : 'simple'; } catch (e) { return 'simple'; } });
  const pickView = (v) => { setView(v); try { localStorage.setItem('synsynk.eqView', v); } catch (e) {} };

  const gridDay = gridGot && gridGot.day === plantDayNow() ? gridGot : null;
  const temps = React.useMemo(() => invTemps(hist), [hist]);
  const mine = list && list.p === window.CURRENT_PLANT ? list.l : null;
  const snap = React.useMemo(() => mine == null ? null : withInverters(plant, mine), [plant, mine]);
  if (!snap) return <InvertersSkeleton />;
  const st = equipmentState(snap, health, now, temps);
  const simple = view === 'simple';
  const issues = simple ? simpleIssues(st.issues) : st.issues;
  const n = issues.length;
  // no problem found, but the plant isn't live: say what the header says, not that all is well (SOLAR-601)
  const late = n === 0 && (st.ps.status === 'delayed' || st.ps.status === 'offline');
  const head = st.ps.none && n === 0 ? 'No reading yet' : st.ps.waiting && n === 0 ? 'Reconnected' : late ? 'No new reading yet'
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
        <div className={'eq-head ' + (n ? 'bad' : st.ps.waiting || st.ps.none ? 'wait' : late ? 'warn' : 'ok')}>{head}</div>
        {n === 0 && st.ps.none && <div className="eq-head-sub">Waiting for the first reading.</div>}
        {n === 0 && st.lastAt && <div className="eq-head-sub">{st.ps.waiting ? 'Waiting for the first reading. ' : ''}Last reading {fmtAgo(new Date(st.lastAt), now)}</div>}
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
        : <EquipmentDetailed st={st} snap={snap} health={health} now={now} refreshKey={refreshKey} />}
    </div>
  );
}

// The shape to hold while the first snapshot is on its way. Trends and Settings never wait
// on one — App draws those for real — so they have no skeleton here.
function TabSkeleton({ tab, cfg }) {
  return tab === 'solar' || tab === 'home' || tab === 'grid' ? <EnergySkeleton tab={tab} />
    : tab === 'inverters' ? <InvertersSkeleton />
    : <LiveSkeleton cfg={cfg} />;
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

// A plant under its login: the name, then its switch or state (children). off: greyed, not collecting.
function PlantLine({ name, off, children }) {
  return (
    <div className={'login-plant' + (off ? ' off' : '')}>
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
    <SettingsSection id="plan" title={AT.billing.planHead} bare>
      <PlanCard title={<Skeleton w={110} h={20} r={6} />} sub={<Skeleton w={150} h={22} r={6} />} hidden
        action={<Skeleton w={112} h={34} r={9} />}>
        <Skeleton w={280} h={12} r={5} style={{ marginTop: 14, maxWidth: '100%' }} />
      </PlanCard>
    </SettingsSection>
  );
  const running = acct.state === 'active' || acct.state === 'past_due';
  const note = acct.state === 'past_due' ? AT.pastDueNote(acct) : AT.owedNote(acct);
  // a word beside the name for a booked end; a failed payment says so once, in its note
  const word = acct.cancel_at ? ['warn', 'Ending'] : null;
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
  return (
    <SettingsSection id="plan" title={AT.billing.planHead} bare>
      <PlanCard title={<>{AT.planTitle(acct)}{word && <span className={'conn-status ' + word[0]}>{word[1]}</span>}</>}
        sub={AT.planPrice(acct)}
        action={acct.state === 'past_due' ? null   // every plan change is refused while unpaid
          : running ? <button type="button" className="ghost-btn" onClick={onPlans}>{AT.billing.changePlan}</button>
          : acct.state !== 'active' && !acct.owed_minor && <button type="button" className="save-btn" onClick={onPlans}>{AT.billing.seePlans}</button>}>
        {acct.state !== 'past_due' && AT.planStatus(acct) && (!booked || acct.booked) && <div className="plan-meta plan-when">{AT.planStatus(acct)}</div>}
        {acct.state !== 'none' && acct.state !== 'ended' && <div className="plan-meta">{AT.placesLine(acct)}</div>}
        {acct.state === 'ended' && !AT.planLink.waiting(acct) && acct.history_kept_until && <div className="plan-meta">{AT.payScreen(acct)?.body}</div>}
        {note && (
          <PlanNote tone={acct.past_due_reason === 'checking' ? 'warn' : 'bad'} acts={note.button && <button type="button" className="save-btn" onClick={() => settlePayment(acct.due_bill?.id)}>{note.button}</button>}>
            {note.text}
          </PlanNote>
        )}
        {must && (
          <PlanNote tone="warn" acts={<button type="button" className="save-btn" onClick={() => setChoosing(true)}>{must.button}</button>}>{must.body}</PlanNote>
        )}
        {booked && (
          <PlanNote tone="warn" acts={<button type="button" className="ghost-btn" disabled={busy} aria-busy={busy} onClick={undo}>{booked.button}</button>}>
            {booked.text}
          </PlanNote>
        )}
        {choosing && <ChooseDialog acct={acct} from="billing" onDone={() => setChoosing(false)} />}
      </PlanCard>
    </SettingsSection>
  );
}

// One card of Billing's Plan section: its title top left, its control top right, the rest under them.
// hidden: a loading outline.
// sub: the price, under the name.
function PlanCard({ title, sub, action, hidden, children }) {
  return (
    <div className="sset" aria-hidden={hidden || undefined}>
      <div className="sset-body">
        <div className="plan-head">
          <div className="plan-id"><div className="plan-name">{title}</div>{sub && <div className="plan-price">{sub}</div>}</div>
          {action && <div className="plan-acts">{action}</div>}
        </div>
        {children}
      </div>
    </div>
  );
}

// A tinted note in the Plan card, its text left and its buttons right, as billing pages show a
// scheduled change or a failed payment (SOLAR-512). tone: 'warn' | 'bad'.
function PlanNote({ tone, acts, children }) {
  return (
    <div className={'plan-note ' + tone}>
      <div className="plan-note-t">{children}</div>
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
  if (!acct || (!acct.card && !acct.had_plan)) return null;
  // a card refused for good stays on show, marked as one we can't charge
  const c = acct.card || acct.refused_card;
  const label = cardAction(acct);
  const action = label && (
    <BusyButton className="ghost-btn" busy={busy} busyText={AT.pay.opening}
            onClick={async () => { setBusy(true); await changeCard(); setBusy(false); }}>{label}</BusyButton>
  );
  return (
    <SettingsSection id="payments" title={AT.billing.cardHead}>
      {c ? <SettingRow lead={<CardLogo brand={c.card_type} />} label={AT.cardLine(acct, c)} note={AT.cardSub(acct)} action={action} />
        : action ? <SettingRow label={AT.billing.noCard} action={action} />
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
      <table className="pay-table">
        <tbody>
          {acct.bills.map(b => {
            const r = AT.billRow(acct, b);
            return (
              <tr key={b.id}>
                {/* on a phone the plan goes under the date */}
                <td>{r.when}<span className="pay-what-sub">{r.what}</span></td>
                <td className="pay-what">{r.what}</td>
                <td className="mono">{r.amount}</td>
                <td>{r.note}</td>
              </tr>
            );
          })}
        </tbody>
      </table>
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
    <SettingsSection id="cancel" title={AT.billing.cancelHead}>
      <SettingRow label={AT.billing.cancelPlan}
        action={<button type="button" className="danger-btn" disabled={busy || asking} onClick={() => setAsking(true)}>{AT.billing.cancelButton}</button>} />
      {asking && (
        <ConfirmCard modal title={t.title} action={t.button} cancelLabel={t.keep} busy={busy} onConfirm={go} onCancel={() => setAsking(false)}>
          <div className="pay-review-box cancel-steps">{t.steps.map(([k, v]) => <div key={k}><b>{k}</b>{v}</div>)}</div>
        </ConfirmCard>
      )}
    </SettingsSection>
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

// The plans pop-up: Home and Family side by side with a monthly/yearly switch, priced for this
// account (a running plan keeps its launch price). "Fits your plants" counts every linked plant.
// A first plan, a restart and an upgrade ask for the final plant choice, then pay. A smaller
// plan asks which plants it keeps, then is booked for the billing date.
function PlansDialog({ acct, onClose }) {
  const { useState, useEffect } = React;
  const running = planRunning(acct);
  const [view, setView] = useState(() => (running ? acct.interval : 'year'));
  const [pick, setPick] = useState(null);   // { row, mode: 'checkout' | 'keep' }
  const [busy, setBusy] = useState(false);
  useEffect(() => { window.track('plan_page_shown', { state: acct?.state }); }, []);
  // the website's pricing named a plan: its pick opens once the state is here
  useEffect(() => {
    if (!acct || running) return;
    const want = takeWantPlan();
    const row = want && acct.prices.find(p => p.plan === want.plan && p.interval === want.period);
    if (row) { setView(row.interval); window.track('website_plan_done', { plan: row.plan, period: row.interval }); choose(row); }
  }, [!!acct]);
  const pop = (body) => <Dialog size="wide" label={AT.plans.title} busy={busy} onClose={() => !busy && onClose()}>{body}</Dialog>;
  if (!acct) return pop(
    <div className="settings-page plan-pop">
      <div className="page-head"><h1>{AT.plans.title}</h1></div>
      <div className="plan-grid plan-cards" aria-hidden="true">{[0, 1].map(i => <Skeleton key={i} h={180} r={14} />)}</div>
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
  return pop(
    <div className="settings-page plan-pop">
      <div className="page-head"><h1>{AT.plans.title}</h1></div>
      <Segmented size="sm" className="plan-period" label={AT.plans.title} value={view} onChange={setView}
                 options={[{ value: 'month', label: AT.plans.monthly }, { value: 'year', label: AT.plans.yearly }]} />
      <div className="plan-grid plan-cards">
        {rows.map(row => {
          const c = AT.planCard(acct, row);
          return (
            <div key={row.plan} className={'pw-plan' + (c.current ? ' plan-mine' : '') + (c.fits ? ' plan-fit' : '')}>
              <div className="plan-band">{c.fits ? AT.plans.fits : ''}</div>
              <div className="pw-name"><span className="plan-ico"><Icon id={row.places > 2 ? 'homes' : 'home'} /></span>{c.name}</div>
              <div className="pw-price">{c.was && <s className="pw-was">{c.was}</s>}<b>{c.price}</b>{' ' + c.per}</div>
              {c.offer && <p className="plan-bill plan-offer-ln">{c.offer}</p>}
              <div className="plan-count"><Icon id="panel" />{c.places}</div>
              <ul className="plan-feats">{AT.plans.feats.map(f => <li key={f}><Icon id="tick" />{f}</li>)}</ul>
              <div className="plan-act">{c.button
                ? <button type="button" className={c.fits || running ? 'save-btn' : 'ghost-btn'} disabled={busy} onClick={() => choose(row)}>{c.button}</button>
                : <button type="button" className="ghost-btn" disabled>{AT.plans.current}</button>}</div>
            </div>
          );
        })}
      </div>
      {pick && <ChooseDialog acct={acct} mode={pick.mode === 'book' ? 'keep' : pick.mode} plan={{ name: pick.row.name, places: pick.row.places }} from="plans" onDone={picked} />}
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
      <button type="button" className="login-manage" aria-haspopup="menu" aria-expanded={open} aria-label={'Manage ' + email}
              disabled={busy} aria-busy={busy} onClick={() => setOpen(o => !o)}>
        Manage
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
    setMode(null); onChanged && onChanged(linked, wasAdding);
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
  const ds = usePlantStore();
  const brandOf = (ps) => ps.map(p => String(ds.plant) === String(p.plant_id) ? ds.snap?.state?.brand : ds.states?.[p.plant_id]?.state?.brand).find(Boolean);
  const [choosing, setChoosing] = useState(false);
  // How each running plant is doing, in the plant menu's words (StatusPill), asked again as the logins change
  React.useEffect(() => { requestStates(); }, [accounts]);
  // A plant: a panel, its name, then its state in a word (StatusPill). Locked: a lock and the
  // word. Up for deletion on a date: that, and Keep.
  const plantRow = (p, shared, ok) => {
    const ps = stateOf(p.plant_id);
    const tag = acct && ps ? AT.plantTag(acct, ps) : null, kept = acct && ps ? AT.plantKept(acct, ps) : null;
    const name = plantLabel(p);
    return (
      <PlantLine key={p.plant_id} name={<><Icon id="panel" />{name}</>} off={!ps?.read_now}>
        {/* gone from SunSynk: the owner removed the share (SOLAR-310), or the login no longer lists it */}
        {p.share_gone ? <span className="pm-state status-offline">{shared ? 'Share removed' : 'Not in SunSynk'}</span>
          : kept ? <span className="pm-state status-delayed">{kept}</span>
          : tag === 'Locked' || tag === AT.planNeeded ? <span className="pm-state"><LockIcon />{tag}</span>
          : tag ? <span className={'pm-state' + (tag === 'Sign-in stopped' ? ' status-offline' : '')}>{tag}</span>
          /* a login that stopped says so once, on its own line above */
          : !ok && !shared ? null
          : <StatusPill id={p.plant_id} />}
      </PlantLine>
    );
  };
  // Choose plants opens the one pop-up every change of chosen plants goes through; the count
  // is chosen plants out of the places, in the catalog's words.
  const title = <>Plants{acct && acct.may_choose && acct.state !== 'none' && <span className="sset-count">{AT.placesLine(acct)}</span>}</>;
  return (
    <SettingsSection id="connection" title={title} head={head}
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
        <SettingRow label="Couldn’t load your logins" note={NBSP}
          action={<BusyButton className="ghost-btn" onClick={retry} busy={checking} busyText="Checking…">Try again</BusyButton>} />
      ) : !live.length ? (
        <div className="field-note">No login connected.</div>
      ) : (
        // One full-width card, laid out as Notifications (SOLAR-377): each login a small grey
        // heading with Reconnect and Manage at its right, its plants under it.
        // Its state shows only when it needs something.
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
            return (
              <div key={acc.account_id} className={'login-grp plant-logins' +(leaving === acc.account_id ? ' leaving' : '')}>
                <div className="login-line">
                  <div className="login-who">
                    {/* a narrow card breaks a long email after the @, not mid-word */}
                    <span className="login-email">{at ? <>{who.slice(0, at)}<wbr />{who.slice(at)}</> : who}</span>
                    {word && <Tip className={'login-state ' + word[1]} text={acc.last_ok_at ? 'Last reading ' + ago(acc) : null}>{word[0]}</Tip>}
                  </div>
                  {!ok && !shared && mode !== acc.account_id && <button type="button" className="ghost-btn login-fix" onClick={() => setMode(acc.account_id)}>Reconnect</button>}
                  <LoginMenu email={who} busy={busy === acc.account_id} removeLabel={shared ? 'Remove plants' : undefined}
                    onPassword={ok && !shared ? () => setMode(acc.account_id) : null}
                    onRemove={() => setConfirming(acc.account_id)} />
                </div>
                {mode === acc.account_id && (
                  <LinkDialog title={ok ? 'Change SunSynk password' : 'Reconnect'} relink changing={ok}
                    initialUsername={acc.username} onLinked={changed} onCancel={() => setMode(null)} />
                )}
                {confirming === acc.account_id && (
                  <ConfirmCard modal
                    title={<>Remove <b>{who}</b>?</>}
                    action={shared ? 'Remove plants' : 'Remove login'} onConfirm={() => remove(acc)} onCancel={() => setConfirming(null)}>
                    {removeText(acc)}{removeList(acc)}
                  </ConfirmCard>
                )}
                {plants.length ? plants.map(p => plantRow(p, shared, ok)) : <div className="conn-meta">No plant shared with this login.</div>}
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
function PlantSections({ me, plantId, onSaved, onDirty, switchBlocked }) {
  const { useState, useEffect } = React;
  const plant = (me?.plants || []).find(p => p.id === plantId) || (me?.plants || [])[0];
  const cfg = plant?.config || {};
  // Battery and panels open on By size when rows are saved (battery_groups, panel_groups),
  // else on Total.
  const fromCfg = (c) => {
    const t = cfgFields(c);
    return { rate: t.rate, grid: usesGrid(c || {}), res: t.reserve, bMode: t.bGroups ? 'rows' : 'total', bTot: t.size, bRows: rowsFrom(t.bGroups, 'kwh'),
      pMode: t.groups ? 'rows' : 'total', pTot: t.panels, pRows: rowsFrom(t.groups) };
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
  // An empty reserve keeps what is stored (the 20 stand-in, until the owner sets one).
  const resOk = f.res === '' || wholeNum(f.res, 0, 50) || n(f.res) === (cfg.battery_reserve_pct ?? 20);
  // What Save sends: the way on screen for battery and panels, empty meaning none
  /** @type {Record<string, any>} */
  const patch = {
    tariff_import: f.rate === '' ? 0 : n(f.rate),
    battery_reserve_pct: f.res === '' ? (cfg.battery_reserve_pct ?? 20) : n(f.res),
    ...sumPatch('size', batt, f.bMode),
    ...sumPatch('panels', pan, f.pMode),
    // only a change is the owner's answer; untouched, the 24 h rule keeps deciding (G3)
    ...(f.grid !== usesGrid(cfg) ? { has_grid: f.grid } : {}),
  };
  const bad = { rate: !rateOk, res: !resOk, batt: !batt.ok, pan: !pan.ok };
  // Numbers are compared as numbers, not as typed: 12.60 over a stored 12.6 is not a change.
  // Switching Total and By size alone is not a change unless what would be saved differs.
  const groupsOf = (g) => JSON.stringify(Array.isArray(g) && g.length ? g.map(x => ({ count: Number(x.count), each: Number(x.watts ?? x.kwh) })) : null);
  const battMoved = patch.battery_kwh !== (cfg.battery_kwh ?? null) || groupsOf(patch.battery_groups) !== groupsOf(cfg.battery_groups);
  const dirty = Object.values(bad).some(Boolean) || 'has_grid' in patch
    || patch.tariff_import !== (cfg.tariff_import ?? 0) || battMoved
    || patch.battery_reserve_pct !== (cfg.battery_reserve_pct ?? 20) || patch.system_kwp !== (cfg.system_kwp ?? null)
    || groupsOf(patch.panel_groups) !== groupsOf(cfg.panel_groups);
  // App holds the plant still while there are unsaved changes; a switch asked for meanwhile
  // says so in the save bar until the changes are saved or discarded.
  useEffect(() => { onDirty && onDirty(dirty); }, [dirty]);
  useEffect(() => () => onDirty && onDirty(false), []);
  const [blocked, setBlocked] = useState(false);
  useEffect(() => { if (switchBlocked && dirty) setBlocked(true); }, [switchBlocked]);
  useEffect(() => { if (!dirty) setBlocked(false); }, [dirty]);

  // South Africa only, for now: no feed-in rate, currency or timezone to set. Those
  // columns keep what SunSynk reported at link time and are never sent from here.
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
    if (patch.tariff_import !== (cfg.tariff_import ?? 0)) said.push('rate R' + patch.tariff_import.toFixed(2) + ' a unit');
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
      <SettingsSection id="system" title="Your system">
        {['rate', 'grid', 'size', 'reserve', 'panels'].map(k => <React.Fragment key={k}>{row(STEPS[k].title, STEPS[k].how, k === 'size' || k === 'panels')}</React.Fragment>)}
      </SettingsSection>
    );
  }
  if (!plant) return <SettingsSection id="system" title="Your system"><div className="field-note">No plant connected yet.</div></SettingsSection>;
  const sym = moneySymbol ? moneySymbol() : (cfg.currency || '');
  const err = (on, text) => on && tried ? <p className="sset-err" role="alert">{text}</p> : null;
  return (
    <>
      {/* One section since SOLAR-250, in First steps' order: rate, battery, reserve, panels */}
      <SettingsSection id="system" title="Your system">
        {/* A unit is a kWh: it is what a South African bill calls one, so the rate is per unit */}
        <SettingRow className="sset-row" label={STEPS.rate.title} note={STEPS.rate.how} actionClass="conn-actions sset-one"
          action={<>
            <StepField value={f.rate} onChange={set('rate')} label="Electricity rate" pre={sym} unit="/unit" inputMode="decimal" ph={STEPS.rate.ph} invalid={tried && bad.rate} />
            {err(bad.rate, 'Enter a price, like 3.40.')}
          </>} />
        <SettingRow className="sset-row" label={STEPS.grid.title} note={STEPS.grid.how} actionClass="conn-actions sset-one"
          action={<Segmented size="sm" label={STEPS.grid.title} value={f.grid} onChange={set('grid')} options={YES_NO} />} />
        <SettingRow className="sset-row" label={STEPS.size.title} note={STEPS.size.how} actionClass="sset-sum"
          action={<>
            <SumBox kind="size" mode={f.bMode} onMode={set('bMode')} tot={f.bTot} onTot={set('bTot')} rows={f.bRows} onRows={set('bRows')} label="Battery size" />
            {err(bad.batt, f.bMode === 'total' ? 'Enter more than 0 kWh.' : 'Enter whole batteries and the kWh of one.')}
          </>} />
        <SettingRow className="sset-row" label={STEPS.reserve.title} note={STEPS.reserve.how} actionClass="conn-actions sset-one"
          action={<>
            <StepField value={f.res} onChange={set('res')} label="Reserve" unit="%" inputMode="numeric" ph={STEPS.reserve.ph} invalid={tried && bad.res} />
            {err(bad.res, 'Enter 0 to 50.')}
          </>} />
        <SettingRow className="sset-row" label={STEPS.panels.title} note={STEPS.panels.how} actionClass="sset-sum"
          action={<>
            <SumBox kind="panels" mode={f.pMode} onMode={set('pMode')} tot={f.pTot} onTot={set('pTot')} rows={f.pRows} onRows={set('pRows')} label="Solar panels" />
            {err(bad.pan, f.pMode === 'total' ? 'Enter more than 0 kW.' : 'Enter whole panels and 50 to 1000 W each.')}
          </>} />
      </SettingsSection>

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
        <CalIcon /><span className="pick-val day-face" style={blank ? { visibility: 'hidden' } : undefined}>{dayFace(value, todayStr)}</span>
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
  const [pickFrom, setFrom] = useState(null), [pickTo, setTo] = useState(null); // null: the last week
  const from = pickFrom ?? shiftDate(pickTo ?? today, -6), to = pickTo ?? today;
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
      // agg_minute holds the last 31 days; older days come from agg_5m.
      const minuteFrom = shiftDate(today, -30);
      const resolution = from >= minuteFrom ? 'minute' : to < minuteFrom ? '5min' : 'mixed';
      window.track('data_download_done', { days: days(from, to) + 1, resolution });
    } catch (ex) {
      toast('Couldn’t download. Try again.', { error: true });
    } finally {
      setBusy(false);
    }
  };

  // Plant on its own row, From and To under it, Download bottom right; on a phone they stack. The two calendars keep the
  // range in order and a year at most; a day with no readings is still a fine end.
  const field = (id, text, value, set, earliest, latest) => (
    <div className="dl-field">
      <label htmlFor={id} className="conn-meta">{text}</label>
      <DayField id={id} value={value} todayStr={today} earliest={earliest} latest={latest} bad={bad} blank={!known}
                onPick={(k) => { set(k); setBad(null); }} />
    </div>
  );
  const yearTo = shiftDate(from, 365);
  return (
    <SettingsSection id="download" title="Your data" note="A CSV file. Every minute for the last 31 days, every 5 minutes before that.">
      <div className="dl-row">
        {plants.length > 1 && (
          <div className="dl-field dl-plant">
            <label htmlFor="dl-plant" className="conn-meta">Plant</label>
            {/* which plant is on screen comes with api_me: until then the picker shimmers */}
            {!ready ? <Skeleton className="fs-in" w="" h={41} r={9} />
              : <PickMenu id="dl-plant" label="Plants" value={plant} onPick={setPlant}
                          options={plants.map(p => ({ value: p.id, label: plantLabel(p) }))} />}
          </div>
        )}
        {field('dl-from', 'From', from, setFrom, shiftDate(to, -365), to)}
        {field('dl-to', 'To', to, setTo, from, yearTo < today ? yearTo : today)}
      </div>
      {bad && <p className="sset-err" id="dl-err" role="alert">{bad}</p>}
      <div className="conn-form-actions">
        {/* api_me hasn't answered yet, so the plants it may read aren't known: the button's place shimmers */}
        {!known ? <Skeleton w={104} h={41} r={9} style={{ flex: 'none' }} />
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
      const toCancel = r.cancel && { label: 'Go to cancel plan', onClick: () => onBilling('cancel') };
      toast(r.text, { error: true, ...(toCancel && { action: toCancel }) });
    }
  };
  return (
    <SettingRow id="settings-delete" label="Delete account" note="Deletes your logins, settings and email choices."
      action={<BusyButton className="danger-btn" onClick={() => setConfirming(c => !c)} busy={busy} busyText="Deleting…" disabled={confirming && !blocked}>Delete</BusyButton>}>
      {/* Tapping Delete on a blocked account shows why, in place of the confirm (SOLAR-274) */}
      {/* a plan to cancel or a payment to settle first: said in a pop-up when Delete is pressed (SOLAR-292) */}
      {blocked && confirming && (
        <ConfirmCard modal danger={false} label={why.title} title={why.title} text={why.text}
          cancelLabel="Close" action={why.action}
          onConfirm={() => onBilling(why.to === 'cancel' ? 'cancel' : undefined)}
          onCancel={() => setConfirming(false)} />
      )}
      {!blocked && confirming && (
        <ConfirmCard modal title={<>Delete <b>{email || 'this account'}</b>?</>} text="Your plants’ history goes too, unless another account shares them. It cannot be undone."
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

// Notifications (SOLAR-402): one row per alert or report, one switch per way it can reach
// the user. A new way (a phone app, WhatsApp) is one more entry in NOTIF_CHANNELS: its
// switches table, the kinds it carries, and its fetch and save. The switches only stop
// that channel: every alert stays in the Notifications list (api_alerts). A tap saves at
// once and flips back if the save fails. "Reconnect needed" and account and billing
// emails have no switch. The footer of every report and alert email opens this
// (section=notifications).
const NOTIF_CHANNELS = [
  { id: 'email', label: 'Email', noun: 'email', kinds: EMAIL_KINDS, fetch: fetchEmailPrefs, save: saveEmailPref },
  // push_prefs are the account's: they apply on every device with pop-ups on
  { id: 'push', label: 'Pop-up', noun: 'pop-up', kinds: PUSH_KINDS, fetch: fetchPushPrefs, save: savePushPref },
];
const NOTIF_GROUPS = [
  { label: 'Alerts', rows: [
    ['grid', 'Grid'],
    ['battery', 'Battery', 'Hot or uneven'],
    ['panels', 'Panels', 'A string stops'],
    ['readings', 'Readings', 'No data for 60 min'],
    ['sunsynk', 'SunSynk', 'SunSynk is down']] },
  { label: 'Reports', rows: [
    ['weekly', 'Weekly'],
    ['monthly', 'Monthly'],
    ['yearly', 'Yearly']] },
];
// Rows outside a group, shown open, and outside All. reminders: every email that offers a
// plan, the one its Unsubscribe link turns off (SOLAR-569).
const NOTIF_SINGLE = [['reminders', 'Offers and reminders', 'About your plan']];
function NotificationsSection({ userId, head }) {
  const { useState, useEffect } = React;
  // each channel's switches, by channel id; null while on its way
  const [prefs, setPrefs] = useState({});
  const [failed, setFailed] = useState(false);
  // Pop-ups on this browser (SOLAR-244)
  const [push, setPush] = useState(null); // on | off | blocked | ios | none | asking
  const load = () => {
    setFailed(false);
    NOTIF_CHANNELS.forEach(ch => ch.fetch(userId).then(p => setPrefs(s => ({ ...s, [ch.id]: p }))).catch(() => setFailed(true)));
  };
  useEffect(() => { if (userId) load(); }, [userId]);
  useEffect(() => { pushState().then(setPush).catch(() => setPush('off')); }, []);
  // A save that works shows nothing more than the switch; one that fails names it in the
  // red toast (SOLAR-166).
  const flip = async (ch, kind, on, name) => {
    const set = (v) => setPrefs(s => ({ ...s, [ch.id]: { ...s[ch.id], [kind]: v } }));
    set(on);
    try { await ch.save(userId, kind, on); }
    catch { set(!on); toast('Couldn’t save ' + name + '. Try again.', { error: true }); }
  };
  const togglePush = async () => {
    const was = push;
    setPush('asking');
    try { setPush(await (was === 'on' ? pushTurnOff() : pushTurnOn())); }
    catch { setPush(was); toast('Couldn’t turn pop-ups ' + (was === 'on' ? 'off' : 'on') + '. Try again.', { error: true }); }
  };
  // While this browser's pop-ups aren't on, the Pop-up column reads off and can't be changed.
  const idle = (ch) => ch.id === 'push' && push !== 'on';
  // One switch per channel; an empty cell where the channel doesn't carry this kind.
  const cell = (ch, kind, label) => {
    if (!ch.kinds.includes(kind)) return <span key={ch.id} />;
    const p = prefs[ch.id];
    return <Switch key={ch.id} loading={!p || (ch.id === 'push' && push === null)} on={!idle(ch) && (!p || p[kind])}
                          disabled={idle(ch)} label={label + ' ' + ch.noun}
                          onChange={(on) => p && flip(ch, kind, on, label + ' ' + ch.noun)} />;
  };
  // A switch over several kinds (All, a group): on while any is on, and sets them all.
  const setCell = (ch, kinds, label) => {
    kinds = kinds.filter(k => ch.kinds.includes(k));
    if (!kinds.length) return <span key={ch.id} />;
    const p = prefs[ch.id];
    const anyOn = !p || kinds.some(k => p[k]);
    const name = label + ' ' + ch.noun + 's';
    return <Switch key={ch.id} loading={!p || (ch.id === 'push' && push === null)} on={!idle(ch) && anyOn}
                          disabled={idle(ch)} label={name}
                          onChange={() => p && kinds.forEach(k => { if (p[k] === anyOn) flip(ch, k, !anyOn, name.toLowerCase()); })} />;
  };
  const row = ([kind, label, hint]) => (
    <div key={kind} className="notif-row">
      <span className="toggle-text">
        <span className="toggle-label">{label}</span>
        {hint && <span className="toggle-hint">{hint}</span>}
      </span>
      {NOTIF_CHANNELS.map(ch => cell(ch, kind, label))}
    </div>
  );
  // Alerts and Reports fold open to their rows, as before SOLAR-402
  const [open, setOpen] = useState({});
  const cols = { '--notif-cols': NOTIF_CHANNELS.length };
  // This browser's switch, in the Pop-up column
  const pushRow = (sw) => (
    <div className="notif-row">
      <span className="toggle-text">
        <span className="toggle-label">Pop-ups</span>
      </span>
      {NOTIF_CHANNELS.map(ch => ch.id === 'push' ? <React.Fragment key={ch.id}>{sw}</React.Fragment> : <span key={ch.id} />)}
    </div>
  );
  return (
    <SettingsSection id="notifications" title="Notifications" head={head}
                     note="Every alert also stays under the bell.">
      {failed ? (
        <SettingRow label="Couldn’t load your notification settings" action={<button type="button" className="ghost-btn" onClick={load}>Try again</button>} />
      ) : (
        <div className="notif-table" style={cols}>
          <div className="notif-row notif-cols" aria-hidden="true">
            <span />
            {NOTIF_CHANNELS.map(ch => <span key={ch.id} className="notif-col">{ch.label}</span>)}
          </div>
          <div className="notif-row">
            <span className="toggle-text"><span className="toggle-label">All</span></span>
            {NOTIF_CHANNELS.map(ch => setCell(ch, NOTIF_GROUPS.flatMap(g => g.rows.map(([k]) => k)), 'All'))}
          </div>
          {NOTIF_GROUPS.map(g => (
            <div key={g.label} className="notif-group">
              <div className="notif-row">
                <button type="button" className="notif-open" aria-expanded={!!open[g.label]} aria-controls={'notif-' + g.label}
                        onClick={() => setOpen(o => ({ ...o, [g.label]: !o[g.label] }))}>
                  <Icon id="next" />
                  <span className="toggle-label">{g.label}</span>
                </button>
                {NOTIF_CHANNELS.map(ch => setCell(ch, g.rows.map(([k]) => k), g.label))}
              </div>
              <div id={'notif-' + g.label} className="notif-rows" role="group" aria-label={g.label} hidden={!open[g.label]}>
                {g.rows.map(row)}
              </div>
            </div>
          ))}
          {NOTIF_SINGLE.map(row)}
        </div>
      )}
      {/* This browser's pop-up state is still being read: its row, with the switch shimmering */}
      {push === null && (
        <div className="notif-push" style={cols} aria-hidden="true">
          <div className="notif-sub">On this browser</div>
          {pushRow(<Switch loading />)}
        </div>
      )}
      {push && push !== 'none' && (
        <div className={'notif-push ' + push} style={cols}>
          <div className="notif-sub">On this browser</div>
          {pushRow(<Switch on={push === 'on'} label="Pop-ups on this browser"
                                  onChange={() => push !== 'asking' && push !== 'ios' && togglePush()} />)}
          {push === 'blocked' && (
            <p className="notif-note warn">Pop-ups are blocked. Allow notifications for {location.host} in your browser’s site settings, then turn this on.</p>
          )}
          {push === 'ios' && (
            <p className="notif-note">On iPhone, pop-ups need the app on your Home Screen. In Safari, tap <b>Share</b>, then <b>Add to Home Screen</b>. iOS 16.4 or later.</p>
          )}
        </div>
      )}
    </SettingsSection>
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
  // A dead login marks Plants, as a failed payment marks Billing.
  const relink = live.some(a => a.status === 'needs_reconnect' && a.kind !== 'share');
  // a payment the bank is still answering needs nothing from the owner: no dot
  const dot = { billing: (acct?.state === 'past_due' && acct.past_due_reason !== 'checking') || !!acct?.must_choose, plants: relink };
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
              {dot[id] && <span className="dot" aria-label={id === 'billing' ? AT.accountAlert(acct, false) || 'Choose plants' : 'Reconnect a login'} />}
              <Icon id="next" className="set-chev" />
            </button>
          ))}</div>
        </nav>
        <div className="set-main">
          <button type="button" className="back-link set-back" onClick={() => onPage('prefs')}><Icon id="back" />Settings</button>
          {shown === 'account' && <AccountPage user={user} acct={acct} plants={onPlants} plantId={plantId} ready={!!me} onBilling={(section) => onPage('billing', section)} />}
          {shown === 'notifications' && <div className="settings-page"><NotificationsSection userId={user?.id} head /></div>}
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
          <SettingRow hidden label="Change password" note="Signs out your other devices." action={<Skeleton w={112} h={34} r={9} />} />
        )}
        <SettingRow label="Sign out" note="On this device." action={<SignOutButton className="ghost-btn" />} />
        <DeleteAccountRow email={email} acct={acct} onBilling={onBilling} />
      </SettingsSection>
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
        <div className="page-head"><h1>{!me ? <SkelLine w={180} h={22} /> : plant?.name || 'Plant settings'}</h1><p>Changes apply to everyone on this plant.</p></div>
        <PlantSections me={me} plantId={plantId} onSaved={onSaved} onDirty={onDirty} switchBlocked={switchBlocked} />
        <FirstStepsSection me={me} plantId={plantId} onSaved={onSaved} />
      </div>
    </SettingsFlash.Provider>
  );
}

export { todayAgg, DownloadSection, LiveTab, SolarTab, HomeTab, GridTab, InvertersTab, SettingsArea, PlantSettings, MiniStat, FsEnterIcon, TabSkeleton, useShownDay, dayShares, withLiveToday, trendWhen, TrendBadge };
