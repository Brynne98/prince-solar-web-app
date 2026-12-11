// ============================================================================
// components.jsx — shared atoms + formatting helpers + the energy palette
// ============================================================================

// CSS variables, so charts and the flow follow Dark or Light (SOLAR-318). Values live on :root.
import React from 'react';
import { plantNow } from './data.jsx';
import { plantDateStr, plantTime } from './plant-day.mjs';
import { minutesText } from '../supabase/functions/_shared/text.ts';
import { energyParts, moneyText, moneySymbol as figMoneySymbol } from '../supabase/functions/_shared/figures.ts';
const COLORS = {
  pv: 'var(--pv)', // solar green
  batt: 'var(--batt)', // battery purple
  grid: 'var(--grid)', // grid yellow
  load: 'var(--load)', // load red
  soc: 'var(--soc)' // SOC (state of charge) cyan
};
// The same colours for small text: in light they are a darker shade that reads at 13 px
// (SOLAR-427); in dark they are the same as COLORS. Big numbers, bars and charts use COLORS.
const COLORS_TEXT = {
  pv: 'var(--pv-text)', batt: 'var(--batt-text)', grid: 'var(--grid-text)', load: 'var(--load-text)', soc: 'var(--soc-text)'
};

// ---- formatting -------------------------------------------------------------
// Live power: whole watts under 1 kW ("450 W"), kilowatts from there ("1.25 kW") (SOLAR-24).
// Power is never kWh; that is energy. Chart axes keep kW throughout, one unit per axis.
function fmtPowerParts(w) {
  if (w == null || isNaN(w)) return ['—', ''];
  if (Math.abs(w) < 999.5) return [String(Math.round(w) || 0), 'W'];
  return [(w / 1000).toFixed(2), 'kW'];
}
function fmtPower(w) {
  const [v, u] = fmtPowerParts(w);
  return u ? v + ' ' + u : v;
}
// Grid watts never carry a sign (SOLAR-791): the word says which way, + bought, − sent out.
// Any non-zero watts count; zero has no word.
const gridWord = (w) => w > 0 ? 'Importing' : w < 0 ? 'Exporting' : null;
// The battery's state in one set of words, the power flow's and Equipment's (SOLAR-803): the
// server's direction (agg.battState), no reading Not known.
const battWord = (state) => ({ charging: 'Charging', discharging: 'Powering the house', idle: 'Resting' })[state] || 'Not known';
// What solar is doing and where the home's power comes from, in one set of words (SOLAR-904),
// from the server's shares now (plants.flow_shares, [[part, %], ...]). No reading, no line.
// Solar: under 5 W, Sun is down at night (the server's, 18:00-06:00), else Not making power;
// 95% or more to one place names it, less is Mostly; making power with no shares yet, Making power.
// Home: under 5 W Not using power; 95% or more from one source All from, over half Mostly from,
// else each source over 5%, biggest first.
const SUN_WORD = { home: 'powering the house', battery: 'charging the battery', grid: 'sending to the grid' };
const FROM_WORD = { solar: 'solar', battery: 'the battery', grid: 'the grid' };
const byShare = (parts) => [...(parts || [])].sort((a, b) => b[1] - a[1]);
const capital = (s) => s[0].toUpperCase() + s.slice(1);
const solarWord = (w, parts, night) => {
  if (w == null) return null;
  if (w < 5) return night ? 'Sun is down' : 'Not making power';
  const [top] = byShare(parts);
  if (!top || !SUN_WORD[top[0]]) return 'Making power';
  return top[1] >= 95 ? capital(SUN_WORD[top[0]]) : 'Mostly ' + SUN_WORD[top[0]];
};
const homeWord = (w, parts) => {
  if (w == null) return null;
  if (w < 5) return 'Not using power';
  const from = byShare(parts).filter(p => FROM_WORD[p[0]]);
  if (!from.length) return null;
  if (from[0][1] >= 95) return 'All from ' + FROM_WORD[from[0][0]];
  if (from[0][1] > 50) return 'Mostly from ' + FROM_WORD[from[0][0]];
  const over = from.filter(p => p[1] > 5), names = (over.length ? over : from.slice(0, 1)).map(p => FROM_WORD[p[0]]);
  return 'From ' + (names.length > 1 ? names.slice(0, -1).join(', ') + ' and ' + names[names.length - 1] : names[0]);
};
const fmtGridPowerParts = (w) => fmtPowerParts(w == null ? w : Math.abs(w));
const fmtGridPower = (w) => [gridWord(w), fmtPower(w == null ? w : Math.abs(w))].filter(Boolean).join(' ');
// The hour it is AT THE PLANT, not on the viewer's device. An owner abroad, or a
// plant in another country, must see "typical at this hour" for the plant's hour.
// No zone: NaN, an hour that is no hour.
function plantHour(tz, d) {
  return Number(plantTime(d, tz, { hour: '2-digit', hour12: false })) % 24;
}
function fmtPlantTime(d, tz) {
  return plantTime(d, tz, { hour: '2-digit', minute: '2-digit' });
}
// a whole number of days on a YYYY-MM-DD, by the calendar alone (UTC), not any clock
function shiftDate(s, days) {
  const [y, m, d] = s.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d + days)).toISOString().slice(0, 10);
}
// A YYYY-MM-DD as words, "Fri 2 Oct" by default; opts for others ("2 October 2026").
// Read as UTC so the day never shifts with the device's zone.
/** @param {string} s @param {Intl.DateTimeFormatOptions} [opts] */
function dayText(s, opts = { weekday: 'short', day: 'numeric', month: 'short' }) {
  const [y, m, d] = s.split('-').map(Number);
  // en-GB says "Sept"; every other short month has three letters
  return new Date(Date.UTC(y, m - 1, d)).toLocaleDateString('en-GB', { ...opts, timeZone: 'UTC' }).replace(',', '').replace(/\bSept\b/, 'Sep');
}
/** Whole minutes as "12 min" / "2h 33m" / "23d 2h": the mail's own wording (text.ts minutesText, SOLAR-681 R23). */
const fmtDuration = (mins) => minutesText(mins);
// A plant's name, from any of its shapes (api_me's {id, name}, a login's {plant_id, plant_name}).
const plantLabel = (p) => p.name || p.plant_name || 'Plant ' + (p.id ?? p.plant_id);
// kWh as every screen and email shows it, from one function (figures.ts energyParts, SOLAR-715):
// text, or [number, unit] for big stat tiles
const fmtEnergyParts = (k, unit) => energyParts(k, unit); // unit: the server's shared one (plants.shown_unit)
const fmtKwh = (k) => (k == null || isNaN(k) ? '—' : energyParts(k).join(' '));
const fmtEnergySmart = fmtKwh;
// Money in the plant's currency (figures.ts moneyText, SOLAR-794): "R123.40", "R9,950", "R12.3k"
const fmtMoneySmart = (v) => moneyText(v, plantNow.currency);
// the symbol alone, for labels like "R/kWh"
const moneySymbol = () => figMoneySymbol(plantNow.currency);
// A clock time at the plant shown (SOLAR-445), not on the viewer's device.
function fmtTime(d, tz = plantNow.tz) {
  return fmtPlantTime(d, tz);
}

