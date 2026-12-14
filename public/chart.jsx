// ============================================================================
// chart.jsx — <HistoryView/> : the day power graph.
//   • 5-minute power lines for Solar / Battery / Grid / Load, SOC on a right axis
//   • Series toggles, hover crosshair + exact-value tooltip
//   • Day picker: step prev/next or jump via the date field, back to the plant's
//     first day of data (/api/history/earliest); today streams in live.
// Self-contained SVG; no external chart libs. `today` (live day series) comes in
// as a prop from <App>; past days are fetched here on demand (/api/history?date=).
// Period totals live in the Overview strip, so there is no range switch here.
// ============================================================================

// Measure WIDTH ONLY; height is fixed (derived from width). Measuring height and
// feeding it back into the SVG creates a ResizeObserver loop that makes the chart
// (and the page) creep larger on every interaction — so we never do that.
import React from 'react';
import { usePopover } from './app.jsx';
import { COLORS, LegendChip, Skeleton, Tip, TipRow, dayText, fmtDuration, fmtKwh, fmtPower, shiftDate } from './components.jsx';
import { dayFor, dayKnown, emptyText, fetchDataDays, fetchDay, fetchEarliest, fetchGridToday, fetchInverterHistory, plantNow, plantToday } from './data.jsx';
import { invName } from './tabs.jsx';
// fill: the chart takes the height its box is given, never less than the breakpoint's, for a chart
// in a card stretched to its row (the 30 days beside Where it went, SOLAR-928). The box gets its
// height from the page, not from the chart (.days-fill), so there is no feedback.
export function useChartSize(heights, fill) {
  const ref = React.useRef(null);
  const [w, setW] = React.useState(360);
  const [boxH, setBoxH] = React.useState(0);
  React.useLayoutEffect(() => {
    const el = ref.current; if (!el) return;
    const ro = new ResizeObserver(es => { for (const e of es) { setW(Math.max(260, Math.round(e.contentRect.width))); if (fill) setBoxH(Math.round(e.contentRect.height)); } });
    ro.observe(el); setW(Math.max(260, Math.round(el.clientWidth))); if (fill) setBoxH(Math.round(el.clientHeight));
    return () => ro.disconnect();
  }, []);
  const h = heights || [360, 620];
  const height = w < 560 ? h[0] : h[1]; // fixed per breakpoint — no feedback
  return [ref, w, fill ? Math.max(height, boxH) : height, height];
}

