// The setup picture (SOLAR-963, SOLAR-1056): a house drawn in lines, with the part the question
// is about lit in its power colour and wired to the inverter. One drawing for the web and the
// phones (SOLAR-1057): this file is the source; the phone app copies it (its scripts/catalog.mjs)
// and fails its tests when the copy differs. Colours are CSS variables, var(--pv) and the like:
// the web's .house-pic defines them (house.js), the phone puts its palette in (src/house.ts).
// class and style attributes are for the web's CSS only (glow, drop-in); the phone drops them.
//
// id: the question on screen ('grid', 'rate', 'exports', 'export', 'battery', 'size', 'reserve', 'panels'; '' for none).
// v: what is typed so far, null where nothing is: { grid, battery, rate, export, size, reserve, count, kw, sym }.
// Until a figure is typed the picture shows a usual home: 12 panels, a 15 kWh battery, 20% reserve.
// battery false: no stack and no battery wire.
export type HouseValues = {
  grid?: boolean | null; battery?: boolean | null; exports?: boolean | null; rate?: number | null; export?: number | null; size?: number | null; reserve?: number | null;
  count?: number | null; kw?: number | null; sym?: string;
};
export type Pt = number[];
export type Track = { x: number[]; y: number[]; distance: number[]; length: number };
const DEF = { count: 12, size: 15, reserve: 20 } as Record<string, number>;

// Project from the nearest corner. Solid faces in the sheet colour hide edges behind them.
const P = (x: number, y: number, z = 0): Pt => [150 + x - y, 172 + .35 * (x + y) - z];
const xy = (p: Pt) => p.map(v => +v.toFixed(2)).join(',');
const mix = (p: Pt, q: Pt, t: number) => p.map((v, i) => v + (q[i] - v) * t);
const path = (d: string, attr = '') => `<path d="${d}" fill="none" ${attr}/>`;
const line = (p: Pt, q: Pt, attr = '') => path(`M${xy(p)}L${xy(q)}`, attr);
const polygon = (points: Pt[]) => `<polygon points="${points.map(xy).join(' ')}"/>`;
const face = (...points: [number, number, number][]) => polygon(points.map(p => P(...p)));
const front = (x: number, y: number, z: number, w: number, h: number) => face([x, y, z], [x + w, y, z], [x + w, y, z + h], [x, y, z + h]);
const side = (x: number, y: number, z: number, d: number, h: number) => face([x, y, z], [x, y + d, z], [x, y + d, z + h], [x, y, z + h]);
const lid = (x: number, y: number, z: number, w: number, d: number) => face([x, y, z], [x + w, y, z], [x + w, y + d, z], [x, y + d, z]);
const box = (x: number, y: number, z: number, w: number, d: number, h: number) =>
  front(x, y + d, z, w, h) + side(x + w, y, z, d, h) + lid(x, y, z + h, w, d);
// the lit part's stroke, in its power colour (the web adds a glow: .hp-part.on)
const part = (key: string, active: boolean, body: string) =>
  `<g${active ? ` class="hp-part on" style="--c:var(--${key})" stroke="var(--${key})" stroke-width="1.45"` : ''}>${body}</g>`;
// the small detail, in a lighter grey
const fine = (body: string) => `<g stroke="var(--fine)" stroke-width="1.05">${body}</g>`;

// Live's flow line: idle, cut (dashed) or lit. Lit lines get their moving dots from each app
// (housePicture's flows): the web draws them over this glow, the phone runs FlowDots.
function flowLine(d: string, key: string, active: boolean, broken = false) {
  if (!active) return path(d, broken
    ? 'stroke="var(--ink22)" stroke-width="2" stroke-dasharray="3 7"'
    : 'stroke="var(--ink08)" stroke-width="2.5"');
  return path(d, `stroke="var(--${key})" stroke-opacity=".16" stroke-width="6"`);
}