// ---- Card -------------------------------------------------------------------
// No coloured left edge: on a tab where every tile is the same subject it was six identical
// strips saying nothing, and where subjects differ the number already carries the colour.
function Card({ children, className = '', style = {}, ...rest }) {
  return (
    <div className={'card ' + className} style={style} {...rest}>
      {children}
    </div>);

}

// A bar filled to pct (0..100) in color.
const Meter = ({ pct, color }) => (
  <div className="meter"><div className="meter-fill" style={{ translate: (Math.max(0, Math.min(100, pct)) - 100) + '%', background: color }} /></div>
);

// ---- Big number stat tile (the "4 tabs" the user liked) ---------------------
// info: a (?) beside the label; the whole label opens it, as on MiniStat (SOLAR-348)
function StatTile({ label, value, unit, accent, sub, bar, loading, info }) {
  return (
    <Card className="stat-tile">
      <div className="stat-label">{info ? <Tip className="ml-text" text={info}>{label}<InfoDot bare /></Tip> : label}</div>
      {/* The placeholder is sized in the number's own font, so it is 44px on a desktop
          and 34px on a phone, like the number that replaces it. */}
      {loading
        ? <div className="stat-value"><span className="num" style={{ width: '65%' }}><Skeleton h="1em" /></span></div>
        : <div className="stat-value" style={{ color: accent }}>
            <span className="num">{value}</span>{unit && <span className="unit">{unit}</span>}
          </div>}
      {bar != null &&
      <Meter pct={bar} color={accent} />
      }
      {sub && <div className="stat-sub">{sub}</div>}
    </Card>);

}