export const HM = (m) => `${String(Math.floor(m / 60)).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;

/** kWh over a dragged range, points a to b (SOLAR-801): the watts get(p) gives, times the minutes to
 *  the next point (5 for the last), split [into, out of] by sign. A point with no value counts nothing. */
export function rangeKwh(points, a, b, get) {
  let pos = 0, neg = 0;
  for (let i = a; i <= b && i < points.length; i++) {
    const p = points[i], w = p ? get(p) : null;
    if (w == null) continue;
    const nx = points[i + 1], kwh = w / 1000 * (nx && nx.t > p.t ? nx.t - p.t : 5) / 60;
    if (kwh > 0) pos += kwh; else neg -= kwh;
  }
  return [pos, neg];
}
/** A dragged range's card: "06:00 – 09:30 · 3h 30m", a clear button, its rows (SOLAR-801). */
export const RangeTip = ({ t0, t1, onClear, children }) => (
  <div className="chart-range">
    <div className="cr-head"><span className="tip-time">{HM(t0)} – {HM(t1)} · {fmtDuration(t1 - t0)}</span><button className="cr-x" onClick={onClear} aria-label="Clear">×</button></div>
    {children}
  </div>
);

// "Nice" y-axis scale: zero-anchored, round step sizes (1/2/2.5/5 ×10ⁿ) so the
// tick labels come out clean and 0 is always a gridline.
export function niceScale(min, max, targetTicks) {
  min = Math.min(0, min);
  max = Math.max(0, max);
  if (max - min === 0) max = 1000;
  const rawStep = (max - min) / Math.max(1, targetTicks);
  const mag = Math.pow(10, Math.floor(Math.log10(rawStep)));
  const norm = rawStep / mag;
  const step = (norm <= 1 ? 1 : norm <= 2 ? 2 : norm <= 2.5 ? 2.5 : norm <= 5 ? 5 : 10) * mag;
  const lo = Math.floor(min / step) * step;
  const hi = Math.ceil(max / step) * step;
  const ticks = [];
  for (let v = lo; v <= hi + step / 2; v += step) ticks.push(Math.round(v));
  return { lo, hi, ticks };
}

/** Numbers that glide to their new values over --dur-slow when a new reading moves them, so a
 *  graph's scale or a bar moves rather than jumps (SOLAR-960). A new `key` (another day or plant,
 *  the first data) takes the new values at once, as does reduce-motion (--dur-slow is 0 then). */
// SOLAR-1008: cache --dur-slow instead of calling getComputedStyle() on every hover frame;
// reset if prefers-reduced-motion flips at runtime.
let cachedGlideMs = null;
let glideMedia = null;
const glideMs = () => {
  if (typeof getComputedStyle !== 'function') return 0;
  if (!glideMedia && typeof matchMedia === 'function') {
    glideMedia = matchMedia('(prefers-reduced-motion: reduce)');
    glideMedia.addEventListener?.('change', () => { cachedGlideMs = null; });
  }
  if (glideMedia?.matches) return 0;
  if (cachedGlideMs == null) {
    cachedGlideMs = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--dur-slow')) || 0;
  }
  return cachedGlideMs;
};
export function useGlide(target, key) {
  const [shown, setShown] = React.useState(target);
  const now = React.useRef(target), was = React.useRef(key);
  const still = !glideMs();
  React.useEffect(() => {
    const from = now.current;
    const dur = glideMs();
    if (was.current !== key || !dur) { was.current = key; now.current = target; setShown(target); return; }
    if (target.every((v, i) => v === from[i])) return;
    const t0 = performance.now();
    const stop = () => {
      cancelAnimationFrame(raf);
      glideMedia?.removeEventListener?.('change', reduce);
    };
    const reduce = (event) => {
      if (!event.matches) return;
      stop();
      now.current = target;
      setShown(target);
    };
    let raf = requestAnimationFrame(function step(t) {
      const k = Math.max(0, Math.min(1, (t - t0) / dur)), e = 1 - (1 - k) ** 3;
      now.current = from.map((v, i) => v + (target[i] - v) * e);
      setShown(now.current);
      if (k < 1) raf = requestAnimationFrame(step);
      else glideMedia?.removeEventListener?.('change', reduce);
    });
    glideMedia?.addEventListener?.('change', reduce);
    return stop;
  }, [key, ...target]);
  return was.current !== key || still ? target : shown;
}
/** A scale's ticks that sit inside its gliding ends. */
export const ticksIn = (ticks, lo, hi) => ticks.filter(v => v >= lo - 1e-6 && v <= hi + 1e-6);

// ---------------------------- SHARED DAY-CHART FRAME ----------------------------
// What every day chart has in common — the Live power chart, and the inverter
// history charts on the Grid and Inverters tabs: a date bar, the 5-minute index
// grid (0..287, stretched to the last bucket on today), x ticks, crosshair index
// from a pointer, and a tooltip that sits beside the crosshair. Each chart keeps
// its own series, axes and overlays; the power chart also keeps its range drag
// to itself.
const DAY_FLOOR_DAYS = 60; // what SunSynk's per-inverter history keeps

/** Selected day + the arrows' bounds. `earliest` may be null (no lower bound). `today` is the
 *  plant's own date; left out, it is read from the current plant's zone (SOLAR-446). */
export function useDayPicker(earliest, today) {
  // the plant's today (SOLAR-705 D1); the store's update on coming back re-renders it
  const todayStr = today || plantToday();
  const [date, setDate] = React.useState(todayStr);
  // The day turned while today was on screen: follow it to the new today. A day picked by
  // hand stays picked (SOLAR-150).
  const [was, setWas] = React.useState(todayStr);
  if (was !== todayStr) { setWas(todayStr); if (date === was) setDate(todayStr); }
  // A past day picked: one event per page load, not one per arrow press. Only a step back
  // counts: Today goes forward, to the last day with data, which can be yesterday.
  const pick = (d) => {
    if (d < date && !useDayPicker.sent) { useDayPicker.sent = true; window.track('past_day_viewed'); }
    setDate(d);
  };
  return {
    date, setDate: pick, todayStr, isToday: date === todayStr,
    canPrev: !earliest || date > earliest, canNext: date < todayStr,
  };
}
useDayPicker.sent = false; // past_day_viewed goes once per page load

// "Fri 2 Oct", and the year too when it is not this year: the phone's face for the date.
function dayFace(s, todayStr) {
  return dayText(s, { weekday: 'short', day: 'numeric', month: 'short', year: s.slice(0, 4) === todayStr.slice(0, 4) ? undefined : 'numeric' });
}

// A drawn chevron, so it sits in the middle of its box; the ‹ › glyphs sat on the text baseline.
const Chevron = ({ dir }) => (
  <svg className="ico ico-sm" viewBox="0 0 14 14" aria-hidden="true">
    <path d={dir < 0 ? 'M8.5 3 4.5 7l4 4' : 'M5.5 3l4 4-4 4'} />
  </svg>
);
const CalIcon = () => (
  <svg className="hv-cal ico ico-sm" viewBox="0 0 16 16" aria-hidden="true">
    <rect x="1.75" y="2.75" width="12.5" height="11.5" rx="2" />
    <path d="M1.75 6.5h12.5M5 1.5v2.5M11 1.5v2.5" />
  </svg>
);

// Our own calendar (SOLAR-72): a month at a time, Monday first. Days with nothing logged,
// days before `earliest` and days after today are greyed and can't be picked; the days
// with data come from api_data_days, shared by every date bar.
const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
// A range's two ends (Your data) pass latest, the last day it may pick, and allDays: a day
// with no readings is still a fine end. Its opener closes it (usePopover).
function CalendarPop({ date, todayStr, earliest, latest = todayStr, days, allDays, onPick, onClose }) {
  const [month, setMonth] = React.useState(date.slice(0, 7));
  const [y, m] = month.split('-').map(Number);
  const shift = n => { const d = new Date(Date.UTC(y, m - 1 + n, 1)); setMonth(d.toISOString().slice(0, 7)); };
  const lead = (new Date(Date.UTC(y, m - 1, 1)).getUTCDay() + 6) % 7; // blanks before the 1st, Monday first
  const count = new Date(Date.UTC(y, m, 0)).getUTCDate();
  const key = d => month + '-' + String(d).padStart(2, '0');
  const ok = k => k <= latest && (!earliest || k >= earliest) && (allDays || (!!days && days.has(k)));
  const back = !!earliest && month <= earliest.slice(0, 7);
  // Opened low on the page, it scrolls up into view instead of hiding under the screen's edge.
  const ref = React.useRef(null);
  React.useEffect(() => { ref.current?.scrollIntoView({ block: 'nearest' }); }, []);
  return (
    <div className="cal-pop" role="dialog" aria-label="Pick a day" ref={ref}>
      <div className="cal-head">
        <button type="button" className="hv-daynav" aria-label="Previous month" disabled={back} onClick={() => shift(-1)}><Chevron dir={-1} /></button>
        <span className="cal-title">{MONTHS[m - 1]} {y}</span>
        <button type="button" className="hv-daynav" aria-label="Next month" disabled={month >= latest.slice(0, 7)} onClick={() => shift(1)}><Chevron dir={1} /></button>
      </div>
      <div className="cal-grid">
        {['M', 'T', 'W', 'T', 'F', 'S', 'S'].map((d, i) => <span key={'h' + i} className="cal-dow" aria-hidden="true">{d}</span>)}
        {Array.from({ length: lead }, (_, i) => <span key={'b' + i} />)}
        {Array.from({ length: count }, (_, i) => {
          const k = key(i + 1);
          return (
            <button type="button" key={k} disabled={!ok(k)} aria-label={dayFace(k, todayStr)} aria-current={k === date ? 'date' : undefined}
              className={'cal-day' + (k === date ? ' on' : '') + (k === todayStr ? ' today' : '')}
              onClick={() => { onPick(k); onClose(); }}>{i + 1}</button>
          );
        })}
      </div>
    </div>
  );
}

// ‹ and › sit either side of the date box, which reads "Fri 2 Oct" and opens the calendar
// (on a phone they sit at the card's two ends, SOLAR-27). Today sits inside the box on a phone.
// The arrows, the calendar and Today reach only days with data (SOLAR-175): ‹ › jump to the
// nearest one and grey out when there is none. The list is asked again when the calendar opens.
export function DateBar({ pick, earliest, locked, children }) {
  const { date, setDate, todayStr } = pick;
  const [open, setOpen, box] = usePopover();
  const close = React.useCallback(() => setOpen(false), []);
  const [days, setDays] = React.useState(null);
  const plant = window.CURRENT_PLANT;
  // the newest reading's day: when it turns, the list is asked again for the new day (SOLAR-648)
  const readDay = plantNow.lastReadDay;
  React.useEffect(() => { let alive = true; fetchDataDays(open).then(d => { if (alive) setDays(d); }); return () => { alive = false; }; }, [open, plant, date, readDay]);
  const list = React.useMemo(() => days ? [...days].filter(k => k <= todayStr && (!earliest || k >= earliest)).sort() : [], [days, todayStr, earliest]);
  // locked: the app is still loading, so the picker shows today and goes nowhere
  const prevDay = locked ? null : list.filter(k => k < date).pop(), nextDay = locked ? null : list.find(k => k > date);
  // Today is always shown and goes to the newest day with data; greyed when already there
  // (SOLAR-178), and never a step back: just past midnight the newest is yesterday (SOLAR-648)
  const latest = locked ? null : list[list.length - 1], toLatest = !!latest && latest > date;
  return (
    <div className="hv-datebar">
      <button className="hv-daynav" disabled={!prevDay} aria-label="Previous day"
        onClick={() => prevDay && setDate(prevDay)}><Chevron dir={-1} /></button>
      <div className={'hv-datebox' + (open ? ' open' : '')} ref={box}>
        <button type="button" className="hv-datepick" disabled={locked} aria-haspopup="dialog" aria-expanded={open} onClick={() => setOpen(o => !o)}>
          <CalIcon />
          {/* the plant's day not known yet: the date's room, never the device's date (SOLAR-769) */}
          <span className="hv-dateface" style={!dayKnown() ? { visibility: 'hidden' } : undefined}>{dayFace(date, todayStr)}</span>
        </button>
        <button className="hv-today hv-today-in" disabled={!toLatest} onClick={() => toLatest && setDate(latest)}>Today</button>
        {open && <CalendarPop date={date} todayStr={todayStr} earliest={earliest} days={days} onPick={setDate} onClose={close} />}
      </div>
      <button className="hv-daynav" disabled={!nextDay} aria-label="Next day"
        onClick={() => nextDay && setDate(nextDay)}><Chevron dir={1} /></button>
      {children}
      <button className="hv-today hv-today-out" disabled={!toLatest} onClick={() => toLatest && setDate(latest)}>Today</button>
    </div>
  );
}

/** Both day charts span the whole day, 288 five-minute buckets; today fills in from the left. */
export const DAY_LAST = 287;
/** x ticks in minutes-of-day across the whole day, 00:00 to 24:00: 6 h apart on phones, 3 h on desktop. */
function xTicksFor(mobile) {
  const ticks = [];
  const step = mobile ? 360 : 180;
  for (let t = 0; t <= 1440; t += step) ticks.push(t);
  return ticks;
}
/** Pointer → bucket index on the day axis, held to 0..lastIdx (the last bucket with data). */
const idxFromPointer = (clientX, el, m, innerW, lastIdx, left) => {
  const mx = clientX - (left ?? el.getBoundingClientRect().left);
  return Math.max(0, Math.min(lastIdx, Math.round(((mx - m.l) / innerW) * DAY_LAST)));
};
/** Runs of 30 min or more with no reading, as [from, to] buckets: the last reading before
 *  to the first after. They get a striped band; shorter holes are just the break in the line. */
export function gapRuns(from, to, missing) {
  const gaps = [];
  for (let i = from, a = -1; i <= to + 1; i++) {
    const miss = i <= to && missing(i);
    if (miss && a < 0) a = i;
    if (!miss && a >= 0) { if (i - a >= 6) gaps.push([Math.max(from, a - 1), Math.min(to, i)]); a = -1; }
  }
  return gaps;
}
/** The stripes for a gap band; goes in the chart's <defs>, filled as url(#gaphatch). */
export const GapHatch = () => (
  <pattern id="gaphatch" width="7" height="7" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">
    <line x1="0" y1="0" x2="0" y2="7" stroke="rgba(var(--ink-rgb),0.07)" strokeWidth="3" />
  </pattern>
);
/** Today's holes a refill is fetching, or that the brand no longer has (the server's, D5), as
 *  [from, to, state] in 5-minute buckets of the plant day; none for any other day. Striped with no
 *  word on every day graph: the pattern says it (SOLAR-900). */
export const heldGaps = (day) => plantNow.gapDay && plantNow.gapDay === day ? (plantNow.gaps || []).map(g => [Math.max(0, Math.floor((g.from - plantNow.dayStart) / 300)),
  Math.min(DAY_LAST, Math.ceil((g.to - plantNow.dayStart) / 300)), g.state]).filter(g => g[1] > g[0]) : [];
/** Tooltip left edge: beside the crosshair, flipped near the right edge, never off either end. */
export const tipLeftFor = (px, width, tipW = 190, gap = 16) =>
  Math.max(8, Math.min(width - tipW - 8, px + gap + tipW <= width - 8 ? px + gap : px - gap - tipW));
/** Axis fitted to the data (not zero-anchored): 40–60 °C or 230 V should fill the plot. */
function fitScale(lo, hi, unit) {
  if (!isFinite(lo) && !isFinite(hi)) { lo = 0; hi = unit; }
  else if (!isFinite(lo)) lo = hi; else if (!isFinite(hi)) hi = lo;
  const pad = unit;
  lo = Math.floor((lo - pad) / unit) * unit; hi = Math.ceil((hi + pad) / unit) * unit;
  if (hi - lo < unit * 2) hi = lo + unit * 2;
  const step = (hi - lo) / unit > 8 ? unit * 2 : unit;
  const ticks = []; for (let v = lo; v <= hi + 1e-9; v += step) ticks.push(+v.toFixed(2));
  return { lo, hi, ticks };
}

// ---------------------------- INVERTER HISTORY (Grid / Inverters tabs) ----------------------------
// Per-inverter samples from SunSynk's history (api_inverter_history), bucketed to
// the same 5-minute grid as the Live chart. Fetched by `recover` every six hours,
// so it lags the live numbers on the same tab; the "to HH:MM" stamp says how far.
//   kind="temp"   AC temperature per inverter (DC dashed when the sensor moves)
//   kind="ac"     AC terminal voltage band per inverter + grid frequency (right axis);
//                 minutes where the grid read 0 Hz are shaded as an outage
//   kind="output" as "ac" but the inverter's own frequency, for an off-grid plant
// A tab with a day picker of its own (Grid) passes it as `dayPick`; the chart then follows
// that day and draws no date arrows of its own, only its lag and outage notes.
// One grey per inverter: a reading that is no power series takes grey, never a sixth hue (SOLAR-392).
const INV_COLORS = ['var(--text)', 'var(--muted)', 'rgba(var(--ink-rgb),0.42)', 'rgba(var(--ink-rgb),0.78)', 'rgba(var(--ink-rgb),0.3)', 'rgba(var(--ink-rgb),0.66)']; // greys, on Equipment only
// A temperature line shades with heat (SOLAR-396): its inverter's grey until 20 °C under the
// hot limit, this warm orange halfway, the warning red at the limit and above.
export const HEAT_WARM = '#f0884a'; // temperature only; reuse-check: allow
// Off runs, [first, last] 5-minute slots, are the server's (SOLAR-818): the grid's from api_grid_today
// (offRuns, its minutes, SOLAR-705 G2), an off-grid plant's output from api_inverter_history (outRuns).
export const outageMinutes = runs => runs.reduce((n, r) => n + (r[1] - r[0] + 1) * 5, 0);
// A day's off minutes from api_grid_today: the server's minutes (SOLAR-430, SOLAR-705 G2).
export const gridOffMinutes = (gd) => (gd && gd.offMinutes != null ? Number(gd.offMinutes) : null);
// The last 5-minute slot of `points` with a value in `field`: where today's line ends.
export const lastSlot = (points, field) => { for (let i = points.length - 1; i >= 0; i--) if (points[i][field] != null) return Math.round(points[i].t / 5); return null; };
// The run holding bucket i as "10:25–19:30", for the hover card; null outside every run.
export function outageAt(runs, i) {
  const r = runs.find(([a, b]) => i >= a && i <= b);
  return r ? HM(r[0] * 5) + '–' + HM(Math.min(1440, (r[1] + 1) * 5)) : null;
}
// "Grid off 9h" by the date; its square is the band's red, so it names the shading.
export function OutagePill({ mins, what }) {
  return mins > 0 ? <Tip className="hv-gap" text={what === 'Grid' ? 'How long the grid was off.' : 'When the ' + what.toLowerCase() + ' was off.'}><i className="hv-gap-sq" />{what} off {fmtDuration(mins)}</Tip> : null;
}
// A series from index `from` to `to` as an SVG path: x(i) across, yAt(i) down, which is null
// where there is no reading, so the line breaks there rather than bridging the gap.
function seriesPath(from, to, x, yAt) {
  let d = '', pen = false;
  for (let i = from; i <= to; i++) {
    const v = yAt(i);
    if (v == null) { pen = false; continue; }
    d += (pen ? 'L' : 'M') + x(i).toFixed(1) + ' ' + v.toFixed(1) + ' ';
    pen = true;
  }
  return d;
}
// The same series filled down to `base` (the y of zero), one closed shape per unbroken run.
function seriesArea(from, to, x, yAt, base) {
  const runs = []; let run = null;
  for (let i = from; i <= to; i++) {
    const v = yAt(i);
    if (v == null) { run = null; continue; }
    if (!run) runs.push(run = []);
    run.push(x(i).toFixed(1) + ' ' + v.toFixed(1));
  }
  const b = base.toFixed(1);
  return runs.map(r => 'M' + r.join(' L') + ` L${r[r.length - 1].split(' ')[0]} ${b} L${r[0].split(' ')[0]} ${b} Z`).join(' ');
}
// A chart's legend: a chip per series ({ key, color, label, value, active, onClick }). While the
// series are on their way an unseen chip holds the row's height (SOLAR-221).
export function Legend({ chips = [], hold = false }) {
  return (
    <div className="legend-row" aria-hidden={!chips.length || undefined}>
      {!chips.length && hold && <span className="legend-chip" style={{ visibility: 'hidden' }}>{'\u00a0'}<span className="legend-val">{'\u00a0'}</span></span>}
      {chips.map(c => <LegendChip key={c.key} color={c.color} label={c.label} value={c.value} active={c.active ?? true} onClick={c.onClick} />)}
    </div>
  );
}
// One day chart's frame (SOLAR-707): the date bar, the legend and the plot area. A chart brings
// its `plot` (null while it has nothing to draw: a shimmer at its height while `loading`, else
// `empty` in words) and its hover cards as children.
function ChartShell({ today, bar, chips, plotRef, height, plot, loading, empty, children }) {
  return (
    <div className="hv-root" data-today={today || undefined}>
      {bar}
      <Legend chips={chips} hold={loading} />
      <div className="chart-area" ref={plotRef} style={{ position: 'relative', height }}>
        {plot || (loading ? <Skeleton h={height} r={12} /> : <div className="chart-empty" style={{ height }}>{empty}</div>)}
        {children}
      </div>
    </div>
  );
}
// The hover card's row for a bucket inside a run, in the band's red.
export function OutageTipRow({ span, what }) {
  return span ? <TipRow sq color="var(--bad)" label={what + ' off'}>{span}</TipRow> : null;
}
// plantInvs: the plant's inverters, so each is named and coloured as the cards above it (SOLAR-936, pick 5)
function InverterHistoryChart({ kind, refreshKey, dayPick, plantInvs }) {
  const order = plantInvs && plantInvs.map(i => i.sn);
  const C = COLORS;
  const earliest = shiftDate(plantToday(), -DAY_FLOOR_DAYS);
  const ownPick = useDayPicker(earliest);
  const pick = dayPick || ownPick;
  const { date, isToday } = pick;
  // the plant's midnight: today's own empty note at once, no skeleton, nor yesterday's lines (SOLAR-769)
  const [was, setWas] = React.useState(pick.todayStr);
  const [turned, setTurned] = React.useState(null);
  if (was !== pick.todayStr) { setWas(pick.todayStr); setTurned(pick.todayStr); }
  const [got, setGot] = React.useState(null); // { date, rows, outRuns }
  const invs = got && got.date === date ? got.rows : turned === date ? [] : null; // null = loading
  const [hover, setHover] = React.useState(null);
  const [ref, width, height] = useChartSize([220, 300]);
  const gradId = React.useId().replace(/:/g, ''); // the heat gradients' ids, unique per chart (SOLAR-396)
  const mobile = width < 560;

  React.useEffect(() => {
    let alive = true;
    setGot(null); setHover(null);
    fetchInverterHistory(date, refreshKey)
      .then(r => { if (alive) setGot({ date, rows: r.inverters, outRuns: r.outRuns }); })
      .catch(() => { if (alive) setGot({ date, rows: [], outRuns: [] }); });
    return () => { alive = false; };
  }, [date, refreshKey]);
  // the grid's off runs and minutes: the server's, as the Grid tab and the notices (SOLAR-430, G2)
  const [gridGot, setGridDay] = React.useState(null);
  const gridDay = gridGot && gridGot.day === date ? gridGot : null;
  React.useEffect(() => {
    let alive = true;
    if (kind === 'ac') fetchGridToday(refreshKey, isToday ? null : date)
      .then(r => { if (alive) setGridDay(r); }).catch(() => {});
    return () => { alive = false; };
  }, [kind, date, isToday, refreshKey, plantNow.gridKey]);

  const isTemp = kind === 'temp';
  const fKey = kind === 'output' ? ['fmin', 'fmax'] : ['gmin', 'gmax'];
  const fKey0 = fKey[0], fKey1 = fKey[1];
  // the grid's voltage graph draws the inverters' volts only; its frequency is a row in Grid supply (SOLAR-936, pick 10)
  const withF = kind === 'output';
  const orderKey = order ? order.join(',') : '';
  const { shown, lastData, lastIdx, hasV, hasF, ys, fs, fInv } = React.useMemo(() => {
    const hasPt = (i, p) => isTemp ? (p.ac != null || (p.dc != null && !i.dcFlat)) : (p.v != null || (withF && p[fKey0] != null));
    const at = i => order ? (order.indexOf(i.sn) + 1 || order.length + 1) : 0;
    const list = (invs || []).filter(i => i.points && i.points.some(p => hasPt(i, p))).sort((x, y) => at(x) - at(y));
    let lastD = -1;
    list.forEach(i => i.points.forEach((p, k) => { if (hasPt(i, p) && k > lastD) lastD = k; }));
    const lIdx = isToday ? Math.max(1, lastD) : DAY_LAST;
    let lo = Infinity, hi = -Infinity, flo = Infinity, fhi = -Infinity;
    list.forEach(i => i.points.forEach((p, k) => {
      if (k > lIdx) return;
      if (isTemp) {
        if (p.ac != null) { lo = Math.min(lo, p.ac); hi = Math.max(hi, p.ac); }
        if (!i.dcFlat && p.dc != null) { lo = Math.min(lo, p.dc); hi = Math.max(hi, p.dc); }
      } else {
        // a 0 V / 0 Hz sample is an outage, drawn as shading, not as a point on the axis
        if (p.vmin != null && p.vmin > 50) lo = Math.min(lo, p.vmin);
        if (p.vmax != null && p.vmax > 50) hi = Math.max(hi, p.vmax);
        if (p[fKey0] != null && p[fKey0] > 10) flo = Math.min(flo, p[fKey0]);
        if (p[fKey1] != null && p[fKey1] > 10) fhi = Math.max(fhi, p[fKey1]);
      }
    }));
    const fi = withF && list.find(i => i.points.some(p => p[fKey0] != null)) || null;
    return {
      shown: list, lastData: lastD, lastIdx: lIdx,
      hasV: isFinite(lo), hasF: withF && isFinite(flo),
      ys: fitScale(lo, hi, 5), fs: fitScale(flo, fhi, 0.1), fInv: fi,
    };
  }, [invs, isTemp, withF, fKey0, fKey1, isToday, orderKey]);
  // a plant of one inverter needs no name on its lines
  const many = Math.max(order ? order.length : 0, shown.length) > 1;
  const nInv = shown.length;

  const m = { l: mobile ? 34 : 42, r: !withF ? (mobile ? 12 : 16) : (mobile ? 40 : 46), t: 24, b: 34 };
  const innerW = Math.max(40, width - m.l - m.r);
  const innerH = height - m.t - m.b;
  const x = i => m.l + (i / DAY_LAST) * innerW;

  const outages = isTemp ? [] : kind === 'ac' ? (gridDay && gridDay.offRuns) || [] : (got && got.date === date && got.outRuns) || [];
  const outageMin = kind === 'ac' ? gridOffMinutes(gridDay) || 0 : outageMinutes(outages);
  const offWord = kind === 'output' ? 'Output' : 'Grid';

  // legend value: hovered bucket, else the latest reading; never a reading from another time
  const valAt = (inv, k) => {
    if (hover != null) { const p = inv.points[hover]; return p ? p[k] : null; }
    for (let i = Math.min(lastIdx, inv.points.length - 1); i >= 0; i--) if (inv.points[i][k] != null) return inv.points[i][k];
    return null;
  };
  const fmtC = v => (v == null ? null : Math.round(v) + ' °C');
  const fmtV = v => (v == null ? null : Math.round(v) + ' V');
  const fmtHz = v => (v == null ? null : v.toFixed(2) + ' Hz');
  const lagNote = lastData >= 0 && (isToday || lastData < 287) ? `to ${HM(lastData * 5)}` : null;
  const color = k => INV_COLORS[k % INV_COLORS.length];
  // AC and DC sensors in an owner's words, with whose they are (SOLAR-936, pick 10)
  const tempLabel = (inv, side) => many ? name(inv) + ' · ' + side : side[0].toUpperCase() + side.slice(1);
  // as the cards above call it; one no longer listed there: its own name from the history, else its serial
  const name = inv => { const p = (plantInvs || []).find(i => i.sn === inv.sn); return p ? invName(p) : inv.alias || inv.sn; };
  const freqLabel = kind === 'output' ? 'Frequency' : 'Grid frequency';
  // frequency chip and line: one series across inverters (grid) or per inverter (output);
  // drawn from the first inverter that actually carries it
  const fVal = fInv ? valAt(fInv, fKey[1]) : null;
  const fColor = kind === 'output' ? 'var(--muted)' : C.grid;

  const svgLeftRef = React.useRef(null);
  React.useEffect(() => { svgLeftRef.current = null; }, [width]);
  // the pointer reaches an off run past the last reading too (today's grid minutes run ahead of the
  // inverters' history, which comes every 6 hours); elsewhere past it, the last reading (SOLAR-822)
  const pointAt = (clientX, el) => {
    if (svgLeftRef.current == null) svgLeftRef.current = el.getBoundingClientRect().left;
    const i = idxFromPointer(clientX, el, m, innerW, DAY_LAST, svgLeftRef.current);
    return i <= lastIdx || outages.some(([a, b]) => i >= a && i <= b) ? i : lastIdx;
  };
  const onMove = e => setHover(pointAt(e.clientX, e.currentTarget));
  const hp = hover != null && nInv ? hover : null;

  // SOLAR-1008: memoize static SVG geometry so hover moves only update the crosshair line and tooltip
  const staticPlot = React.useMemo(() => {
    if (!nInv) return null;
    const xFn = i => m.l + (i / DAY_LAST) * innerW;
    const yFn = v => m.t + innerH - ((v - ys.lo) / (ys.hi - ys.lo)) * innerH;
    const yfFn = v => m.t + innerH - ((v - fs.lo) / (fs.hi - fs.lo)) * innerH;
    const line = (pts, k, fn, ok) => seriesPath(0, Math.min(pts.length - 1, lastIdx), xFn,
      i => pts[i][k] == null || (ok && !ok(pts[i][k])) ? null : fn(pts[i][k]));
    const band = (pts, kLo, kHi, fn, ok) => {
      const segs = []; let seg = null;
      pts.forEach((p, i) => {
        if (i > lastIdx || p[kLo] == null || p[kHi] == null || (ok && !(ok(p[kLo]) && ok(p[kHi])))) { seg = null; return; }
        if (!seg) { seg = []; segs.push(seg); }
        seg.push([xFn(i), fn(p[kLo]), fn(p[kHi])]);
      });
      return segs.map(sg => 'M' + sg.map(q => q[0].toFixed(1) + ' ' + q[2].toFixed(1)).join(' L') + ' L' + [...sg].reverse().map(q => q[0].toFixed(1) + ' ' + q[1].toFixed(1)).join(' L') + ' Z').join(' ');
    };
    const xticks = xTicksFor(mobile);
    return (
      <>
        {isTemp && hasV && (
          <defs>
            {/* red above the server's hot limits (api_inverter_history hot, SOLAR-794) */}
            {shown.flatMap((inv, k) => /** @type {[string, number][]} */ (inv.hot ? [['ac', inv.hot.ac], ['dc', inv.hot.dc]] : []).map(([knd, lim]) => (
              <linearGradient key={knd + k} id={gradId + knd + k} gradientUnits="userSpaceOnUse" x1={0} x2={0} y1={yFn(lim)} y2={yFn(lim - 20)}>
                <stop offset="0" style={{ stopColor: 'var(--bad)' }} />
                <stop offset="0.5" style={{ stopColor: HEAT_WARM }} />
                <stop offset="1" style={{ stopColor: color(k) }} />
              </linearGradient>
            )))}
          </defs>
        )}
        {hasV && ys.ticks.map(v => (
          <g key={'y' + v}>
            <line x1={m.l} x2={m.l + innerW} y1={yFn(v)} y2={yFn(v)} stroke="rgba(var(--ink-rgb),0.05)" />
            <text x={m.l - 10} y={yFn(v) + 3} textAnchor="end" className="ax">{v}</text>
          </g>
        ))}
        {hasV && <text x={m.l - 10} y={m.t - 9} textAnchor="end" className="ax" fillOpacity="0.55">{isTemp ? '°C' : 'V'}</text>}
        {!isTemp && hasF && fs.ticks.map(v => (
          <text key={'f' + v} x={m.l + innerW + 10} y={yfFn(v) + 3} className="ax" fill={fColor} fillOpacity="0.75">{v.toFixed(1)}</text>
        ))}
        {!isTemp && hasF && <text x={m.l + innerW + 10} y={m.t - 9} className="ax" fill={fColor} fillOpacity="0.55">Hz</text>}
        {outages.map(([a, b], i) => (
          <rect key={'o' + i} x={xFn(Math.max(0, a - 0.5))} y={m.t} width={Math.max(2, xFn(Math.min(DAY_LAST, b + 0.5)) - xFn(Math.max(0, a - 0.5)))} height={innerH} fill="var(--bad)" fillOpacity="0.18" />
        ))}
        {shown.map((inv, k) => {
          const c = color(k);
          return isTemp ? (
            <g key={inv.sn}>
              {!inv.dcFlat && <path d={line(inv.points, 'dc', yFn)} fill="none" stroke={`url(#${gradId}dc${k}) ${color(k)}`} strokeWidth="1" strokeOpacity="0.8" strokeDasharray="3 3" />}
              <path d={line(inv.points, 'ac', yFn)} fill="none" stroke={`url(#${gradId}ac${k}) ${color(k)}`} strokeWidth="1.4" strokeLinejoin="round" />
            </g>
          ) : (
            <g key={inv.sn}>
              <path d={band(inv.points, 'vmin', 'vmax', yFn, v => v > 50)} fill={c} fillOpacity="0.22" />
              <path d={line(inv.points, 'v', yFn, v => v > 50)} fill="none" stroke={c} strokeWidth="1.2" strokeLinejoin="round" />
            </g>
          );
        })}
        {!isTemp && fInv && (
          <g>
            <path d={band(fInv.points, fKey0, fKey1, yfFn, v => v > 10)} fill={fColor} fillOpacity="0.18" />
            <path d={line(fInv.points, fKey1, yfFn, v => v > 10)} fill="none" stroke={fColor} strokeWidth="1" strokeOpacity="0.9" />
          </g>
        )}
        {xticks.map(t => (
          // with no right scale (temperature, voltage) its 24:00 ends at the edge, as the day graphs' does
          <text key={'gx' + t} x={xFn(t / 5)} y={m.t + innerH + 22} textAnchor={!withF && t === 1440 ? 'end' : 'middle'} className="ax">{HM(t)}</text>
        ))}
      </>
    );
  }, [nInv, shown, lastIdx, isTemp, withF, hasV, hasF, ys, fs, fInv, fKey0, fKey1, fColor, outages, gradId, m.l, m.t, innerW, innerH, mobile]);

  const tooltip = () => {
    if (hp == null) return null;
    const px = x(hp);
    const rows = [];
    shown.forEach((inv, k) => {
      const p = inv.points[hp] || {};
      if (isTemp) {
        rows.push([tempLabel(inv, 'inside'), fmtC(p.ac), color(k)]);
        if (!inv.dcFlat) rows.push([tempLabel(inv, 'panel side'), fmtC(p.dc), color(k)]);
      } else {
        rows.push([many ? name(inv) : 'Voltage', p.vmin != null ? `${Math.round(p.vmin)}–${Math.round(p.vmax)} V` : null, color(k)]);
      }
    });
    if (!isTemp && fInv) { const p = fInv.points[hp] || {}; rows.push([freqLabel, p[fKey[0]] != null ? `${p[fKey[0]].toFixed(2)}–${p[fKey[1]].toFixed(2)} Hz` : null, fColor]); }
    return (
      <div className="chart-tip" style={{ left: tipLeftFor(px, width), top: 24 }}>
        <div className="tip-time">{HM(hp * 5)}</div>
        {rows.map(([l, v, c]) => (
          <TipRow key={l} color={c} label={l}>{v == null ? '—' : v}</TipRow>
        ))}
        <OutageTipRow span={outageAt(outages, hp)} what={offWord} />
      </div>
    );
  };

  // A past day can be empty for three reasons; say which (0048).
  const sync = plantNow.sync;
  const emptyMsg = invs == null ? '' : isToday
    ? 'Today’s readings arrive every 10 minutes.'
    : sync && sync.fetching && sync.extrasTo && date >= sync.floor && date <= sync.extrasTo ? 'Not fetched yet.'
      : date < earliest ? 'Older than 60 days, so not available.'
      : 'No readings for this day.';

  const notes = <>
    {lagNote ? <Tip className="hv-lag mono" text="From SunSynk's history, fetched every six hours; the live numbers above run ahead of it">{lagNote}</Tip>
      : invs == null && isToday && <span className="tip hv-lag mono">{'\u00a0'}</span> /* its line held while today's loads (SOLAR-940) */}
    <OutagePill mins={outageMin} what={offWord} />
  </>;
  const bar = dayPick
    ? (lagNote || outageMin > 0) && <div className="hv-datebar">{notes}</div>
    : <DateBar pick={pick} earliest={earliest}>{notes}</DateBar>;
  const chips = [
    ...shown.map((inv, k) => ({ key: inv.sn, color: color(k), label: isTemp ? tempLabel(inv, 'inside') : many ? name(inv) : 'Voltage',
      value: isTemp ? fmtC(valAt(inv, 'ac')) : fmtV(valAt(inv, 'v')) })),
    ...(isTemp ? shown.filter(i => !i.dcFlat).map(inv => ({ key: inv.sn + 'dc', color: color(shown.indexOf(inv)),
      label: tempLabel(inv, 'panel side'), value: fmtC(valAt(inv, 'dc')) })) : []),
    ...(!isTemp && fInv ? [{ key: 'f', color: fColor, label: freqLabel, value: fmtHz(fVal) }] : []),
  ];
  // today before the first six-hourly fetch: a short note, not a chart-high empty box (SOLAR-411)
  const h = nInv === 0 && invs != null && isToday ? 120 : height;
  return (
    <ChartShell today={isToday} bar={bar} chips={chips} plotRef={ref} height={h} loading={invs == null} empty={emptyMsg}
      plot={nInv > 0 && (
          <svg width={width} height={height} className="chart-svg" style={{ cursor: 'crosshair' }}
            onMouseEnter={e => { svgLeftRef.current = e.currentTarget.getBoundingClientRect().left; }}
            onMouseMove={onMove} onMouseLeave={() => { svgLeftRef.current = null; setHover(null); }}
            onTouchStart={e => { svgLeftRef.current = e.currentTarget.getBoundingClientRect().left; if (e.touches[0]) setHover(pointAt(e.touches[0].clientX, e.currentTarget)); }}
            onTouchMove={e => e.touches[0] && setHover(pointAt(e.touches[0].clientX, e.currentTarget))}>
            {staticPlot}
            {hp != null && <line x1={x(hp)} x2={x(hp)} y1={m.t - 8} y2={m.t + innerH} stroke="rgba(var(--ink-rgb),0.25)" />}
          </svg>
      )}>
      {tooltip()}
    </ChartShell>
  );
}
export { InverterHistoryChart };