function grounds() {
  let s = box(-118, -104, -6, 178, 128, 6);
  for (const y of [10, 17]) s += lid(-41, y, 0, 26, 7);   // paved entrance, flush with steps and plot edge
  return fine(s);
}

// The roof: a uniform 3D slab T thick vertically (equal perpendicular thickness on both slopes),
// overhanging the walls by OX at both gables and OY at both eaves. Pitch m > 0.7 keeps the far
// roof top hidden behind the ridge, while the back overhang's underside (soffit) faces the viewer.
const T = 5, OX = 10, OY = 6, Z_RIDGE = 103, M = .92;
const roofZ = (y: number) => Z_RIDGE - M * Math.abs(y + 44);
const [RL, RR, RF, RB] = [-108 - OX, OX, OY, -88 - OY];

// Underside (soffit) of the back roof slope: drawn before walls so the house hides x < 0 while
// the overhanging soffit under the back gable and back eave corner reads cleanly in 3D.
const roofSoffit = () => face(
  [RL, -44, Z_RIDGE - T], [RR, -44, Z_RIDGE - T],
  [RR, RB, roofZ(RB) - T], [RL, RB, roofZ(RB) - T],
);

function walls() {
  const eaveH = roofZ(0) - T;
  let s = front(-108, 0, 0, 108, eaveH) +
    face([0, 0, 0], [0, -88, 0], [0, -88, roofZ(-88) - T], [0, -44, Z_RIDGE - T], [0, 0, eaveH]);
  // flush plinth band on the walls, so corners and abutting elements meet cleanly with no step-out
  s += fine(line(P(-108, 0, 5), P(0, 0, 5)) + line(P(0, 0, 5), P(0, -88, 5)));
  for (const x of [-98, -68]) {
    s += front(x, 0, 18, 23, 27) + fine(front(x + 2, 0, 20, 19, 23) +
      line(P(x + 11.5, 0, 20), P(x + 11.5, 0, 38)) + line(P(x + 2, 0, 38), P(x + 21, 0, 38)) + box(x - 1, 0, 16, 25, 2, 2));
  }
  s += front(-38, 0, 5, 20, 40) + front(-36, 0, 5, 16, 38);
  return s + fine(front(-33, 0, 23, 10, 17) + line(P(-23, 0, 20), P(-23, 0, 17), 'stroke="var(--text)" stroke-width="1.8"') +
    box(-41, 0, 0, 26, 10, 2.5) + box(-41, 0, 2.5, 26, 6, 2.5));
}

function garden() {
  // One continuous L-shaped raised bed sitting flush against the house's left (x = -108) and
  // front (y = 0) walls, turning the left corner back along the side with no seam line anywhere.
  // The outer left edge (x = -116) disappears behind the house's front-left corner at y = -8.
  const top = 6;
  const bedLid = [[-116, -8], [-108, 0], [-53, 0], [-53, 10], [-116, 10]].map(([x, y]) => P(x, y, top));
  const plants = [-89, -77, -65].map(x => `<g transform="translate(${xy(P(x, 5.5, top))})">
      <path d="M0 0Q-5 -1 -6 -7Q-2 -6 -1 -4Q-2 -8 0 -11Q3 -8 2 -4Q4 -7 7 -7Q5 -1 0 0Z"/></g>`).join('');
  const bed = fine(side(-53, 0, 0, 10, top) + front(-116, 10, 0, 63, top) + polygon(bedLid) + plants) +
    // keep the house's front-left vertical corner edge crisp where the side arm tucks behind it
    line(P(-108, 0, top), P(-108, 0, top + 6));
  return bed + `<g transform="translate(${xy(P(-107, 5.5, top))})" stroke="var(--dim)">
    <path d="M0 -10C-11 -10 -14 -21 -10 -32Q-5 -49 1 -49C8 -49 13 -29 12 -23Q11 -10 0 -10Z"/>
    ${path('M0 0V-37M0 -19L-6 -26M0 -26L5 -32')}
  </g>`;
}

