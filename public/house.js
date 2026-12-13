// The setup pop-up's picture (SOLAR-963): a house drawn in lines, with the part the question
// is about lit in its power colour and wired to the inverter as on Live (flow.jsx). Drawn as an
// SVG string from plain numbers, so it redraws on every keystroke.
//
// id: the question on screen ('grid', 'rate', 'size', 'reserve', 'panels'; '' for none).
// v: what is typed so far, null where nothing is: { grid, rate, size, reserve, count, kw, sym }
// (count: panels typed by size; kw: their total).
// Until a figure is typed the picture shows a usual home: 12 panels, a 15 kWh battery, 20% reserve.
// shown: the battery modules drawn last time; added ones drop in.
const DEF = { count: 12, size: 15, reserve: 20 };

// Project from the nearest corner. Solid faces in the pop-up colour hide edges behind them.
const P = (x, y, z = 0) => [150 + x - y, 172 + .35 * (x + y) - z];
const xy = (p) => p.map(v => +v.toFixed(2)).join(',');
const mix = (p, q, t) => p.map((v, i) => v + (q[i] - v) * t);
const path = (d, attr = '') => `<path d="${d}" fill="none" ${attr}/>`;
const line = (p, q, attr) => path(`M${xy(p)}L${xy(q)}`, attr);
const polygon = (points) => `<polygon points="${points.map(xy).join(' ')}"/>`;
const face = (...points) => polygon(points.map(p => P(...p)));
const front = (x, y, z, w, h) => face([x, y, z], [x + w, y, z], [x + w, y, z + h], [x, y, z + h]);
const side = (x, y, z, d, h) => face([x, y, z], [x, y + d, z], [x, y + d, z + h], [x, y, z + h]);
const lid = (x, y, z, w, d) => face([x, y, z], [x + w, y, z], [x + w, y + d, z], [x, y + d, z]);
const box = (x, y, z, w, d, h) => front(x, y + d, z, w, h) + side(x + w, y, z, d, h) + lid(x, y, z + h, w, d);
const part = (key, active, body) => `<g class="hp-part${active ? ' on' : ''}" style="--c:var(--${key})">${body}</g>`;

// Live's flow line: idle, cut (dashed) or moving dots at the same 15-unit pitch.
function flowLine(d, key, active, broken = false) {
  if (!active) return path(d, broken
    ? 'stroke="rgba(var(--ink-rgb),.22)" stroke-width="2" stroke-dasharray="3 7"'
    : 'stroke="rgba(var(--ink-rgb),.08)" stroke-width="2.5"');
  return `<g stroke="var(--${key})">${path(d, 'stroke-opacity=".16" stroke-width="6"')}
    ${path(d, 'class="flow" stroke-width="2.2" stroke-dasharray="2 13"')}</g>`;
}

function grounds() {
  let s = `<g class="hp-fine">${box(-118, -104, -6, 171, 128, 6)}`;
  for (let y = 10; y < 24; y += 7) s += lid(-42, y, 0, 28, 6.8);   // paved entrance
  return s + box(-116, -89, 0, 4, 102, 9) + box(-116, 13, 0, 22, 4, 8) + '</g>';
}

function walls() {
  let s = front(-108, 0, 0, 108, 62) + face([0, 0, 0], [0, -88, 0], [0, -88, 62], [0, -44, 98], [0, 0, 62]);
  s += `<g class="hp-fine">${front(-108, 1, 0, 109, 5)}${side(1, -88, 0, 89, 5)}</g>`;
  for (const x of [-98, -68]) {
    s += front(x, 0, 18, 23, 27) + `<g class="hp-fine">${front(x + 2, 0, 20, 19, 23)}
      ${line(P(x + 11.5, 0, 20), P(x + 11.5, 0, 38))}${line(P(x + 2, 0, 38), P(x + 21, 0, 38))}
      ${box(x - 1, 0, 16, 25, 2, 2)}</g>`;
  }
  s += front(-38, 0, 5, 20, 40) + front(-36, 0, 5, 16, 38);
  return s + `<g class="hp-fine">${front(-33, 0, 23, 10, 17)}${line(P(-23, 0, 20), P(-23, 0, 17), 'stroke="var(--text)" stroke-width="1.8"')}
    ${box(-41, 0, 0, 26, 10, 2.5)}${box(-41, 0, 2.5, 26, 6, 2.5)}</g>`;
}

function garden() {
  return `<g transform="translate(${xy(P(-109, 5))})" stroke="var(--dim)">
    <path d="M0 -10C-11 -10 -14 -21 -10 -32Q-5 -49 1 -49C8 -49 13 -29 12 -23Q11 -10 0 -10Z"/>
    ${path('M0 0V-37M0 -19L-6 -26M0 -26L5 -32')}
  </g><g class="hp-fine">${box(-96, 3, 0, 43, 7, 6)}
    ${[-89, -77, -65].map(x => `<g transform="translate(${xy(P(x, 6, 6))})">
      <path d="M0 0Q-5 -1 -6 -7Q-2 -6 -1 -4Q-2 -8 0 -11Q3 -8 2 -4Q4 -7 7 -7Q5 -1 0 0Z"/>
    </g>`).join('')}</g>`;
}

