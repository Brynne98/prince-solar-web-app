#!/usr/bin/env node
/**
 * Keeps the app on its own components (see COMPONENTS.md). Run by `npm test`; exit 1 on a finding.
 *
 *  1. Dead CSS: a class in index.html's <style> that no .jsx, .js, .ts or .html under public/ uses.
 *     Classes the code builds at run time ('status-' + s.status) count as used by their prefix.
 *  2. Rebuilt components: markup or helpers that already exist in the shared set, made again.
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const PUB = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'public');
const read = (f) => fs.readFileSync(path.join(PUB, f), 'utf8');
const src = fs.readdirSync(PUB).filter(f => /\.(jsx|js|ts|html)$/.test(f) && f !== 'sw.js');
const jsx = src.filter(f => f.endsWith('.jsx'));
const problems = [];

// ---- 0. no inline scripts (SOLAR-352) ----
// The site's CSP (_headers) has no 'unsafe-inline': a <script> with code in it is blocked live
// but runs locally. JSON data blocks are not run, so they may stay.
for (const f of src.filter(f => f.endsWith('.html'))) {
  for (const m of read(f).matchAll(/<script(?![^>]*\bsrc=)(?![^>]*application\/(?:ld\+)?json)[^>]*>([\s\S]*?)<\/script>/g))
    if (m[1].trim()) problems.push(`${f}: inline <script> is blocked by the CSP: move it to a .js file`);
}

// ---- 0a. search answers match the page (SOLAR-216) ----
// A FAQPage block (ld+json) repeats the page's <details> questions for Google and AI answers.
// Each question and answer must read the same as on screen, so an edit to one is made to both.
for (const f of src.filter(f => f.endsWith('.html'))) {
  const page = read(f);
  const text = (h) => h.replace(/<[^>]+>/g, '').replace(/&amp;/g, '&').replace(/&nbsp;/g, ' ').replace(/\s+/g, ' ').trim();
  const shown = new Map([...page.matchAll(/<details[^>]*><summary>([\s\S]*?)<\/summary>([\s\S]*?)<\/details>/g)].map(m => [text(m[1]), text(m[2])]));
  for (const m of page.matchAll(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/g)) {
    let data;
    try { data = JSON.parse(m[1]); } catch (e) { problems.push(`${f}: ld+json does not parse: ${e.message}`); continue; }
    const faq = (data['@graph'] || [data]).find(x => x['@type'] === 'FAQPage');
    for (const q of faq?.mainEntity || []) {
      if (!shown.has(q.name)) problems.push(`${f}: FAQ data asks "${q.name}" but no <details> on the page does`);
      else if (shown.get(q.name) !== q.acceptedAnswer.text) problems.push(`${f}: FAQ data answer for "${q.name}" differs from the page`);
    }
  }
}

// ---- 0b. one release (SOLAR-423) ----
// Errors and events from the edge functions carry the same app_version as the web app's.
{
  const web = read('config.js').match(/APP_VERSION = '([^']+)'/)?.[1];
  const edge = fs.readFileSync(path.join(PUB, '..', 'supabase/functions/_shared/errors.ts'), 'utf8').match(/APP_VERSION = "([^"]+)"/)?.[1];
  if (!web || web !== edge) problems.push(`supabase/functions/_shared/errors.ts: APP_VERSION is ${edge}, config.js has ${web}: set both`);
}

// ---- 1. dead CSS ----
// SOLAR-1008: app styles live in public/app.css (bundled into public/build/app.<hash>.css);
// fall back to index.html's <style> if present.
const html = read('index.html');
const cssFile = fs.existsSync(path.join(PUB, 'app.css')) ? 'app.css' : 'index.html';
const styleStart = cssFile === 'app.css' ? 0 : html.indexOf('<style>');
const styleEnd = cssFile === 'app.css' ? 0 : html.indexOf('</style>');
const rawCss = cssFile === 'app.css' ? read('app.css') : html.slice(styleStart, styleEnd);
const css = rawCss.replace(/\/\*[\s\S]*?\*\//g, (c) => c.replace(/[^\n]/g, ' '));
const corpus = src.map(f => f === 'index.html' && cssFile === 'index.html' ? html.slice(0, styleStart) + html.slice(styleEnd) : read(f)).join('\n');
const used = new Set(corpus.match(/[A-Za-z_][\w-]*/g));
const prefixes = [...corpus.matchAll(/([a-z][\w-]*-)['"`]\s*\+|([a-z][\w-]*-)\$\{/g)].map(m => m[1] || m[2]);
const lineOf = (i) => css.slice(0, i).split('\n').length + (cssFile === 'app.css' ? 0 : html.slice(0, styleStart).split('\n').length - 1);
const dead = new Map();
for (const m of css.matchAll(/([^{}]+)\{/g)) {
  const sel = m[1];
  if (/^\s*@/.test(sel) || /^\s*(from|to|\d+%)/.test(sel)) continue;
  for (const c of sel.matchAll(/\.([A-Za-z_][\w-]*)/g)) {
    const name = c[1];
    if (used.has(name) || prefixes.some(p => name.startsWith(p))) continue;
    if (!dead.has(name)) dead.set(name, lineOf(m.index + sel.search(/\S/)));
  }
}
for (const [name, line] of dead) problems.push(`${cssFile}:${line} .${name} is not used anywhere: delete the rule`);

// ---- 2. rebuilt components ----
const rules = [
  [/<select\b/, 'a native <select>: use PickMenu (app.jsx)'],
  [/type=["']date["']/, 'a native date input: use DayField (tabs.jsx) or CalendarPop (chart.jsx)'],
  [/<input[^>]*type=["']checkbox["']/, 'a checkbox: use Switch or Toggle (components.jsx)'],
  [/<[a-z][\w-]*\s[^>]*\stitle=["{]/, 'a title= tooltip on an element: use Tip (components.jsx)'],
  [/className=["']skel["']/, 'a raw .skel: use Skeleton (components.jsx)'],
  [/toLocaleDateString\(['"]en-CA['"]\)/, 'a hand-made YYYY-MM-DD: use plantDateStr or shiftDate (components.jsx)', 'components.jsx'],
  [/window\.confirm\(|[^.\w]confirm\(['"`]/, 'the browser confirm(): use ConfirmCard (tabs.jsx)'],
  [/window\.alert\(|[^.\w]alert\(['"`]/, 'the browser alert(): use toast (app.jsx)'],
  [/className=["']tip-row["']/, 'a hand-made tooltip row: use TipRow (components.jsx)', 'components.jsx'],
  [/className=\{?["']meter\b/, 'a hand-made progress bar: use Meter (components.jsx)', 'components.jsx'],
  [/className=["']login-card["']/, 'a hand-made sign-in card: use AuthCard (auth.jsx)', 'auth.jsx'],
  [/Promise\.race\(/, 'a hand-made timeout: use withTimeout (link.jsx)', 'link.jsx'],
  // SOLAR-676: the 5-minute points are averages; their top is not the day's peak
  [/\(!pk \|\| p\.\w+ > pk\.\w+\)/, 'a peak taken from the 5-minute points: use dayPeak (data.jsx)', 'data.jsx'],
  // SOLAR-707: readings refresh on one clock and one store; a chart's legend is Legend
  [/addEventListener\(['"](visibilitychange|online)['"]/, 'a refresh of its own on coming back: use pageClock (plant-store.mjs) or useUpdates (app.jsx)'],
  [/className=["']legend-row["']/, 'a hand-made legend row: use Legend (chart.jsx)', 'chart.jsx'],
  // SOLAR-801: a dragged range's kWh and its card, once for every chart
  [/className=["']chart-range["']|\/ 1000 \* dt\b/, 'a dragged range worked out by hand: use rangeKwh and RangeTip (chart.jsx)', 'chart.jsx'],
  [/getItem\(['"]synsynk\.tab/, 'reading the saved tab by hand: use savedTab (app.jsx)', 'app.jsx'],
  // SOLAR-641: account, plan, price and history lines come from the text catalog, filled from
  // api_account_state; the old billing reads worked them out on each screen
  [/['"]api_(billing_\w+|plant_picks?|link_status)['"]/, 'an old billing read: use useAccount and AccountText (link.jsx, _shared/text.ts)'],
  // SOLAR-794: money and a change's words have one formatter for the app and the emails
  [/style:\s*['"]currency['"]|\.toFixed\(1\)\s*:\s*String\(Math\.round/, 'money or a change worded by hand: use fmtMoneySmart, fmtKwh or TrendBadge (figures.ts moneyText, changeWords)'],
  [/\bPLAN_NAME\b|toLocaleString\(['"]en-US['"]\)/, 'a plan name or a price made on screen: use AccountText (_shared/text.ts), filled from api_account_state'],
  // SOLAR-795: today to lifetime, with their trends, are one set from the server, read in one place
  [/\.(figures|trends)\b|\bstate\??\.today\b|\b(a|agg|aggregate)\.(pv|load|gridFrom|gridTo|saved|independence|battChg|battDischg)Today\b/,
    'a period figure or trend read on its own: use periodFigs (data.jsx)', 'data.jsx'],
  // SOLAR-799: Today's figures and its 30-day bar are the server's (plants.now_build): no waiting 0,
  // no-grid 0 or 100%, or live bar made in the app
  [/\b(withLiveToday|todayZeroUntil)\b|hasGrid\s*\?\s*fig\b|!hasGrid\s*\?\s*0\b|selfSuff\s*=\s*100\b|\bwaiting:\s*true\b/,
    'a Today figure made in the app: the server sends it (plants.now_build, SOLAR-799)'],
  // SOLAR-800: Where it went and the best day are the server's (plants.day_shares, plants.best_day)
  [/\b(dayShares|dayTotals|bestDay|shownFlows|dayRow)\b/,
    'Where it went or a best day worked out in the app: use split and figures.best (plants.day_shares, plants.best_day, SOLAR-800)'],
  // SOLAR-904: one ring of shares, a day's kWh or the flow's % now; one set of state words
  [/<circle[^>]*strokeDashoffset/, 'a ring of parts made again: use SharePie (components.jsx)', 'components.jsx'],
  [/['"](powering the house|charging the battery|sending to the grid|Not making power|Making power|Sun is down|Not using power)['"]|['"](Mostly|All) from /i, 'a power-flow state word made again: use battWord, solarWord or homeWord (components.jsx)', 'components.jsx'],
];
const icons = [...read('app.jsx').matchAll(/^\s+\w+: '(<path d="[^"]+"\/>)/gm)].map(m => m[1].match(/d="([^"]+)"/)[1]);
for (const f of jsx) {
  read(f).split('\n').forEach((line, i) => {
    if (/reuse-check: allow/.test(line) || /^\s*(\/\/|\*|\/\*)/.test(line)) return;
    for (const [re, why, home] of rules) if (f !== home && re.test(line)) problems.push(`${f}:${i + 1} ${why}`);
    if (f !== 'app.jsx' || !/^\s+\w+: '<path/.test(line))
      for (const d of icons) if (line.includes(`d="${d}"`)) problems.push(`${f}:${i + 1} an icon NAV_ICONS already has: use <Icon id=…> (app.jsx)`);
  });
}

// ---- 2b. one type scale (SOLAR-344) ----
// Every font size in index.html is a --fs-* token. A px size outside :root, clamp() or calc() is a new step.
for (const m of css.matchAll(/font(?:-size)?:[^;{}]*?(?<![\w(-])(\d+(?:\.\d+)?)px/g)) {
  if (/clamp\(/.test(m[0])) continue;
  problems.push(`index.html:${lineOf(m.index)} font size ${m[1]}px: use a --fs-* token`);
}

// ---- 2c. one spacing and corner scale (SOLAR-345) ----
// Paddings, margins and gaps up to 40px are --sp-* tokens; corners are --r-* (or 50%).
// 0 and 1px (hairline nudges) pass; bigger offsets match another element's size and stay px.
for (const m of css.matchAll(/(?<![\w-])(padding|margin|gap|row-gap|column-gap|border(?:-[a-z]+)*-radius)(?:-[a-z]+)?\s*:([^;{}]*)/g)) {
  const val = m[2].replace(/clamp\([^)]*\)/g, '');
  for (const n of val.matchAll(/(\d+(?:\.\d+)?)px/g)) {
    const v = Number(n[1]);
    if (v <= 1 || (v > 40 && !/radius/.test(m[1]))) continue;
    problems.push(`index.html:${lineOf(m.index)} ${m[1]} ${v}px: use a --${/radius/.test(m[1]) ? 'r' : 'sp'}-* token`);
  }
}

// ---- 2d. one meaning per colour (SOLAR-346) ----
// The five power colours and the role colours (ok, warn, bad, accent) live on :root only.
// Elsewhere a hex or rgb() of one is a second copy that drifts: use var(--x) or
// rgba(var(--x-rgb), a). A focus, open or picked state takes --focus, never a power colour.
const ROLE_HEX = /#(3ddc84|84cc16|a78bfa|facc15|f87171|22d3ee|60a5fa|f97316|f43f5e|f59e0b|ef4444)\b/i;
const ROLE_RGB = /rgba?\(\s*(61,\s*220,\s*132|132,\s*204,\s*22|167,\s*139,\s*250|250,\s*204,\s*21|248,\s*113,\s*113|34,\s*211,\s*238|96,\s*165,\s*250|249,\s*115,\s*22|244,\s*63,\s*94|245,\s*158,\s*11|239,\s*68,\s*68)\b/;
// Light mode (SOLAR-318): a white or black wash written raw stays dark-only.
const RAW_TINT = /rgba?\(\s*(255,\s*255,\s*255|0,\s*0,\s*0)\b/;
for (const m of css.matchAll(/([^{}]*)\{([^{}]*)\}/g)) {
  for (const d of m[2].matchAll(/([\w-]+)\s*:([^;]*)/g)) {
    if (d[1].startsWith('--') || /url\(/.test(d[2])) continue;
    const at = lineOf(m.index + m[1].length + 1 + d.index);
    if (ROLE_HEX.test(d[2]) || ROLE_RGB.test(d[2])) problems.push(`index.html:${at} a raw power or status colour: use var(--…) from :root`);
    if (RAW_TINT.test(d[2])) problems.push(`index.html:${at} a raw white or black tint: use rgba(var(--ink-rgb), a) or rgba(var(--shade-rgb), a) so it flips with the theme`);
    if (/:focus|\.open\b|\[aria-expanded|\.on\b/.test(m[1]) && /(border|outline)/.test(d[1]) && /var\(--(pv|batt|grid|load|soc)\)/.test(d[2]))
      problems.push(`index.html:${at} a power colour marks focus or a pick: use var(--focus)`);
  }
}
for (const f of jsx) {
  read(f).split('\n').forEach((line, i) => {
    if (/reuse-check: allow/.test(line) || /^\s*(\/\/|\*|\/\*)/.test(line) || f === 'components.jsx' && /^\s+(pv|batt|grid|load|soc):/.test(line)) return;
    if (ROLE_HEX.test(line) || ROLE_RGB.test(line)) problems.push(`${f}:${i + 1} a raw power or status colour: use COLORS (components.jsx) or var(--…)`);
    if (RAW_TINT.test(line)) problems.push(`${f}:${i + 1} a raw white or black tint: use rgba(var(--ink-rgb), a)`);
  });
}

// Emails can't read CSS variables, so email.ts keeps its own copy: it must match :root.
const mail = fs.readFileSync(path.join(PUB, '..', 'supabase', 'functions', '_shared', 'email.ts'), 'utf8');
// SOLAR-794: the emails' money and change words are figures.ts's, the app's
mail.split('\n').forEach((line, i) => {
  if (/"R" \+|style: "currency"|\.toFixed\(1\) : String\(Math\.round/.test(line)) problems.push(`email.ts:${i + 1} money or a change worded by hand: use moneyText or changeWords (figures.ts)`);
});
// Light first (SOLAR-961): C and ACCENT are the light theme's text colours, C_DARK is :root.
const lightCss = css.match(/:root\[data-theme="light"\]\s*\{[^}]*\}/)?.[0] ?? '';
const cDark = mail.match(/const C_DARK[^{]*\{([^}]*)\}/)?.[1] ?? '';
for (const [k, v, lk] of [['pv', 'solar', 'pv-text'], ['load', 'home', 'load-text'], ['grid', 'grid', 'grid-text'], ['soc', 'cyan', 'soc-text'], ['batt', 'batt', 'batt-text'], ['ok', 'ok', 'ok'], ['warn', 'warn', 'warn'], ['bad', 'bad', 'bad'], ['accent', 'ACCENT', 'accent']]) {
  const pairs = [['light', lightCss.match(new RegExp('--' + lk + ':\\s*(#[0-9a-f]{6})', 'i'))?.[1], mail.match(new RegExp('\\b' + v + '(?::| =)\\s*"(#[0-9a-f]{6})"', 'i'))?.[1], lk]];
  pairs.push(['dark', css.match(new RegExp('--' + k + ':\\s*(#[0-9a-f]{6})', 'i'))?.[1], v === 'ACCENT' ? mail.match(/\bACCENT_DARK = "(#[0-9a-f]{6})"/i)?.[1] : cDark.match(new RegExp('\\b' + v + ':\\s*"(#[0-9a-f]{6})"', 'i'))?.[1], k]);
  for (const [mode, app, em, name] of pairs)
    if (!app || !em || app.toLowerCase() !== em.toLowerCase()) problems.push(`email.ts ${mode} ${v} is ${em ?? 'missing'}, index.html ${mode} --${name} is ${app ?? 'missing'}: keep them the same`);
}

// ---- 2e. one focus ring (SOLAR-343) ----
// :root's `:focus-visible` draws the only ring: 2px in --focus. A focus rule may move it
// (offset, radius) but not hide it or recolour it. Text fields mark focus with a --focus
// border instead, so input/.input/.fs-in/.fs-cnt/.pop-dlg rules may drop the outline.
for (const m of css.matchAll(/([^{}]*)\{([^{}]*)\}/g)) {
  const sel = m[1].trim();
  if (!/:focus/.test(sel) || sel === ':focus:not(:focus-visible)') continue;
  const at = lineOf(m.index + m[1].length);
  const o = m[2].match(/(?<![\w-])outline\s*:([^;]*)/)?.[1].trim();
  const field = /input|\.input|\.fs-in|\.fs-cnt|\.pop-dlg|textarea/.test(sel);
  if (o && /^(none|0)$/.test(o) && !field) problems.push(`index.html:${at} outline: none on focus: keyboard users lose the ring`);
  if (o && !/^(none|0)$/.test(o) && !/var\(--focus\)/.test(o)) problems.push(`index.html:${at} a focus ring not in var(--focus)`);
  if (/outline-color\s*:(?![^;]*var\(--focus\))/.test(m[2])) problems.push(`index.html:${at} a focus ring not in var(--focus)`);
}
// An email's backup link says where it goes, not "Click here".
for (const f of [path.join(PUB, '..', 'supabase', 'functions', '_shared', 'email.ts'), ...fs.readdirSync(path.join(PUB, '..', 'supabase', 'templates')).map(t => path.join(PUB, '..', 'supabase', 'templates', t))])
  if (/>\s*click here\s*</i.test(fs.readFileSync(f, 'utf8'))) problems.push(`${path.basename(f)}: a link reads "Click here"; name where it goes`);

// ---- 2f. one icon line and three icon sizes (SOLAR-349) ----
// Icons are svg.ico: line var(--icon-stroke) in screen px (.ico * is non-scaling), size
// var(--icon-sm|md|lg). Charts, pies, the setup progress ring and the power-flow lines are
// drawings, not icons, and keep their own lines.
const NOT_ICON = /chart-svg|\.pie\b|fs-mini|\.ring\b|pflow-lane|mflow-inv/;
for (const m of css.matchAll(/([^{}]*)\{([^{}]*)\}/g)) {
  const sel = m[1].trim();
  if (!/\.ico\b|(^|[\s>+~,(])svg\b/.test(sel) || NOT_ICON.test(sel)) continue;
  for (const d of m[2].matchAll(/(?<![\w-])(width|height|stroke-width)\s*:([^;]*)/g)) {
    const v = d[2].trim();
    const ok = d[1] === 'stroke-width' ? v === 'var(--icon-stroke)' : /^var\(--icon-(sm|md|lg)\)$|^1em$/.test(v);
    if (!ok) problems.push(`index.html:${lineOf(m.index + m[1].length + 1 + d.index)} icon ${d[1]} ${v}: use var(--icon-${d[1] === 'stroke-width' ? 'stroke' : 'sm|md|lg'})`);
  }
}
// An icon drawn in a data: URI keeps the same 1.5 px line and a token size.
for (const m of css.matchAll(/url\("data:image\/svg\+xml,([^"]*)"\)([^;]*)/g)) {
  const at = lineOf(m.index);
  for (const w of m[1].matchAll(/stroke-width='([^']*)'/g)) if (w[1] !== '1.5' || !/non-scaling-stroke/.test(m[1])) problems.push(`index.html:${at} icon in a data: URI: stroke-width='1.5' with vector-effect='non-scaling-stroke'`);
  const size = m[2].match(/\/\s*([^\s;]+)/)?.[1];
  if (size && !/^var\(--icon-(sm|md|lg)\)$/.test(size)) problems.push(`index.html:${at} icon in a data: URI sized ${size}: use var(--icon-sm|md|lg)`);
}
// In jsx a line icon is <svg className="ico …"> with no width, height or strokeWidth of its own.
for (const f of jsx) {
  let inIcon = false;
  read(f).split('\n').forEach((line, i) => {
    if (/reuse-check: allow/.test(line)) return;
    const svg = line.match(/<svg\b[^>]*>/)?.[0];
    if (svg && !/chart-svg|className="pie"|pay-logo/.test(svg)) {
      const ico = /className="[^"]*\bico\b/.test(svg);
      if (ico && /\b(width|height|strokeWidth)=/.test(svg)) problems.push(`${f}:${i + 1} an .ico svg sets its own size or line: drop width/height/strokeWidth`);
      const w = +(svg.match(/\bwidth="(\d+)/)?.[1] || 0);
      if (!ico && w <= 40 && /stroke|width="\d/.test(svg)) problems.push(`${f}:${i + 1} an inline icon without className="ico": use Icon or svg.ico`);
      inIcon = ico;
    }
    // the power-flow box icons are drawn by flow.jsx's icon() into an svg.ico
    if (f === 'flow.jsx' && /const icon = \(/.test(line)) inIcon = true;
    if (inIcon && /strokeWidth=/.test(line)) problems.push(`${f}:${i + 1} strokeWidth inside an icon: the line is var(--icon-stroke)`);
    if (inIcon && (/<\/svg>/.test(line) || f === 'flow.jsx' && /^  };/.test(line))) inIcon = false;
  });
}

// ---- 2g. one motion scale (SOLAR-351) ----
// Every transition and animation times itself with var(--dur-fast|base|slow) and eases with
// var(--ease-out|in), so reduced motion (which zeroes the --dur-*) stops it too. Named
// exceptions keep their own timing: the loops (skeleton sweep, status breath, spinners, the
// power-flow dots), the one-off saved flash, and the autofill colour hold.
const MOTION_OK = /skel-sweep|status-breathe|\bspin\b|\bflow\b|sset-flash|9999s/;
const MOTION_RAW = /(?<![\w.-])\d*\.?\d+m?s\b|\b(ease|ease-in|ease-out|ease-in-out|linear)\b(?!-)|cubic-bezier|steps\(/;
for (const m of css.matchAll(/([^{}]*)\{([^{}]*)\}/g)) {
  const spinner = /\.spin\b|aria-busy/.test(m[1]);
  for (const d of m[2].matchAll(/(?<![\w-])((?:transition|animation)(?:-[a-z-]+)?)\s*:([^;]*)/g)) {
    if (MOTION_OK.test(d[2]) || (spinner && d[1] === 'animation-duration') || !MOTION_RAW.test(d[2].replace(/var\([^)]*\)/g, ''))) continue;
    problems.push(`index.html:${lineOf(m.index + m[1].length + 1 + d.index)} ${d[1]}: ${d[2].trim()}: time it with var(--dur-*) and var(--ease-*)`);
  }
}
for (const f of jsx) {
  read(f).split('\n').forEach((line, i) => {
    if (/reuse-check: allow/.test(line)) return;
    for (const d of line.matchAll(/\b(transition|animation)\s*:\s*(['"`])([^'"`]*)\2/g))
      if (!MOTION_OK.test(d[3]) && MOTION_RAW.test(d[3].replace(/var\([^)]*\)/g, ''))) problems.push(`${f}:${i + 1} ${d[1]} '${d[3]}': time it with var(--dur-*) and var(--ease-*)`);
  });
}

// ---- 2h. email buttons go somewhere (SOLAR-473) ----
// A button to the bare app address opens whatever page was last used, not what its label
// names. Each href (or the const it names) must carry a path or query after APP.
{
  const consts = Object.fromEntries([...mail.matchAll(/^const ([A-Z_]+) = (`[^`\n]*`|"[^"\n]*");/gm)].map(m => [m[1], m[2]]));
  const bare = (v) => v === 'APP' || /^`\$\{APP\}\/?`$/.test(v) || /^"https:\/\/app\.princesolarhub\.co\.za\/?"$/.test(v);
  // Every href, each branch of a ternary too (Finish setup), the const it names looked up.
  for (const m of mail.matchAll(/button: \{ label(?:: .*?)?, href: (.*?) \}(?=[ ,)}\n])/g)) {
    for (const href of m[1].split(/ [?:] /).slice(m[1].includes(' ? ') ? 1 : 0)) {
      if (bare(href) || bare(consts[href] ?? '')) problems.push(`email.ts:${mail.slice(0, m.index).split('\n').length} button href ${href} is the bare app address: link the page or dialog the label names`);
    }
  }
}

// ---- 2i. every email switch is in the app (SOLAR-569) ----
// An Unsubscribe link turns a switch off; the app must be able to turn it back on. Every
// switch private.email_switch (its function file) or notify's unsubscribe link names
// must be in EMAIL_KINDS (data.jsx) and have a row in tabs.jsx. The link is written once,
// in email.ts's OFFER_FOOTER.
{
  const last = 'private/email_switch.sql';
  const body = fs.readFileSync(path.join(PUB, '..', 'supabase', 'schemas', 'functions', last), 'utf8');
  const switches = new Set([...body.matchAll(/then '([a-z]+)'/g)].map(m => m[1]));
  const notify = fs.readFileSync(path.join(PUB, '..', 'supabase', 'functions', 'notify', 'index.ts'), 'utf8');
  for (const m of notify.matchAll(/unsubscribe\.html\?[^`"]*&k=([a-z]+)/g)) switches.add(m[1]);
  const kinds = (read('data.jsx').match(/const EMAIL_KINDS = \[([^\]]*)\]/) || ['', ''])[1];
  const tabs = read('tabs.jsx');
  for (const s of switches) {
    if (!kinds.includes(`'${s}'`)) problems.push(`email switch '${s}' (${last}) is not in EMAIL_KINDS (data.jsx): the app can't turn it back on`);
    if (!tabs.includes(`['${s}', `)) problems.push(`email switch '${s}' (${last}) has no row in Notifications (tabs.jsx)`);
  }
  const links = (mail.match(/Unsubscribe<\/a>/g) || []).length;
  if (links !== 1) problems.push(`email.ts has ${links} Unsubscribe links: write it once, in OFFER_FOOTER`);
}

// ---- 2i. one reading path (SOLAR-656) ----
// The per-inverter reading lives in _shared/poller.ts and saves through the handle in
// _shared/db.ts, so another host can run it. poll/index.ts calls it and keeps no copy, and
// neither poller.ts nor sunsynk.ts calls PostgREST's rpc around the handle.
{
  const FN = path.join(PUB, '..', 'supabase', 'functions');
  const fnRead = (f) => fs.readFileSync(path.join(FN, f), 'utf8');
  const shared = fnRead('_shared/poller.ts');
  for (const host of ['poll/index.ts']) {
    const code = fnRead(host);
    for (const m of shared.matchAll(/^export (?:async )?(?:function|const|type) ([A-Za-z_$][\w$]*)/gm))
      if (new RegExp(`^(?:export )?(?:async )?(?:function|const|let|type) ${m[1]}\\b`, 'm').test(code)) problems.push(`${host} declares ${m[1]} again: import it from _shared/poller.ts`);
  }
  for (const f of ['_shared/poller.ts', '_shared/plants.ts', '_shared/brands/sunsynk/api.ts'])
    if (/\bdb\s*\.\s*rpc\s*(?:<[^>]*>)?\s*\(|\bdb\s*\.\s*from\s*\(\s*["'`]plant_config["'`]/.test(fnRead(f))) problems.push(`${f}: a database call around the handle: use rpc() or dbHandle() from _shared/db.ts`);
}

// ---- 4. no migration patches function text (SOLAR-679 F7) ----
// pg_get_functiondef() + replace() edits a live body no file shows. A changed function is
// written whole (create or replace) from its file under supabase/schemas/functions/.
// These migrations did it before the rule and stay as they are.
{
  const MIG = path.join(PUB, '..', 'supabase', 'migrations');
  const before = new Set(['0252_billing_drop_old.sql', '0256_alert_queue_fixes.sql', '0257_notify_workers.sql',
    '0258_no_readings_future_start.sql', '0261_msg_outbox_push.sql', '0262_msg_outbox_email.sql',
    '0264_one_set_of_alert_words.sql', '0273_billing_lock_order.sql', '0274_add_plant_reminder.sql',
    '0276_payment_reminder.sql', '0279_plan_move_with_interval.sql']);
  for (const f of fs.readdirSync(MIG).filter(f => f.endsWith('.sql') && !before.has(f)))
    if (/pg_get_functiondef/i.test(fs.readFileSync(path.join(MIG, f), 'utf8').replace(/--[^\n]*/g, '')))
      problems.push(`supabase/migrations/${f}: pg_get_functiondef patches a function's text: write the whole function (supabase/schemas/functions/)`);
}

// Sign-in mail goes through Resend; the legal pages name Infobip only from the day it sends (SOLAR-658)
for (const f of fs.readdirSync(PUB).filter(f => f.endsWith('.html')))
  if (/infobip/i.test(fs.readFileSync(path.join(PUB, f), 'utf8'))) problems.push(`public/${f}: names Infobip, which sends no mail yet (SOLAR-658)`);

// ---- 5. market and vendor names stay in their own files (SOLAR-679 F20) ----
// A new place that names the time zone, the currency or a vendor makes the next market or
// vendor harder. Code only: app scripts, edge functions (not tests) and the function files
// (a migration repeats a whole function, so its file is what counts). Uses that were there on
// 2026-11-26 are in known-vendor-strings.json,
// per file and name; a file may not go above its count. When a step removes some, lower the
// counts with `node scripts/reuse-check.mjs --shrink` (it never raises one).
{
  const ROOT = path.join(PUB, '..');
  const NAMES = { 'Africa/Johannesburg': /Africa\/Johannesburg/g, ZAR: /\bZAR\b/g, sunsynk: /sunsynk/gi,
    paystack: /paystack/gi, resend: /\bresend/gi, infobip: /infobip/gi };
  // a vendor's own files: its adapter and its stand-in
  // a folder ends in '/': every file in it (SOLAR-681 R16: the SunSynk adapter is brands/sunsynk/)
  const OWN = { sunsynk: ['supabase/functions/_shared/brands/sunsynk/', 'supabase/functions/_shared/brands/index.ts',
    'supabase/functions/_shared/mock-sunsynk.mjs', 'supabase/functions/_shared/mock-fetch.mts'],
    resend: ['supabase/functions/resend-webhook/index.ts', 'supabase/functions/_shared/resend.ts'] };
  const walk = (d) => fs.existsSync(path.join(ROOT, d)) ? fs.readdirSync(path.join(ROOT, d), { recursive: true }).map(f => path.join(d, String(f))) : [];
  const files = [
    ...fs.readdirSync(PUB).filter(f => /\.(jsx|js)$/.test(f)).map(f => `public/${f}`),
    ...walk('supabase/functions').filter(f => /\.(ts|mts|mjs)$/.test(f) && !/_test\.ts$/.test(f)),
    ...walk('supabase/schemas').filter(f => f.endsWith('.sql')),
  ];
  const now = {};
  for (const f of files) {
    const text = fs.readFileSync(path.join(ROOT, f), 'utf8').split('\n').filter(l => !/reuse-check: allow/.test(l)).join('\n');
    for (const [name, re] of Object.entries(NAMES)) {
      if (OWN[name]?.some((o) => (o.endsWith('/') ? f.startsWith(o) : f === o))) continue;
      const n = (text.match(re) || []).length;
      if (n) (now[f] ||= {})[name] = n;
    }
  }
  const KNOWN = path.join(ROOT, 'scripts', 'known-vendor-strings.json');
  const known = JSON.parse(fs.readFileSync(KNOWN, 'utf8'));
  if (process.argv.includes('--shrink')) {
    const less = {};
    for (const [f, names] of Object.entries(known)) for (const [name, n] of Object.entries(names)) {
      const m = Math.min(n, now[f]?.[name] || 0);
      if (m) (less[f] ||= {})[name] = m;
    }
    fs.writeFileSync(KNOWN, JSON.stringify(less, null, 1) + '\n');
    console.log('known-vendor-strings.json: counts lowered to what the code has now');
  }
  for (const [f, names] of Object.entries(now)) for (const [name, n] of Object.entries(names)) {
    const k = known[f]?.[name] || 0;
    if (n > k) problems.push(`${f}: names ${name} ${n} time${n === 1 ? '' : 's'}, ${k} known: read it from settings or the vendor's own file, not a new hard-coded use`);
  }
}

// ---- 6. one way to a vendor, one history store (SOLAR-794 D) ----
// a) Inverter vendors are called from their adapter (_shared/brands/<brand>/) only: code outside it
//    gets the adapter from brands/index.ts and never names a host an adapter calls. The hosts are
//    read from the adapters themselves. The fake SunSynk (mock-*) stands in for a host, so it may.
// b) A reader moved onto the 5-minute blocks (plants.*_5m, SOLAR-790) reads no old history store
//    again; the blocks replace these (0362). The block builder converts them, so it may.
{
  const ROOT = path.join(PUB, '..');
  const BRANDS = 'supabase/functions/_shared/brands/';
  const walk = (d) => fs.readdirSync(path.join(ROOT, d), { recursive: true }).map(f => path.join(d, String(f)));
  const code = [...walk('supabase/functions').filter(f => /\.(ts|mts|mjs)$/.test(f) && !/_test\.ts$/.test(f)),
    ...walk('supabase/schemas').filter(f => f.endsWith('.sql')),
    ...fs.readdirSync(PUB).filter(f => /\.(jsx|js|html)$/.test(f)).map(f => `public/${f}`)];
  const text = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
  const adapter = (f) => f.startsWith(BRANDS) && f !== `${BRANDS}index.ts` && f !== `${BRANDS}types.ts`;
  const hosts = new Set(code.filter(adapter).flatMap(f => [...text(f).matchAll(/https?:\/\/([a-z0-9.-]+\.[a-z]{2,})/gi)].map(m => m[1].toLowerCase())));
  if (!hosts.size) problems.push(`${BRANDS}: no adapter names a host: this check reads them from there`);
  for (const f of code) {
    if (adapter(f) || /\/mock-[\w-]+\.m?[jt]s$/.test(f)) continue;
    text(f).split('\n').forEach((line, i) => {
      if (/reuse-check: allow/.test(line)) return;
      for (const h of hosts) if (new RegExp(`(?<![\\w.-])${h.replace(/\./g, '\\.')}`, 'i').test(line)) problems.push(`${f}:${i + 1} calls ${h} outside its adapter: add the call to ${BRANDS} and reach it through brandOf()`);
      if (f.startsWith('supabase/functions/') && !f.startsWith(BRANDS) && /["'][^"']*brands\/\w+\/[^"']*["']/.test(line))
        problems.push(`${f}:${i + 1} imports an adapter's own file: import from brands/index.ts`);
    });
  }
  const { scan } = await import('./owners-check.mjs');
  const OLD = ['public.plant_energy'];  // (the old 5-minute tables went in SOLAR-790 plan 2)
  for (const [f, { reads }] of scan()) {
    const allowed = [
      '/plants/blocks_build.sql',   // the builder: makes the blocks from the raw readings
      '/plants/minute_blocks.sql',  // the builder for the plant feed's minutes: must read them raw
      '/plants/past_days.sql',      // a cross-check against the brand's day rows: its second source is the point
      '/public/api_equipment.sql',  // a plant silent past the 8 days of raw: the newest volts and amps, which the blocks don't hold (SOLAR-790)
      '/billing/has_history.sql',   // only asks whether any history is stored, in any table: no figure (SOLAR-790 plan 3b)
    ];  // any other reader of the blocks and plant_energy (or an old table) fails
    if (allowed.some(a => f.endsWith(a)) || ![...reads].some(t => /^plants\.\w+_5m$/.test(t))) continue;
    for (const t of OLD) if (reads.has(t)) problems.push(`${f} reads the 5-minute blocks and ${t} too: read the blocks only`);
  }
}

if (problems.length) {
  console.log(problems.map(p => 'REUSE ' + p).join('\n'));
  console.log(`\n${problems.length} reuse finding${problems.length === 1 ? '' : 's'}. See COMPONENTS.md.`);
  process.exit(1);
}
console.log('reuse check: clean');