function roof() {
  const eave = P(RL, RF, roofZ(RF)), peak = P(RL, -44, Z_RIDGE), ridge = P(RR, -44, Z_RIDGE),
    end = P(RR, RF, roofZ(RF)), far = P(RR, RB, roofZ(RB));
  const down = (p: Pt) => [p[0], p[1] + T];
  return polygon([eave, peak, ridge, end]) +
    polygon([eave, end, down(end), down(eave)]) +
    polygon([end, ridge, far, down(far), down(ridge), down(end)]) +
    line(peak, ridge);
}

// Six columns at normal size; above 18 panels, eight across on the same roof. 24 at most.
function panels(count: number, active: boolean) {
  const n = Math.min(24, count), cols = n > 18 ? 8 : 6, rows = Math.ceil(n / cols);
  // u along x centered on the roof slope, v from front eave up to ridge, lying flush on roofZ(y)
  const on = (u: number, v: number) => {
    const x = RL + 6 + (RR - RL - 12) * u, y = RF - (RF + 44) * v;
    return P(x, y, roofZ(y));
  };
  // The array grows from one fixed corner, the top right, where the solar wire leaves: the first
  // panel sits there, each row fills right to left, and rows add downward toward the eave. Full rows
  // land where the centred layout put them, so the usual 12 look as before.
  const du = .88 / cols, dv = rows === 3 ? .28 : .4, RIGHT = .926, TOP = .877;
  const tap = on(RIGHT, TOP - (dv - .046) / 2), anchor = on(RIGHT, TOP);
  let s = '';
  for (let row = 0; row < rows; row++) {
    const len = Math.min(cols, n - row * cols), top = TOP - row * dv, v = top - (dv - .046);
    for (let k = 0; k < len; k++) {
      const right = RIGHT - k * du, u = right - du + .028;
      s += polygon([on(u, v), on(right, v), on(right, top), on(u, top)]);
      s += line(on(u, (v + top) / 2), on(right, (v + top) / 2), 'stroke-width=".8" opacity=".68"');
      s += line(on((u + right) / 2, v), on((u + right) / 2, top), 'stroke-width=".8" opacity=".68"');
    }
  }
  return { drawing: part('pv', active, s), tap, anchor };
}