function roof() {
  const eave = P(-114, 6, 57), peak = P(-114, -44, 98), ridge = P(6, -44, 98), end = P(6, 6, 57), far = P(6, -94, 57);
  const down = (p) => [p[0], p[1] + 4];
  return polygon([peak, ridge, far, P(-114, -94, 57)]) + polygon([eave, peak, ridge, end]) +
    polygon([eave, end, down(end), down(eave)]) + polygon([end, ridge, far, down(far), down(ridge), down(end)]) +
    line(peak, ridge, 'stroke-width="1.8"');
}

// Six columns at normal size; above 18 panels, eight across on the same roof. 24 at most.
function panels(count, active) {
  const n = Math.min(24, count), cols = n > 18 ? 8 : 6, rows = Math.ceil(n / cols);
  const on = (u, v) => P(-114 + 120 * u, 6 - 50 * v, 57 + 41 * v);
  const du = .88 / cols, dv = rows === 3 ? .28 : .4;
  let s = '', tap, anchor = on(.5, .5);
  for (let row = 0; row < rows; row++) {
    const len = Math.min(cols, n - row * cols);
    const v = .5 + (row - rows / 2) * dv + .023, top = v + dv - .046;
    for (let col = 0; col < len; col++) {
      const u = .5 + (col - len / 2) * du + .014, right = u + du - .028;
      s += polygon([on(u, v), on(right, v), on(right, top), on(u, top)]);
      s += line(on(u, (v + top) / 2), on(right, (v + top) / 2), 'stroke-width=".8" opacity=".68"');
      s += line(on((u + right) / 2, v), on((u + right) / 2, top), 'stroke-width=".8" opacity=".68"');
      if (row === 0) tap = on(right, (v + top) / 2);
      if (row === rows - 1) anchor = on(right, top);
    }
  }
  return { drawing: part('pv', active, s), tap, anchor };
}

function pylon(grid, active) {
  const base = P(45, -85), pole = (x, z) => [base[0] + x, base[1] - z];
  let s = '';
  const levels = [[0, 14], [24, 9], [45, 5], [69, 4], [87, 3], [105, 0]];
  for (let i = 1; i < levels.length; i++) {
    const [z, w] = levels[i - 1], [h, r] = levels[i];
    const near = pole(-.22 * w, z - .27 * w), next = pole(-.22 * r, h - .27 * r);
    s += line(near, next);
    for (const sign of [-1, 1]) {
      const foot = pole(sign * w, z), top = pole(sign * r, h);
      s += line(foot, top) + line(foot, near);
      if (w > 5) s += line(foot, next, 'stroke-width=".9"') + line(near, top, 'stroke-width=".9"');
      else if (r) s += line(foot, pole(-sign * r, h), 'stroke-width=".9"');
    }
  }
  let from;
  for (const [z, w] of [[87, 17], [69, 22]]) for (const sign of [-1, 1]) {
    const tip = pole(sign * w, z + sign * w * .35), end = [tip[0], tip[1] + 7];
    s += line(pole(sign * 3, z), tip) + line(pole(sign * 3, z + 8), tip) + line(tip, end);
    for (const dy of [3, 5]) s += line([tip[0] - 1.5, tip[1] + dy], [tip[0] + 1.5, tip[1] + dy]);
    if (sign === 1) s += path(`M${xy(end)}q9 5 16 -2`, 'opacity=".6"');
    else from = end;
  }
  const drawing = `<g opacity="${grid ? 1 : .42}">${active ? part('grid', true, s) : `<g stroke="var(--dim)">${s}</g>`}</g>`;
  return { drawing, from };
}

// On the gable wall: a box with Live's inverter screen and switch.
const inverter = () => `<g>${box(0, -69, 34, 6, 20, 24)}${side(6, -65, 45, 12, 8)}
  ${line(P(6, -62, 39), P(6, -56, 39), 'stroke-width="2"')}</g>`;

// The reserve: the battery filled up to it, with a dashed line and its % beside the stack.
function reserveGauge(corner, w, d, height, pct) {
  const right = [d, -.35 * d];
  // each face sheared along its base so both fills rise from the same corner
  const gauge = (width, sign, dashes) => `<g transform="matrix(${sign} -.35 0 1 0 0)" fill="var(--batt)" stroke="none">
    <rect class="hp-kept" y="${-height}" width="${width}" height="${height}" opacity=".9"/>
    <g class="hp-mark" stroke-linecap="butt">
      <path d="M0 0H${width}" stroke="var(--panel-2)" stroke-width="3.6" opacity=".9"/>
      <path d="M0 0H${width}" stroke="var(--text)" stroke-width="2.4" pathLength="${2 * dashes - 1}" stroke-dasharray="1 1"/>
    </g></g>`;
  const wide = pct > 99;
  return `<g transform="translate(${xy(corner)})" style="--height:${height};--reserve:${pct / 100}">
    ${gauge(w, -1, 2)}${gauge(d, 1, 5)}
    <g class="hp-mark"><g transform="translate(${xy(right)})" stroke="var(--batt)" stroke-width="1.6">
      <rect x="9" y="-11" width="${wide ? 54 : 44}" height="22" rx="11" fill="var(--panel)"/>
      <text x="${wide ? 36 : 31}" y="5" text-anchor="middle">${pct}%</text>
    </g></g></g>`;
}