// ---- Segmented control ------------------------------------------------------
// Every pick-one-of-a-few in the app is this one. disabled: drawn for real while its page loads.
// block: fills its row, the options sharing the width.
function Segmented({ options, value, onChange, size = 'md', label, className = '', disabled, block }) {
  return (
    <div className={'segmented seg-' + size + (block ? ' seg-block' : '') + (className ? ' ' + className : '')} role="group" aria-label={label}>
      {options.map((o) => {
        const val = typeof o === 'string' ? o : o.value;
        const lab = typeof o === 'string' ? o : o.label;
        return (
          <button key={val} type="button" className={'seg-btn' + (val === value ? ' active' : '')} aria-pressed={val === value}
          disabled={disabled} onClick={() => onChange(val)}>{lab}</button>);

      })}
    </div>);

}

// ---- Switch, and Toggle: a switch with its label --------------------------
// Every on/off in the app is this one. `label` names it when no <label> wraps it.
// loading: its value still on its way, so a shimmer in its place.
function Switch({ on, onChange, label, disabled, busy, loading }) {
  if (loading) return <Skeleton w={42} h={24} r={14} style={{ flex: 'none' }} />;
  return (
    <button type="button" className={'switch' + (on ? ' on' : '')} role="switch" aria-checked={on} aria-label={label}
            disabled={disabled} aria-busy={busy || undefined} onClick={() => onChange(!on)}>
      <span className="knob" />
    </button>);

}
function Toggle({ checked, onChange, label, hint, loading }) {
  const Row = loading ? 'div' : 'label';
  return (
    <Row className="toggle-row">
      <span className="toggle-text">
        <span className="toggle-label">{label}</span>
        {hint && <span className="toggle-hint">{hint}</span>}
      </span>
      <Switch on={checked} onChange={onChange} loading={loading} label={typeof label === 'string' ? label : undefined} />
    </Row>);

}

// A button whose request is on its way: off, marked busy, and saying so (busyText, e.g.
// "Saving…") in place of its words until it lands.
function BusyButton({ busy, busyText, disabled, type = 'button', className, onClick, children }) {
  return (
    <button type={type} className={className} onClick={onClick} disabled={!!busy || disabled} aria-busy={!!busy}>
      {busy && busyText ? busyText : children}
    </button>
  );
}

// One line of a chart's hover card: the series' dot, its name, its value (children).
// sq: a square dot, and the row in the dot's colour (an outage).
function TipRow({ color, label, sq, children }) {
  return (
    <div className="tip-row" style={sq ? { color } : undefined}>
      <span className={'tip-dot' + (sq ? ' tip-sq' : '')} style={{ background: color }} />
      <span className="tip-l">{label}</span><span className="tip-v mono">{children}</span>
    </div>
  );
}

// ---- Legend chip (clickable series toggle) ----------------------------------
function LegendChip({ color, label, value, active, onClick }) {
  const valStyle = active ? { color } : {};
  return (
    <button className={'legend-chip' + (active ? '' : ' off')} onClick={onClick}>
      {label}
      {value != null && <span className="legend-val" style={valStyle}>{value}</span>}
    </button>);

}

// ---- Skeleton ---------------------------------------------------------------
// A shimmering block standing in for content that hasn't arrived, so the page keeps its
// shape instead of collapsing to a spinner. `as` for a span inside a line of text; `children`,
// hidden, for a block sized and wrapped by typical words.
function Skeleton({ w = '100%', h = 14, r = 7, style = {}, className = '', as: Tag = 'div', children }) {
  return <Tag className={'skel ' + className} style={{ width: w, height: h, borderRadius: r, ...(children != null && { color: 'transparent' }), ...style }}>{children}</Tag>;
}