// A lattice tower drawn in the house's projection: four legs tapering to a peak, braced on the
// near faces with X braces and rungs on the back faces in the same tone, and two pairs of arms
// parallel to the gable wall. Near arms feed the house; far arms run out of the picture.
function pylon(grid: boolean, active: boolean) {
  const [cx, cy] = [44, -86];   // feet comfortably inside the plot and clear of the roof overhang
  const levels = [[0, 12], [24, 8], [45, 5.2], [69, 3.8], [87, 2.8], [105, 0]];
  const leg = (sx: number, sy: number, z: number, w: number) => P(cx + sx * w, cy + sy * w, z);
  const corners = [[1, 1], [1, -1], [-1, -1], [-1, 1]];
  // faces: +x and +y face the viewer; -x and -y are the back
  const faces = [{ a: [1, 1], b: [1, -1], front: true }, { a: [1, 1], b: [-1, 1], front: true },
    { a: [-1, 1], b: [-1, -1], front: false }, { a: [1, -1], b: [-1, -1], front: false }];
  let back = '', near = '';
  for (let i = 1; i < levels.length; i++) {
    const [z0, w0] = levels[i - 1], [z1, w1] = levels[i];
    for (const [sx, sy] of corners) {
      const l = line(leg(sx, sy, z0, w0), leg(sx, sy, z1, w1));
      if (sx === -1 && sy === -1) back += l; else near += l;
    }
    for (const f of faces) {
      const a0 = leg(f.a[0], f.a[1], z0, w0), b0 = leg(f.b[0], f.b[1], z0, w0);
      const a1 = leg(f.a[0], f.a[1], z1, w1), b1 = leg(f.b[0], f.b[1], z1, w1);
      // crossed braces on the near faces; back faces show rungs only, in the same tone
      const brace = line(a0, b0) + (w1 && f.front ? line(a0, b1, 'stroke-width=".9"') + line(b0, a1, 'stroke-width=".9"') : '');
      if (f.front) near += brace; else back += brace;
    }
  }
  // arms: a bottom chord from both legs on a side out to the tip, a tie from the level above
  const froms: Pt[] = [];
  const ends: Pt[] = [];
  for (const [z, w, reach] of [[87, 2.8, 15], [69, 3.8, 17]]) for (const sy of [-1, 1]) {
    const tip = P(cx, cy + sy * (w + reach), z);
    // tie runs from the tip up to the rung midpoint above (the peak for the top arms)
    const [up, wUp] = z === 69 ? [87, 2.8] : [105, 0];
    const arm = line(leg(1, sy, z, w), tip) + line(leg(-1, sy, z, w), tip) + line(P(cx, cy + sy * wUp, up), tip, 'stroke-width=".9"');
    const hang = P(cx, cy + sy * (w + reach), z - 7);
    const insulator = line(tip, hang) + [3, 5].map(dz => line(mix(tip, hang, dz / 7).map((v, k) => v - (k ? 0 : 1.5)),
      mix(tip, hang, dz / 7).map((v, k) => v + (k ? 0 : 1.5)))).join('');
    if (sy === 1) near += arm + insulator; else back += arm + insulator;
    if (sy === 1) froms.unshift(hang); else ends.push(hang);   // the lower arm's wire first
  }
  // far wires sag away along the isometric +x axis, out of the picture
  // one cable: it comes in at the lower far arm and leaves from the lower near arm to the house
  const run = path(`M${xy(ends[ends.length - 1])}q8 8 18 8`, 'opacity=".6"');
  // back drawn first, in the same tone, so the near side crosses over it
  const body = back + near + run;
  const drawing = `<g opacity="${grid ? 1 : .42}">${active ? part('grid', true, body) : `<g stroke="var(--dim)">${body}</g>`}</g>`;
  return { drawing, froms: froms.slice(0, 1) };
}

// On the gable wall: a box with Live's inverter screen and switch.
const inverter = () => `<g>${box(0, -69, 34, 6, 20, 24)}${side(6, -65, 45, 12, 8)}
  ${line(P(6, -62, 39), P(6, -56, 39), 'stroke-width="2"')}</g>`;

// The reserve: the battery filled up to it, with a dashed line and its % beside the stack.
// The web scales the fill and lifts the mark with CSS; here they are drawn at the value.
function reserveGauge(corner: Pt, w: number, d: number, height: number, pct: number) {
  const right = [d, -.35 * d], lift = -height * pct / 100;
  // each face sheared along its base so both fills rise from the same corner
  const gauge = (width: number, sign: number, dashes: number) => {
    const dash = +(width / (2 * dashes - 1)).toFixed(3);
    return `<g transform="matrix(${sign} -.35 0 1 0 0)" fill="var(--batt)" stroke="none">
    <rect y="${+lift.toFixed(2)}" width="${width}" height="${+(-lift).toFixed(2)}" opacity=".9"/>
    <g transform="translate(0,${+lift.toFixed(2)})" stroke-linecap="butt">
      <path d="M0 0H${width}" stroke="var(--panel-2)" stroke-width="3.6" opacity=".9"/>
      <path d="M0 0H${width}" stroke="var(--text)" stroke-width="2.4" stroke-dasharray="${dash} ${dash}"/>
    </g></g>`;
  };
  const wide = pct > 99;
  return `<g transform="translate(${xy(corner)})">
    ${gauge(w, -1, 2)}${gauge(d, 1, 5)}
    <g transform="translate(0,${+lift.toFixed(2)})"><g transform="translate(${xy(right)})" stroke="var(--batt)" stroke-width="1.6">
      <rect x="9" y="-11" width="${wide ? 54 : 44}" height="22" rx="11" fill="var(--panel)"/>
      ${label(wide ? 36 : 31, 5, pct + '%')}
    </g></g></g>`;
}

