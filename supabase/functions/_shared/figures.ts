// Figures shared by the screens and the emails. Saved, independence and every trend are the
// server's alone, from the kWh as shown (plants.day_ratios, plants.figure_trends; SOLAR-715,
// SOLAR-729). plants.shown_kwh rounds as energyParts does: change both together.

/** kWh as every screen and email shows it (SOLAR-714, SOLAR-715): rounded to 0.1 kWh first,
 *  then MWh to 0.01 from 1,000 kWh. [number, unit]; ["—", ""] for none. */
export function energyParts(k: number | null | undefined): [string, string] {
  if (k == null || Number.isNaN(k)) return ["—", ""];
  k = Math.round(k * 10) / 10;
  if (Math.abs(k) >= 1000) return [(Math.round(k / 10) / 100).toLocaleString("en", { minimumFractionDigits: 2, maximumFractionDigits: 2 }), "MWh"];
  return [k.toLocaleString("en", { minimumFractionDigits: 1, maximumFractionDigits: 1 }), "kWh"];
}

/** D4: a previous period counts for a trend only with readings on 90% of it. */
export const enoughToCompare = (have: number, of: number): boolean => of > 0 && have >= 0.9 * of;