// A stack of 5 kWh modules against the gable wall, in front of the inverter; 1 to 6 of them.
function battery(id, count, shown, pct) {
  const [x, y, w, d] = [8, -14, 8, 16], h = 11, height = h * count;
  let s = '';
  for (let m = 0; m < count; m++) {
    s += `<g ${m >= shown ? `class="hp-new" style="animation-delay:${(m - shown) * 70}ms"` : ''}>
      ${box(x - w, y - d, m * h, w, d, h)}
      ${line(P(x, y - d * .83, m * h + h / 2), P(x, y - d * .63, m * h + h / 2), 'stroke-width="2"')}</g>`;
  }
  const gauge = id === 'reserve' ? reserveGauge(P(x, y), w, d, height, pct) : '';
  // up off the top of the stack, arcing back into the inverter's face
  const top = P(x - w / 2, y - d / 2, height), c1 = P(x - w / 2, y - d / 2, height + 16);
  return { drawing: part('batt', id === 'size' || id === 'reserve', s) + gauge,
    cable: `M${xy(top)}C${xy(c1)} ${xy(P(3, -40, 44))} ${xy(P(3, -49, 44))}`, base: P(x, y - d) };
}

// A figure in a pill, on a dotted lead to the part it is about.
function pill(x, y, text, key, anchor) {
  const w = 20 + text.length * 7.3;
  x = Math.min(x, 325 - w / 2);
  return `<g stroke="var(--${key})">
    ${line(anchor, [x, y], 'stroke-dasharray="2 3" stroke-width="1.4"')}
    <rect x="${x - w / 2}" y="${y - 13}" width="${w}" height="26" rx="13" fill="var(--panel)" stroke-width="1.5"/>
    <text x="${x}" y="${y + 5}" text-anchor="middle">${text.replace(/[&<>"']/g, ch => '&#' + ch.charCodeAt(0) + ';')}</text></g>`;
}

// The picture, and how many battery modules it drew (the caller's next `shown`).
export function housePicture(id, v, shown = 1) {
  const typed = (k) => v[k] != null;
  const num = (k) => typed(k) ? Math.max(0, v[k]) : DEF[k];
  const hasGrid = v.grid !== false;
  const mods = Math.max(1, Math.min(6, Math.ceil(num('size') / 5)));
  const pct = Math.min(100, Math.round(num('reserve')));
  const grid = hasGrid && (id === 'rate' || id === 'grid'), solar = id === 'panels';
  const count = Math.max(1, Math.floor(num('count'))), pv = panels(count, solar), bat = battery(id, mods, shown, pct), tower = pylon(hasGrid, grid);
  const sun = `<circle class="hp-sun" cx="31" cy="32" r="8.5" fill="var(--grid)" stroke="var(--grid)" stroke-opacity=".13" stroke-width="7"/>`;
  let s = sun + grounds() + tower.drawing + walls() + roof() + pv.drawing + garden();
  const hook = P(6, -69, 50), bend = mix(tower.from, hook, .5);
  bend[1] += hasGrid ? 12 : 36;
  const onCable = (t) => mix(mix(tower.from, bend, t), mix(bend, hook, t), t);
  s += flowLine(`M${xy(tower.from)}Q${xy(bend)} ${xy(hook)}`, 'grid', grid, !hasGrid);
  if (pv.tap) s += flowLine(`M${xy(pv.tap)}C191 78 205 73 208 98`, 'pv', solar);
  s += flowLine(bat.cable, 'batt', id === 'size' || id === 'reserve');
  s += inverter() + bat.drawing;
  // off-grid: a cross on the cut grid line
  if (!hasGrid) s += `<g transform="translate(${xy(onCable(.5))})" stroke="var(--bad)" stroke-width="2">
    <circle r="10" fill="var(--panel)"/>${line([-5, -5], [5, 5])}</g>`;
  if (id === 'rate' && typed('rate')) s += pill(262, 24, (v.sym || 'R') + num('rate').toFixed(2) + '/unit', 'grid', onCable(.25));
  if (id === 'size' && typed('size')) s += pill(233, 168, +num('size').toFixed(2) + ' kWh', 'batt', bat.base);
  if (solar && typed('kw')) s += pill(199, 24, +v.kw.toFixed(3) + ' kW', 'pv', pv.anchor);
  return { svg: `<svg class="house-pic" viewBox="0 0 330 213" aria-hidden="true"><g class="hp-art">${s}</g></svg>`, mods };
}
