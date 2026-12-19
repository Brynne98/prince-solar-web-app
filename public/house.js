// The setup pop-up's picture (SOLAR-963): the drawing in houseDrawing.ts, the same one the phones
// draw (SOLAR-1057), in one SVG with Live's moving dots on the lit wire (flow.jsx's dash pitch)
// and the battery modules added since last time dropping in (.hp-new). Colours and glows: the
// .house-pic rules in app.css.
//
// shown: the battery modules drawn last time. Returns the SVG, and mods for the next shown.
import { curve, housePicture as draw, viewBox } from './houseDrawing.ts';

export function housePicture(id, v, shown = 1) {
  const pic = draw(id, v, shown);
  const dots = pic.flows.map(f => `<path d="${curve(f.points)}" fill="none" class="flow" stroke="var(--${f.key})" stroke-width="2.2" stroke-dasharray="2 13"/>`).join('');
  const fresh = pic.fresh && `<g class="hp-new">${pic.fresh}</g>`;
  return {
    svg: `<svg class="house-pic" viewBox="${viewBox}" aria-hidden="true"><g class="hp-art">${pic.under}${dots}${pic.over}${fresh}${pic.top}</g></svg>`,
    mods: pic.mods,
  };
}