// A picked past day from the one loader (fetchDay), for the chart and the cards alike:
// { date, data } once it came, the last day's while another loads, null before any. A Refresh
// (refreshKey) or a rebuilt day row (rev, the answer's dayRev) asks again (SOLAR-717).
export function usePickedDay(date, isToday, refreshKey, rev) {
  const [loaded, setLoaded] = React.useState(null);
  React.useEffect(() => {
    if (isToday) return;
    let alive = true;
    fetchDay(date, rev, refreshKey)
      .then(r => { if (alive) setLoaded({ date, data: r }); })
      // a failed ask again (a Refresh, a new rev) keeps the day already on screen
      .catch(() => { if (alive) setLoaded(l => (l && l.date === date && !l.data.failed ? l : { date, data: { points: [], failed: true } })); });
    return () => { alive = false; };
  }, [date, isToday, refreshKey, rev]);
  return loaded;
}

// hasBatt / hasGrid: a plant without one has no chip, line or tooltip row for it (SOLAR-411)
// rev: the answer's dayRev, for usePickedDay
function HistoryView({ today, refreshKey, rev, locked, silent, hasBatt = true, hasGrid = true }) {
  const C = COLORS;
  const [vis, setVis] = React.useState({ pv: true, batt: hasBatt, load: true, grid: hasGrid, soc: hasBatt });
  const has = k => (k === 'batt' || k === 'soc' ? hasBatt : k === 'grid' ? hasGrid : true);
  // another plant may have what this one lacks: its series come back on with it
  React.useEffect(() => setVis(v => ({ ...v, batt: hasBatt, soc: hasBatt, grid: hasGrid })), [hasBatt, hasGrid]);
  const [hover, setHover] = React.useState(null);
  const [sel, setSel] = React.useState(null);    // [i0,i1] selected range (totals readout)
  const [drag, setDrag] = React.useState(null);  // { i0, i1 } in-progress drag (drives the band visual)
  const dragRef = React.useRef(null);            // live drag state (avoids stale-closure in move handler)
  const [earliest, setEarliest] = React.useState(null);
  const pick = useDayPicker(earliest);
  const { date, setDate, todayStr, isToday } = pick;
  const [ref, width, height] = useChartSize();
  const mobile = width < 560;

  // lower bound for the picker (≈ commission date)
  React.useEffect(() => { fetchEarliest().then(setEarliest); }, []);

  // Today's series streams in live via the `today` prop; another day comes from the one loader.
  // A Refresh keeps the day on screen while it loads again; a new date shows the loader.
  const picked = usePickedDay(date, isToday, refreshKey, rev);
  const pastDay = !isToday && picked && picked.date === date ? picked.data : null;
  const loading = !isToday && !pastDay;
  React.useEffect(() => setHover(null), [date]);
  // the plant's midnight: no range dragged on yesterday's graph
  React.useEffect(() => { setSel(null); setDrag(null); dragRef.current = null; }, [todayStr]);

  const toggle = k => setVis(v => ({ ...v, [k]: !v[k] }));

  const dayData = isToday ? dayFor(today, todayStr) : pastDay;
  const raw = (dayData && dayData.points) || [];
  // The battery series is + = the house is using it, − = charging, as the brand sends it, with no
  // threshold (B1). Gaps stay null.
  const pts = raw;
  // SOLAR-1008: memoize domain scan, scale, and gap detection so pointer hover never re-scans 288 points
  const { real, scale, gaps } = React.useMemo(() => {
    const r = pts.filter(p => p.pv != null);
    let dmin = 0, dmax = 0;
    for (let i = 0; i < pts.length; i++) {
      const p = pts[i];
      if (p.pv != null) { if (p.pv > dmax) dmax = p.pv; if (p.pv < dmin) dmin = p.pv; }
      if (p.load != null) { if (p.load > dmax) dmax = p.load; if (p.load < dmin) dmin = p.load; }
      if (p.batt != null) { if (p.batt > dmax) dmax = p.batt; if (p.batt < dmin) dmin = p.batt; }
      if (p.grid != null) { if (p.grid > dmax) dmax = p.grid; if (p.grid < dmin) dmin = p.grid; }
    }
    return { real: r, scale: niceScale(dmin, dmax, 8), gaps: gapRuns(0, pts.length - 1, i => pts[i].pv == null) };
  }, [pts]);
  // today draws its whole 00:00 to 24:00 day from its first moment, empty until the first
  // points arrive: no skeleton, no "collecting" (SOLAR-705 D2)
  const hasData = real.length > 1 || (isToday && !!dayData && !silent && !loading);

  // value shown inside each legend pill: the hovered point, else the latest reading. A
  // silent plant's today shows a dash, as Power flow does: its last watts aren't now (SOLAR-893).
  const cur = (hover != null && pts[hover] && pts[hover].pv != null) ? pts[hover] : (real.length ? real[real.length - 1] : null);
  const chipVal = (k) => {
    if (silent && isToday && cur !== pts[hover]) return '—'; // the last reading isn't now; a hovered one is
    // still fetching: keep the value slot so the chips (and the row wrap) hold their size
    // at a typical reading's width, unseen: on a phone the chips wrap by their width (SOLAR-221)
    if (!cur) return (loading || (isToday && !dayData)) ? <span style={{ visibility: 'hidden' }}>{k === 'soc' ? '00%' : '000 W'}</span> : null;
    if (k === 'soc') return cur.soc != null ? cur.soc + '%' : null;
    const v = cur[k];
    // grid with no sign and no word: too narrow on a phone; the line and Power flow say which way (SOLAR-791)
    return v != null ? fmtPower(k === 'grid' ? Math.abs(v) : v) : null;
  };

  const [lo, hi] = useGlide([scale.lo, scale.hi], plantNow.plant + '|' + date + '|' + (real.length > 0));
  // the right margin holds the charge axis: "100%" is ~31 px wide, 10 px off the plot (SOLAR-915);
  // the left grows on a phone for a four-character label such as "-0.5" (SOLAR-700)
  const longL = scale.ticks.some(v => String(+(v / 1000).toFixed(1)).length > 3);
  const m = { l: mobile ? (longL ? 40 : 32) : 38, r: 42, t: 24, b: 34 };
  const innerW = Math.max(40, width - m.l - m.r);
  const innerH = height - m.t - m.b;

  const held = isToday ? heldGaps(todayStr) : [];
  const heldKey = held.map(h => h.join(':')).join(',');
  const svgLeftRef = React.useRef(null);
  React.useEffect(() => { svgLeftRef.current = null; }, [width]);

  // SOLAR-1008: memoize static axes, gap shading, and all 5 SVG series paths so mouse/touch
  // scrubbing only updates the lightweight crosshair/dots/band overlay instead of rebuilding
  // ~45 KB of SVG path strings on every frame.
  const staticPlot = React.useMemo(() => {
    if (!hasData) return null;
    const yticks = ticksIn(scale.ticks, lo, hi);
    const xFn = i => m.l + (i / DAY_LAST) * innerW;
    const yFn = v => m.t + innerH - ((v - lo) / (hi - lo)) * innerH;
    const ysocFn = s => m.t + innerH - (s / 100) * innerH;
    const at = (key, fn = yFn) => i => pts[i][key] == null ? null : fn(pts[i][key]);
    const line = (key, color) => <path d={seriesPath(0, pts.length - 1, xFn, at(key))} fill="none" stroke={color} strokeWidth="1.1" strokeLinejoin="round" strokeLinecap="round" />;
    const areaFill = (key, color) => {
      const d = seriesArea(0, pts.length - 1, xFn, at(key), yFn(0));
      return d ? <path d={d} fill={color} fillOpacity="0.13" /> : null;
    };
    const socD = vis.soc ? seriesPath(0, pts.length - 1, xFn, at('soc', ysocFn)) : '';
    const xticks = xTicksFor(mobile);
    return (
      <>
        <defs>
          <clipPath id="plotclip"><rect x={m.l} y={m.t - 8} width={innerW} height={innerH + 16} /></clipPath>
          <GapHatch />
        </defs>
        {gaps.map(([a, b]) => <rect key={'gap' + a} x={xFn(a)} y={m.t} width={xFn(b) - xFn(a)} height={innerH} fill="url(#gaphatch)" />)}
        {held.map(([a, b, st]) => (
          <g key={'held' + a}>
            <rect x={xFn(a)} y={m.t} width={xFn(b) - xFn(a)} height={innerH} fill="url(#gaphatch)" />
            {st === 'lost' && <text x={(xFn(a) + xFn(b)) / 2} y={m.t + 12} textAnchor="middle" className="ax">No data</text>}
          </g>
        ))}
        {/* left axis: power (kW) */}
        {yticks.map((v, i) => (
          <g key={'gy' + i}>
            <line x1={m.l} x2={m.l + innerW} y1={yFn(v)} y2={yFn(v)} stroke={v === 0 ? 'rgba(var(--ink-rgb),0.14)' : 'rgba(var(--ink-rgb),0.05)'} />
            <text x={m.l - 10} y={yFn(v) + 3} textAnchor="end" className={'ax' + (v === 0 ? ' ax-hi' : '')}>{+(v / 1000).toFixed(1)}</text>
          </g>
        ))}
        <text x={m.l - 10} y={m.t - 9} textAnchor="end" className="ax" fillOpacity="0.55">kW</text>
        {/* right axis: SOC — independent 0–100% scale */}
        {vis.soc && [0, 25, 50, 75, 100].map(s => (
          <text key={'sc' + s} x={m.l + innerW + 10} y={ysocFn(s) + 3} className="ax" fill={C.soc} fillOpacity="0.75">{s}%</text>
        ))}
        {xticks.map(t => (
          <text key={'gx' + t} x={xFn(t / 5)} y={m.t + innerH + 22} textAnchor="middle" className="ax">{HM(t)}</text>
        ))}
        <line x1={m.l} x2={m.l + innerW} y1={yFn(0)} y2={yFn(0)} stroke="rgba(var(--ink-rgb),0.16)" />
        <g clipPath="url(#plotclip)">
          {vis.pv && areaFill('pv', C.pv)}
          {vis.load && areaFill('load', C.load)}
          {vis.grid && areaFill('grid', C.grid)}
          {vis.batt && areaFill('batt', C.batt)}
          {vis.grid && line('grid', C.grid)}
          {vis.batt && line('batt', C.batt)}
          {vis.load && line('load', C.load)}
          {vis.pv && line('pv', C.pv)}
        </g>
        {/* SOC drawn last so it sits on top of the power series (right axis) */}
        {vis.soc && <path d={socD} fill="none" stroke={C.soc} strokeWidth="1.1" strokeOpacity="0.9" />}
      </>
    );
  }, [hasData, pts, scale.ticks, lo, hi, m.l, m.t, innerW, innerH, mobile, gaps, heldKey, vis.pv, vis.load, vis.grid, vis.batt, vis.soc]);

  // ---------------------------- DAY (power) ----------------------------
  function renderDay() {
    // Index over ALL points: the series is a complete 5-min grid with nulls where
    // the logger was offline, so index ↔ time-of-day stays aligned across gaps.
    const lastIdx = pts.length - 1;
    const x = i => m.l + (i / DAY_LAST) * innerW;
    const y = v => m.t + innerH - ((v - lo) / (hi - lo)) * innerH;   // power → left axis (kW)
    const ysoc = s => m.t + innerH - (s / 100) * innerH;            // SOC → right axis (independent, 0–100%)

    const hp = hover != null ? pts[hover] : null;
    const idxFromX = (clientX, el) => {
      if (lastIdx < 0) return null;
      if (svgLeftRef.current == null) svgLeftRef.current = el.getBoundingClientRect().left;
      return idxFromPointer(clientX, el, m, innerW, lastIdx, svgLeftRef.current);
    };
    // drag-to-range is a mouse interaction; on touch layouts the synthetic mouse
    // events from taps would pop the range panel over the plot, so skip it
    const onDown = e => { if (lastIdx < 0) return; svgLeftRef.current = e.currentTarget.getBoundingClientRect().left; if (mobile) { setHover(idxFromX(e.clientX, e.currentTarget)); return; } const i = idxFromX(e.clientX, e.currentTarget); dragRef.current = { i0: i, i1: i }; setSel(null); setHover(null); setDrag({ i0: i, i1: i }); };
    const onMove = e => { const i = idxFromX(e.clientX, e.currentTarget); if (dragRef.current) { if (i !== dragRef.current.i1) { dragRef.current = { i0: dragRef.current.i0, i1: i }; setDrag({ i0: dragRef.current.i0, i1: i }); } } else setHover(i); };
    const onUp = () => { const d = dragRef.current; if (d) { dragRef.current = null; const a = Math.min(d.i0, d.i1), b = Math.max(d.i0, d.i1); setDrag(null); setSel(b - a >= 1 ? [a, b] : null); } };
    const band = drag ? [Math.min(drag.i0, drag.i1), Math.max(drag.i0, drag.i1)] : sel;
    return (
      <svg width={width} height={height} className="chart-svg" style={{ cursor: 'crosshair' }}
        onMouseEnter={e => { svgLeftRef.current = e.currentTarget.getBoundingClientRect().left; }}
        onMouseDown={onDown}
        onMouseUp={onUp}
        onMouseLeave={() => { svgLeftRef.current = null; setHover(null); onUp(); }}
        onMouseMove={onMove}
        onTouchStart={e => { svgLeftRef.current = e.currentTarget.getBoundingClientRect().left; if (e.touches[0]) setHover(idxFromX(e.touches[0].clientX, e.currentTarget)); }}
        onTouchMove={e => e.touches[0] && setHover(idxFromX(e.touches[0].clientX, e.currentTarget))}>
        {staticPlot}

        {band && (
          <g>
            <rect x={x(band[0])} y={m.t} width={Math.max(1, x(band[1]) - x(band[0]))} height={innerH} fill="rgba(var(--ink-rgb),0.07)" stroke="rgba(var(--ink-rgb),0.4)" strokeDasharray="3 3" />
            {(() => {
              const a = pts[band[0]], bEnd = pts[band[1]];
              if (!a) return null;
              if (!bEnd || band[1] === band[0]) {
                return <text x={Math.max(m.l + 16, x(band[0]))} y={m.t - 5} textAnchor="middle" className="ax" fillOpacity="0.9">{HM(a.t)}</text>;
              }
              // Two separate labels collide once the band is narrower than they are
              // wide (~34px each). Below that, draw one "start – end" label centred on
              // the band instead of letting the timestamps overlap into mush.
              const x0 = x(band[0]), x1 = x(band[1]);
              if (x1 - x0 < 78) {
                const cx = Math.min(m.l + innerW - 44, Math.max(m.l + 44, (x0 + x1) / 2));
                return <text x={cx} y={m.t - 5} textAnchor="middle" className="ax" fillOpacity="0.9">{HM(a.t)} – {HM(bEnd.t)}</text>;
              }
              return (
                <>
                  <text x={Math.max(m.l + 16, x0)} y={m.t - 5} textAnchor="middle" className="ax" fillOpacity="0.9">{HM(a.t)}</text>
                  <text x={Math.min(m.l + innerW - 16, x1)} y={m.t - 5} textAnchor="middle" className="ax" fillOpacity="0.9">{HM(bEnd.t)}</text>
                </>
              );
            })()}
          </g>
        )}

        {hp && (
          <g>
            <line x1={x(hover)} x2={x(hover)} y1={m.t} y2={m.t + innerH} stroke="rgba(var(--ink-rgb),0.25)" />
            {['pv', 'load', 'batt', 'grid'].filter(k => vis[k] && hp[k] != null).map(k => (
              <circle key={k} cx={x(hover)} cy={y(hp[k])} r="3" fill={C[k]} stroke="var(--panel)" strokeWidth="1.5" />
            ))}
            {vis.soc && hp.soc != null && <circle cx={x(hover)} cy={ysoc(hp.soc)} r="3" fill={C.soc} stroke="var(--panel)" strokeWidth="1.5" />}
          </g>
        )}
      </svg>
    );
  }

  function tooltip() {
    if (sel || drag || hover == null || !hasData) return null;  // range mode suppresses the point tooltip
    const p = pts[hover]; if (!p || p.pv == null) return null;
    const px = m.l + (hover / DAY_LAST) * innerW;
    // A phone has no room for the box beside the line, so only the time sits on top of it: the
    // chips above already show each hovered value (SOLAR-921). Kept over the plot (about 52 px
    // wide), clear of the kW caption and the 100% label at the day's ends
    if (mobile) return (
      <div className="chart-tip chart-tip-time" style={{ left: Math.max(m.l + 26, Math.min(m.l + innerW - 26, px)), top: m.t - 22 }}>
        <div className="tip-time">{HM(p.t)}</div>
      </div>
    );
    // Sit beside the crosshair rather than in a far corner — on a wide screen the old
    // fixed corner meant reading a value a whole screen-width from the point it
    // described. Flips to the other side of the cursor near the right edge, and is
    // clamped so it can never hang off either end.
    const left = tipLeftFor(px, width);
    const rows = [
      ['Solar', p.pv, C.pv, 'W'],
      ['Battery', p.batt, C.batt, 'W'], // + = the house is using it, − = charging
      ['Grid', p.grid == null ? null : Math.abs(p.grid), C.grid, 'W'], // no sign and no word, as the chips: the line says which way (SOLAR-921)
      ['Home', p.load, C.load, 'W'],
      ['Charge', p.soc, C.soc, '%'],
    ].filter((r, i) => has(['pv', 'batt', 'grid', 'load', 'soc'][i]));
    return (
      <div className="chart-tip" style={{ left, top: 24 }}>
        {/* cloud-recovered points no longer announce themselves here; `p.est` still
            marks them in the data if that ever wants surfacing again */}
        <div className="tip-time">{HM(p.t)}</div>
        {rows.map(([l, v, c, u]) => (
          <TipRow key={l} color={c} label={l}>{u === 'W' ? fmtPower(v) : v + ' ' + u}</TipRow>
        ))}
      </div>
    );
  }

  // Totals over a drag-selected time range (energy = ∫ power dt across the points).
  function rangeSummary() {
    if (!sel || !hasData || !pts[sel[1]]) return null; // a new day's empty graph has no such range
    const [a, b] = sel;
    // est (cloud-recovered) points count: they're part of history. The chart's −batt is charging
    // solar and home net a negative reading off, as the sums before SOLAR-801 did (Sol)
    const net = (get) => { const [pos, neg] = rangeKwh(raw, a, b, get); return pos - neg; };
    const gen = net(p => p.pv), cons = net(p => p.load);
    const [gImp, gExp] = rangeKwh(raw, a, b, p => p.grid), [bDis, bChg] = rangeKwh(raw, a, b, p => p.batt);
    const soc0 = pts[a].soc, soc1 = pts[b].soc;
    const dSoc = (soc0 != null && soc1 != null) ? soc1 - soc0 : null;
    return (
      <RangeTip t0={pts[a].t} t1={pts[b].t} onClear={() => setSel(null)}>
        <TipRow color={C.pv} label="Generated">{fmtKwh(gen)}</TipRow>
        <TipRow color={C.load} label="Home">{fmtKwh(cons)}</TipRow>
        {hasGrid && <TipRow color={C.grid} label="Grid in / out">{fmtKwh(gImp)} / {fmtKwh(gExp)}</TipRow>}
        {hasBatt && <TipRow color={C.batt} label="Batt chg / dis">{fmtKwh(bChg)} / {fmtKwh(bDis)}</TipRow>}
        {hasBatt && dSoc != null && <TipRow color={C.soc} label="Charge">{soc0}% → {soc1}% ({dSoc >= 0 ? '+' : ''}{dSoc}%)</TipRow>}
      </RangeTip>
    );
  }

  const legend = [['pv', 'Solar', C.pv], ['batt', 'Battery', C.batt], ['grid', 'Grid', C.grid], ['load', 'Home', C.load], ['soc', 'Charge', C.soc]].filter(([k]) => has(k));

  // The server sends no series until today has its first reading (`approx`, 0099).
  // A past day with nothing: still being fetched (fresh link, 0048), before the
  // 60 days the fetch reaches, or a real gap. Say which.
  // While an import runs (newest day first, SOLAR-171), an empty day between its floor and the
  // newest day still to come may still come (history.progress, SOLAR-686).
  const sync = plantNow.sync;
  const pastMsg = sync && sync.fetching && sync.minutesTo && date >= sync.floor && date <= sync.minutesTo
    ? 'Not fetched yet.'
    : sync && sync.fetching && date < sync.floor ? 'Older than 60 days, so not available.'
    : 'No readings for this day.';
  const emptyMsg = loading ? 'Loading…'
    : isToday && silent ? 'No readings today.'
    : isToday ? emptyText(plantNow.days, 'Loading today’s data…') : pastMsg;

  // Today: the start of the last 5-minute slot drawn, so the chart says how old its end is; none while
  // hovering (the tip has its time) or on a past day (SOLAR-979)
  // hidden, not removed, so the bar keeps its height and the plot doesn't move
  const lastAt = isToday && hasData && real.length > 0
    && <span className="hv-lag mono" style={hover != null ? { visibility: 'hidden' } : undefined}>5-min average, {HM(real[real.length - 1].t)}</span>;
  // No count of missing minutes: most are single minutes inside a five-minute bucket the graph
  // cannot show, and a hole long enough to matter already breaks the lines.
  return (
    <ChartShell today={isToday} bar={<DateBar pick={pick} earliest={earliest} locked={locked}>{lastAt}</DateBar>} plotRef={ref} height={height}
      chips={legend.map(([k, l, c]) => ({ key: k, color: c, label: l, value: chipVal(k), active: vis[k], onClick: () => toggle(k) }))}
      plot={hasData && renderDay()} loading={loading || (isToday && !dayData)} empty={emptyMsg}>
      {tooltip()}
      {rangeSummary()}
    </ChartShell>
  );
}

export { HistoryView };
export { CalendarPop, CalIcon, dayFace, seriesPath, seriesArea }; // Your data's From and To (tabs.js)