// A line of text still on its way, inline in the line's place. max: the widest it gets.
const SkelLine = ({ w, h = 12, max = '100%' }) => <Skeleton w={w} h={h} r={5} style={{ display: 'inline-block', verticalAlign: 'middle', maxWidth: max }} />;
// ---- Info tooltip dot -------------------------------------------------------
// On open, shift the 210px bubble so it stays 8px inside the window (SOLAR-26).
const placeBubble = (e) => {
  const r = e.currentTarget.getBoundingClientRect(), half = 105, mid = r.left + r.width / 2;
  const shift = Math.max(8 + half - mid, Math.min(0, window.innerWidth - 8 - half - mid));
  e.currentTarget.style.setProperty('--shift', Math.round(shift) + 'px');
  // near the top the sticky header would cover it, so it opens downward instead
  e.currentTarget.classList.toggle('below', r.top < 200);
};
// InfoDot's bubble on anything: hover, a tap or focus opens it. Every hint in the app is
// one of the two, never the browser's title, which a phone can't open. Its bubble is fixed
// to the window, so a box that clips (the flow's, a bar) can't cut it off; it follows on scroll.
const placeTip = (el) => {
  const r = el.getBoundingClientRect(), half = 105, mid = r.left + r.width / 2;
  const x = Math.max(8 + half, Math.min(window.innerWidth - 8 - half, mid));
  el.style.setProperty('--tx', Math.round(x) + 'px');
  // near the top a bubble above covers the header and controls, so it opens downward
  el.classList.toggle('below', r.top < 200);
  el.style.setProperty('--ty', Math.round(el.classList.contains('below') ? r.bottom + 9 : r.top - 9) + 'px');
  el.style.setProperty('--arrow', Math.round(mid - x) + 'px');
};
document.addEventListener('scroll', () => document.querySelectorAll('.tip:hover, .tip:focus').forEach(placeTip), true);
function Tip({ text, as: Tag = 'span', className = '', children, ...rest }) {
  const id = React.useId();
  if (!text) return <Tag className={className || undefined} {...rest}>{children}</Tag>;
  const place = (e) => placeTip(e.currentTarget);
  return (
    <Tag className={'tip ' + className} tabIndex={0} aria-describedby={id} onMouseEnter={place} onFocus={place} {...rest}>
      {children}<span id={id} className="info-bubble" role="tooltip">{text}</span>
    </Tag>);

}
const INFO_GLYPH = (
  <svg className="ico ico-sm" viewBox="0 0 16 16" aria-hidden="true">
    <circle cx="8" cy="8" r="7" />
    <path d="M6.1 6.3a1.95 1.95 0 1 1 2.8 1.75c-.55.3-.9.65-.9 1.25v.35" />
    <circle cx="8" cy="11.7" r="0.85" fill="currentColor" stroke="none" />
  </svg>);
// bare: the glyph alone, inside a Tip that holds the bubble (MiniStat's label)
function InfoDot({ text, bare }) {
  // aria-describedby ties the bubble to the dot, so a screen reader on the dot hears the
  // explanation instead of an unnamed note.
  const id = React.useId();
  if (bare) return <span className="info-dot" aria-hidden="true">{INFO_GLYPH}</span>;
  return (
    <span className="info-dot" tabIndex={0} aria-label="More about this" aria-describedby={id} onMouseEnter={placeBubble} onFocus={placeBubble}>
      {INFO_GLYPH}
      <span id={id} className="info-bubble" role="tooltip">{text}</span>
    </span>);

}

// ---- Section heading --------------------------------------------------------
function SectionTitle({ children, right }) {
  return (
    <div className="section-title">
      <span>{children}</span>
      {right && <span className="section-right">{right}</span>}
    </div>);

}

// The rows beside a SharePie (and its skeleton), centred in room for `slots` rows: a hidden copy
// of that many rows sits in the same grid cell, so the card keeps one height from day to day,
// with or without Not measured (SOLAR-928). A plain call, not a component, so tests see the rows.
const pieRows = (slots, rows) => (
  <div className="pie-rows" aria-hidden="true">
    <div className="pie-figs">{rows}</div>
    {slots > rows.length && <div className="pie-figs pie-room">{Array.from({ length: slots }, (_, i) => <div key={i}><span>{'\u00a0'}</span><b>0</b></div>)}</div>}
  </div>
);