// .house-pic text: 650 weight at the body size, in the display face
const label = (x: number, y: number, text: string) =>
  `<text x="${x}" y="${y}" text-anchor="middle" fill="var(--text)" stroke="none" font-family="SpaceGrotesk_600SemiBold" font-size="14">${text}</text>`;

// A stack of 5 kWh modules against the gable wall, in front of the inverter; 1 to 6 of them.
// shown: the modules drawn last time; the ones above it are new and drop in (fresh).
function battery(id: string, count: number, shown: number, pct: number) {
  const [x, y, w, d] = [8, -20, 8, 16], h = 9.5, height = h * count;
  let s = '', fresh = '';
  for (let m = 0; m < count; m++) {
    const module = `<g>${box(x - w, y - d, m * h, w, d, h)}
      ${line(P(x, y - d * .83, m * h + h / 2), P(x, y - d * .63, m * h + h / 2), 'stroke-width="2"')}</g>`;
    if (m < shown) s += module; else fresh += module;
  }
  const lit = id === 'battery' || id === 'size' || id === 'reserve';
  const gauge = id === 'reserve' ? reserveGauge(P(x, y), w, d, height, pct) : '';
  // out of the bottom module along the wall, turning up into the
  // middle of the inverter's underside; it starts behind the stack, so the stack's edge is the joint
  const z = h / 2;
  return { drawing: part('batt', lit, s), fresh: fresh && part('batt', lit, fresh), gauge,
    cable: [P(x - w / 2, y - d / 2, z), P(3, -50, z), P(3, -59, z), P(3, -59, 34)], base: P(x, y - d) };
}

// A figure in a pill, on a dotted lead to the part it is about.
function pill(x: number, y: number, text: string, key: string, anchor: Pt) {
  const w = 20 + text.length * 7.3;
  x = Math.min(x, 325 - w / 2);
  return `<g stroke="var(--${key})">
    ${line(anchor, [x, y], 'stroke-dasharray="2 3" stroke-width="1.4"')}
    <rect x="${x - w / 2}" y="${y - 13}" width="${w}" height="26" rx="13" fill="var(--panel)" stroke-width="1.5"/>
    ${label(x, y + 5, text.replace(/[&<>"']/g, ch => '&#' + ch.charCodeAt(0) + ';'))}</g>`;
}

// A Bézier wire sampled by distance, as the phone's FlowDots walks it.
export function track(points: Pt[]): Track {
  const at = (t: number) => {
    let p = points;
    while (p.length > 1) p = p.slice(1).map((q, i) => mix(p[i], q, t));
    return p[0];
  };
  const x: number[] = [], y: number[] = [], distance: number[] = [];
  for (let i = 0; i <= 32; i++) {
    const [px, py] = at(i / 32);
    distance.push(i ? distance[i - 1] + Math.hypot(px - x[i - 1], py - y[i - 1]) : 0);
    x.push(px); y.push(py);
  }
  return { x, y, distance, length: distance[32] };
}
export const curve = (points: Pt[]) => `M${xy(points[0])}${points.length === 3 ? 'Q' : 'C'}${points.slice(1).map(xy).join(' ')}`;

// The part of the 330 x 213 drawing shown: the empty band above the sun and below the ground is
// cut off, so the picture takes less height (Brynne, 19 Dec)
export const VIEW = { top: 8, high: 202 };
export const viewBox = `0 ${VIEW.top} 330 ${VIEW.high}`;

