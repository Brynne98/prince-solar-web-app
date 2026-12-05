// Figures shared by the screens and the emails. Saved, independence and every trend are the
// server's alone, from the kWh as shown (plants.day_ratios, plants.figure_trends; SOLAR-715,
// SOLAR-729). plants.shown_kwh rounds as energyParts does: change both together.

// decimal rounding, as the server's numeric round: to 12 digits first, so a sum's binary error goes
// (4.35 * 10 is 43.5, not 43.4999…), then halves away from zero (-9999.5 is -10000); never -0
const r = (v: number) => { const n = Number(v.toPrecision(12)); return Math.sign(n) * Math.round(Math.abs(n)) + 0; };
const en = (v: number, d: number) => v.toLocaleString("en", { minimumFractionDigits: d, maximumFractionDigits: d });

/** kWh as every screen, email and push shows it (SOLAR-794): "123.4 kWh" under 1,000, "9,950 kWh"
 *  from 1,000, "12.3 MWh" from 10,000. Rounded in steps, as plants.shown_kwh: to 0.1, then whole
 *  from 1,000, then to 100 kWh from 10,000 (999.96 is 1,000 kWh). [number, unit]; ["—", ""] for none.
 *  unit "MWh": the server's one unit for figures shown side by side (plants.shown_unit), so a figure
 *  under 10,000 kWh among them reads in MWh too ("9.6 MWh" next to "10.7 MWh"). */
export function energyParts(k: number | null | undefined, unit?: string | null): [string, string] {
  if (k == null || Number.isNaN(k)) return ["—", ""];
  k = r(k * 10) / 10;
  if (Math.abs(k) >= 1000) k = r(k);
  if (Math.abs(k) >= 10000 || unit === "MWh") return [en(r(k / 100) / 10, 1), "MWh"];
  return [en(k, Math.abs(k) >= 1000 ? 0 : 1), "kWh"];
}

/** A percentage as shown (SOLAR-794): the server's one decimal, "70.4%". [number, unit]; ["—", ""] for none. */
export function pctParts(v: number | null | undefined): [string, string] {
  return v == null || Number.isNaN(v) ? ["—", ""] : [en(r(v * 10) / 10, 1), "%"];
}

/** A change as the server sends it (plants.figure_trends): % (Independence: the change of its shown
 *  one-decimal %, dp 1), or the kWh (money) change at 200% or more or from nothing; from the figures
 *  as shown, but Saved's % from the shown kWh, before its rand are rounded (SOLAR-754). */
export type Change = { as: "pct" | "delta"; pct?: number | null; delta?: number; prev?: number; kwh?: number; dp?: number; none?: boolean };

// The currency's home locale, for its symbol and where it goes (R12, 12 MTn).
const CURRENCY_LOCALE: Record<string, string> = { ZAR: "en-ZA", GBP: "en-GB", EUR: "en-IE", AUD: "en-AU", NZD: "en-NZ", USD: "en-US", KES: "en-KE", NGN: "en-NG", ZMW: "en-ZM", BWP: "en-BW", NAD: "en-NA", MZN: "pt-MZ", INR: "en-IN", PKR: "en-PK", BRL: "pt-BR" };
// a plant with no currency set: the home market's
const HOME_CURRENCY = "ZAR";
const moneyFmts: Record<string, Intl.NumberFormat | null> = {};

/** Money as every screen, email and push shows it (SOLAR-794): "R123.40" under 1,000, "R9,950" from
 *  1,000, "R12.3k" from 10,000. Rounded in steps, as plants.shown_money. The number is always "en"
 *  ("," and "."); the currency's locale gives only its symbol and where it goes. No space after a
 *  leading symbol. "—" for none. */
export function moneyText(v: number | null | undefined, cur?: string | null): string {
  if (v == null || Number.isNaN(v)) return "—";
  cur ||= HOME_CURRENCY;
  v = r(v * 100) / 100;
  if (Math.abs(v) >= 1000) v = r(v);
  const big = Math.abs(v) >= 10000, d = big ? 1 : Math.abs(v) >= 1000 ? 0 : 2;
  const num = en(big ? r(Math.abs(v) / 100) / 10 : Math.abs(v), d) + (big ? "k" : "");
  if (!(cur in moneyFmts)) {
    try { moneyFmts[cur] = new Intl.NumberFormat(CURRENCY_LOCALE[cur] || "en", { style: "currency", currency: cur }); }
    catch { moneyFmts[cur] = null; }
  }
  const f = moneyFmts[cur];
  if (!f) return (v < 0 ? "-" : "") + cur + " " + num;
  const parts = f.formatToParts(v);
  let put = false;
  return parts.filter((p, i) => !(p.type === "literal" && /^\s+$/.test(p.value) && i > 0 && parts[i - 1].type === "currency"))
    .map((p) => {
      if (!["integer", "group", "decimal", "fraction"].includes(p.type)) return p.value;
      if (put) return "";
      put = true;
      return num;
    }).join("");
}

/** The currency's symbol alone, for labels like "R/kWh". */
export function moneySymbol(cur?: string | null): string {
  cur ||= HOME_CURRENCY;
  try { return new Intl.NumberFormat(CURRENCY_LOCALE[cur] || "en", { style: "currency", currency: cur }).formatToParts(0).find((p) => p.type === "currency")?.value || cur; }
  catch { return cur; }
}

/** A change's words, as the app's badge and the emails print them (SOLAR-794): the % (a decimal under
 *  1%, so a tiny change isn't "0%"; the server's dp when it sends one), or the kWh (money) change the
 *  server sends at 200% or more, as every other kWh (money) figure. null: none. flat: reads 0, no arrow
 *  and no colour. */
export function changeWords(t: Change | null | undefined, unit = "%", money?: (v: number) => string): { n: number; abs: string; flat: boolean } | null {
  if (!t || t.none) return null;
  const n = t.as === "delta" ? t.delta : t.pct;
  if (n == null || !Number.isFinite(n)) return null;
  const m = Math.abs(n);
  if (t.as === "pct" && m < 0.05) return { n, abs: "0" + unit, flat: true };
  const abs = t.as === "delta"
    ? (money ? money(m) : energyParts(m).join(" "))
    : en(m, t.dp ?? (m < 1 ? 1 : 0)) + unit;
  return { n, abs, flat: m === 0 };
}