// The lock beside a locked plant's name (Plants, the plant menu).
// Where a day's energy went or came from (SOLAR-332): a hollow pie of its parts
// ([name, kWh, colour]) with their sum in the middle, and each part's kWh beside it.
// empty: the note for a day with nothing to share out. The ring stays, bare, with the note in its
// middle, and the rows stay at 0.0, so the card keeps its height across midnight (SOLAR-345, SOLAR-844).
// slots: the most rows the card can ever list (pieRows).
function SharePie({ parts, word, empty, whole, slots = 0 }) {
  // whole: [the day total the bar shows, the page's colour]. A day with that total but no
  // readings to split it still shows the total, as one ring with no parts beside it (SOLAR-387).
  // Required: without it the ring's total would be a sum here, not the server's. Loud, not wrong (SOLAR-842).
  if (!whole) throw new Error('SharePie needs whole');
  const only = empty && whole[0] >= 0.05 ? whole : null;
  if (empty) parts = only ? [['', only[0], only[1]]] : parts.map(([l, , c]) => [l, 0, c]);
  // the server's total (day_shares' total; its rows add up to it), never a sum here (SOLAR-715)
  const total = whole[0];
  const R = 61, C = 2 * Math.PI * R, gap = parts.filter(d => d[1] > 0).length > 1 ? 3 : 0;
  const bare = empty && !only;
  const [n, u] = fmtEnergyParts(total);
  const label = (bare ? empty + ' ' : '') + word + ' ' + fmtKwh(total) + (only ? '' : ': ' + parts.map(d => d[0] + ' ' + fmtKwh(d[1])).join(', '));
  let at = 0;
  return (
    <div className={'pie-wrap' + (only ? ' whole' : '')}>
      <svg className="pie" viewBox="0 0 150 150" role="img" aria-label={label}>
        <circle className="pie-track" cx="75" cy="75" r={R} />
        {parts.map(([l, v, c]) => {
          const len = total > 0 ? v / total * C : 0;
          const arc = <circle key={l} cx="75" cy="75" r={R} stroke={c} strokeDasharray={Math.max(0, len - gap) + ' ' + C} strokeDashoffset={-at} transform="rotate(-90 75 75)" />;
          at += len;
          return arc;
        })}
        {bare ? <foreignObject x="31" y="47" width="88" height="56"><div className="pie-note">{empty}</div></foreignObject>
          : <><text x="75" y="74" className="pie-num">{n}<tspan className="pie-u" dx="3">{u}</tspan></text>
            <text x="75" y="94" className="pie-word">{word}</text></>}
      </svg>
      {only ? <div className="solar-note">{empty}</div> : pieRows(slots, parts.map(([l, v, c]) => {
        const [a, b] = fmtEnergyParts(v);
        return <div key={l}><span>{l}</span><b style={{ color: c }}>{a}<span className="u">{b}</span></b></div>;
      }))}
    </div>
  );
}

const LockIcon = () => (
  <svg className="lock-ico ico ico-sm" viewBox="0 0 16 16" aria-hidden="true">
    <rect x="3" y="7" width="10" height="7.5" rx="1.6" fill="currentColor" stroke="none" />
    <path d="M5.25 7V5.1a2.75 2.75 0 0 1 5.5 0V7" />
  </svg>
);
export { pieRows, LockIcon, COLORS, COLORS_TEXT, fmtPower, fmtPowerParts, fmtGridPower, fmtGridPowerParts, gridWord, battWord, solarWord, homeWord, SharePie, plantDateStr, shiftDate, dayText, fmtDuration, plantLabel, fmtKwh, fmtTime, plantHour, fmtPlantTime, Card, StatTile, Segmented, Switch, Toggle, LegendChip, SectionTitle, InfoDot, Tip, Skeleton, SkelLine, BusyButton, TipRow, Meter, fmtEnergySmart, fmtEnergyParts, fmtMoneySmart, moneySymbol };