// The picture in layers, bottom to top: under (everything up to the wires), the moving dots on
// each lit wire (flows: its points and colour key), over (what stands in front of the dots),
// fresh (battery modules added since last time, to drop in) and top (the figures).
// mods: battery modules drawn, the next call's shown.
export function housePicture(id: string, v: HouseValues, shown = 6) {
  const typed = (k: keyof HouseValues) => v[k] != null;
  const num = (k: 'size' | 'reserve' | 'count' | 'rate') => typed(k) ? Math.max(0, v[k] as number) : DEF[k];
  const hasGrid = v.grid !== false, hasBattery = v.battery !== false;
  const mods = hasBattery ? Math.max(1, Math.min(6, Math.ceil(num('size') / 5))) : 0;
  const pct = Math.min(100, Math.round(num('reserve')));
  const grid = hasGrid && (id === 'rate' || id === 'exports' || id === 'export' || id === 'grid'), solar = id === 'panels';
  const count = Math.max(1, Math.floor(num('count'))), pv = panels(count, solar), bat = hasBattery ? battery(id, mods, shown, pct) : null, tower = pylon(hasGrid, grid);
  // the halo; the web adds a glow (.hp-sun)
  const sun = `<circle class="hp-sun" cx="31" cy="32" r="8.5" fill="var(--grid)" stroke="var(--grid)" stroke-opacity=".13" stroke-width="7"/>`;
  let s = sun + grounds() + roofSoffit() + walls() + roof() + pv.drawing + garden() + tower.drawing;
  // the grid cable droops from the near arm and comes in at the middle of the inverter's right side,
  // ending behind its box so its right edge is the joint
  const gridWires = tower.froms.map((from, i) => {
    const hook = P(3, -64, 46), bend = mix(from, hook, .5);
    bend[1] += (hasGrid ? 34 : 44) - i * 8;   // deep sag, upper wire slightly tauter to stay clear of the lower arm
    return [from, bend, hook];
  });
  const onCable = (t: number) => { const [a, b, h] = gridWires[0]; return mix(mix(a, b, t), mix(b, h, t), t); };
  for (const wire of gridWires) s += flowLine(curve(wire), 'grid', grid, !hasGrid);
  // solar wire runs off the panel array, over the gable edge and into the top of the inverter
  const pvWire = pv.tap && [pv.tap, P(RR + 2, -26, roofZ(-26) + 2), P(4, -59, 76), P(3, -59, 55)];
  if (pvWire) s += flowLine(curve(pvWire), 'pv', solar);
  const charging = !!bat && (id === 'battery' || id === 'size' || id === 'reserve');
  if (bat) s += flowLine(curve(bat.cable), 'batt', charging);
  // drawn over the moving dots, so they pass behind the inverter and battery
  const over = inverter() + (bat ? bat.drawing : '');
  let top = bat ? bat.gauge : '';
  // off-grid: a cross on the cut grid line
  if (!hasGrid) top += `<g transform="translate(${xy(onCable(.5))})" stroke="var(--bad)" stroke-width="2">
    <circle r="10" fill="var(--panel)"/>${line([-5, -5], [5, 5])}</g>`;
  if (id === 'rate' && typed('rate')) top += pill(262, 24, (v.sym || 'R') + num('rate').toFixed(2) + '/unit', 'grid', onCable(.25));
  if (id === 'export' && typed('export')) top += pill(262, 24, (v.sym || 'R') + Math.max(0, v.export as number).toFixed(2) + '/unit', 'grid', onCable(.25));
  if (bat && id === 'size' && typed('size')) top += pill(233, 168, +num('size').toFixed(2) + ' kWh', 'batt', bat.base);
  if (solar && typed('kw')) top += pill(199, 24, +(v.kw as number).toFixed(3) + ' kW', 'pv', pv.anchor);
  const lit = grid ? { wires: gridWires, key: 'grid' } : solar && pvWire ? { wires: [pvWire], key: 'pv' }
    : charging ? { wires: [bat!.cable], key: 'batt' } : null;
  return { under: s, over, fresh: bat ? bat.fresh : '', top, mods, flows: lit ? lit.wires.map(points => ({ points, key: lit.key })) : [] };
}
