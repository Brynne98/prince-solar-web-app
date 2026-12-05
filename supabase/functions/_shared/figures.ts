// Figures shared by the screens and the emails. Saved, independence and every trend are the
// server's alone, from the kWh as shown (plants.day_ratios, plants.figure_trends; SOLAR-715,
// SOLAR-729). plants.shown_kwh rounds as energyParts does: change both together.

/** kWh as every screen and email shows it (SOLAR-714, SOLAR-715): rounded to 0.1 kWh first,
 *  then MWh to 0.01 from 1,000 kWh. [number, unit]; ["—", ""] for none. */
export function energyParts(k: number | null | undefined): [string, string] {
  if (k == null || Number.isNaN(k)) return ["—", ""];
  // decimal rounding, as the server's plants.shown_kwh: 4.35 is 4.4, not binary 43.4999… → 4.3
  const r = (v: number) => Math.round(Number(v.toPrecision(12)));
  k = r(k * 10) / 10;
  if (Math.abs(k) >= 1000) return [(r(k / 10) / 100).toLocaleString("en", { minimumFractionDigits: 2, maximumFractionDigits: 2 }), "MWh"];
  return [k.toLocaleString("en", { minimumFractionDigits: 1, maximumFractionDigits: 1 }), "kWh"];
}

/** A change as the server sends it (plants.figure_trends): % (Independence: its whole-% change),
 *  or the kWh (money) change at 200% or more or from nothing; from the figures as shown, but
 *  Saved's % from the shown kWh, before its rand are rounded (SOLAR-754). */
export type Change = { as: "pct" | "delta"; pct?: number | null; delta?: number; prev?: number; kwh?: number; none?: boolean };

// SOLAR-794: one form for the app and the emails waits on the owner's answer. Until then
// ONE_FORM is false and each prints what it printed before: the app the currency's own locale (en-ZA
// prints "R 12,3" in some browsers and "R 9,950" in others), the emails "R12,300" (moneyMail), a kWh
// change never in MWh. true: every place "R9,950" / "R12.3k", "," and ".", a kWh change in MWh from 1,000.
const ONE_FORM = false;
// The currency's home locale, for its symbol and where it goes (R12, 12 MTn).
const CURRENCY_LOCALE: Record<string, string> = { ZAR: "en-ZA", GBP: "en-GB", EUR: "en-IE", AUD: "en-AU", NZD: "en-NZ", USD: "en-US", KES: "en-KE", NGN: "en-NG", ZMW: "en-ZM", BWP: "en-BW", NAD: "en-NA", MZN: "pt-MZ", INR: "en-IN", PKR: "en-PK", BRL: "pt-BR" };
// a plant with no currency set: the home market's
const HOME_CURRENCY = "ZAR";
const moneyFmts: Record<string, Intl.NumberFormat | null> = {};
// From this amount money shows in thousands to one decimal, "R12.3k" (plants.shown_money rounds to R100 there)
const MONEY_BIG = 10000;

/** Money as every screen and email shows it (SOLAR-794): whole units, "R9,950"; from 10,000 in
 *  thousands, "R12.3k". dp: a rate's decimals instead ("R3.50"). The number is always "en" ("," and
 *  "."); the currency's locale gives only its symbol and where it goes. No space after a leading
 *  symbol. "—" for none. */
export function moneyText(v: number | null | undefined, cur?: string | null, dp?: number): string {
  if (v == null || Number.isNaN(v)) return "—";
  cur ||= HOME_CURRENCY;
  const big = dp == null && Math.abs(v) >= MONEY_BIG, d = dp ?? (big ? 1 : 0), n = big ? v / 1000 : v, key = cur + ":" + d;
  const num = Math.abs(n).toLocaleString("en", { minimumFractionDigits: d, maximumFractionDigits: d }) + (big ? "k" : "");
  if (!(key in moneyFmts)) {
    try {
      moneyFmts[key] = new Intl.NumberFormat(CURRENCY_LOCALE[cur] || "en", { style: "currency", currency: cur, minimumFractionDigits: d, maximumFractionDigits: d });
    } catch { moneyFmts[key] = null; }
  }
  const f = moneyFmts[key];
  if (!f) return ONE_FORM ? (n < 0 ? "-" : "") + cur + " " + num : cur + "\u2009" + n.toFixed(d) + (big ? "k" : "");
  const parts = f.formatToParts(n);
  let put = false;
  return parts.filter((p, i) => !(p.type === "literal" && /^\s+$/.test(p.value) && i > 0 && parts[i - 1].type === "currency"))
    .map((p) => {
      if (!ONE_FORM) return p.value;
      if (!["integer", "group", "decimal", "fraction"].includes(p.type)) return p.value;
      if (put) return "";
      put = true;
      return num;
    }).join("") + (!ONE_FORM && big ? "k" : "");
}

/** Money in an email (report, Est. saved): moneyText once ONE_FORM; until then "R12,300" as before. */
export function moneyMail(v: number): string {
  return ONE_FORM ? moneyText(v) : "R" + Math.round(v).toLocaleString("en-US");
}

/** The currency's symbol alone, for labels like "R/kWh". */
export function moneySymbol(cur?: string | null): string {
  cur ||= HOME_CURRENCY;
  try { return new Intl.NumberFormat(CURRENCY_LOCALE[cur] || "en", { style: "currency", currency: cur }).formatToParts(0).find((p) => p.type === "currency")?.value || cur; }
  catch { return cur; }
}

/** A change's words, as the app's badge and the emails print them (SOLAR-794): the % (a decimal under
 *  1%, so a tiny change isn't "0%"), or the kWh (money) change the server sends at 200% or more, as
 *  every other kWh figure (MWh from 1,000). null: none. flat: reads 0, no arrow and no colour. */
export function changeWords(t: Change | null | undefined, unit = "%", money?: (v: number) => string): { n: number; abs: string; flat: boolean } | null {
  if (!t || t.none) return null;
  const n = t.as === "delta" ? t.delta : t.pct;
  if (n == null || !Number.isFinite(n)) return null;
  const m = Math.abs(n);
  if (t.as === "pct" && m < 0.05) return { n, abs: "0" + unit, flat: true };
  const e = energyParts(m);
  const abs = t.as === "delta"
    ? (money ? money(m) : ONE_FORM && e[1] === "MWh" ? e.join(" ") : (m < 10 ? m.toFixed(1) : String(Math.round(m))) + " kWh")
    : (m < 1 ? m.toFixed(1) : String(Math.round(m))) + unit;
  return { n, abs, flat: m === 0 };
}
