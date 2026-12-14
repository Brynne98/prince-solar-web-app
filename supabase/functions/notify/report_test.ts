// SUPABASE_URL=http://x SUPABASE_SERVICE_ROLE_KEY=x deno test -A --node-modules-dir=none notify/report_test.ts (SOLAR-723)
import { db } from "../_shared/db.ts";
import { build, type Row } from "./index.ts";

const eq = (a: unknown, b: unknown, what: string) => { if (a !== b) throw new Error(`${what}: ${a} !== ${b}`); };
const days = (from: string, n: number) =>
  Array.from({ length: n }, (_, i) => new Date(Date.parse(from + "T00:00:00Z") + i * 86400e3).toISOString().slice(0, 10));

// A plant with data every day of October and November whose login was linked again on 12 Nov.
const day = (period: string) => ({ period, pv_kwh: 10, load_kwh: 8, imp_kwh: 1 });
let rows = [...days("2026-10-01", 31), ...days("2026-11-01", 30)].map(day);
const spans: string[] = [];
// the server's changes (public.period_trends): what the app's cards show for the same spans
let rate = 0;
// SOLAR-976: the owner's "Show export" switch and export rate (plant_config.show_export, tariff_export)
let showExport = false, rateExp = 0, offGrid = false;
let trends: Record<string, unknown> = {
  pv: { as: "pct", pct: 3.3, delta: 10, prev: 300 }, load: { as: "delta", pct: null, delta: 0.3, prev: 0 },
  imp: { as: "pct", pct: 0, delta: 0, prev: 0 }, independence: { as: "pct", pct: 0, prev: 100 }, saved: null,
};
(db as any).rpc = (fn: string, a: any) => {
  const answer = (data: unknown) => Promise.resolve({ data, error: null });
  switch (fn) {
    case "plant_link": return answer({ linked_at: "2026-11-12T11:06:28Z", plant_name: "Home" });
    case "plant_days": {
      const days = rows.filter((r) => r.period >= a.p_from && r.period <= a.p_to);
      if (!a.p_months) return answer(days);
      // a row a month, its days summed (as the server)
      const by = new Map<string, number>();
      for (const r of days) by.set(r.period.slice(0, 7) + "-01", (by.get(r.period.slice(0, 7) + "-01") ?? 0) + r.pv_kwh);
      return answer([...by].map(([period, pv_kwh]) => ({ period, pv_kwh, load_kwh: null, imp_kwh: null })));
    }
    case "period_figures": {
      spans.push(`${a.p_from}..${a.p_to}`);
      const n = rows.filter((r) => r.period >= a.p_from && r.period <= a.p_to).length;
      return answer({ made_kwh: 10 * n, home_kwh: 8 * n, import_kwh: n, independence_pct: 87.5, saved_rand: rate ? 5 : null,
        currency: "ZAR", best_day: n ? { day: a.p_from, kwh: 10 } : null, busiest_day: n ? { day: a.p_from, kwh: 8 } : null,
        day_avg_kwh: n ? 10 : null, month_avg_kwh: n ? 300 : null,
        export_kwh: 2 * n, earned_rand: rateExp ? 2 * n * rateExp : null, show_export: showExport });
    }
    case "period_trends": {
      // as the server: none unless every day of both spans has readings (SOLAR-793)
      spans.push(`${a.p_prev_from}..${a.p_prev_to}`);
      const all = (f: string, t: string) => days(f, Math.round((Date.parse(t) - Date.parse(f)) / 86400e3) + 1).every((d) => rows.some((r) => r.period === d && (r.pv_kwh > 0 || r.load_kwh > 0)));
      return answer(all(a.p_from, a.p_to) && all(a.p_prev_from, a.p_prev_to) ? trends : null);
    }
    case "plant_now_get": return answer({ grid: { kind: offGrid ? "off_grid" : "grid" } });
  }
  throw new Error(`unexpected rpc ${fn}`);
};

const row = (kind: string, today: string): Row => ({
  id: 1, user_id: "u", to_email: "a@b.c", plant_id: 538820, plant_name: "Home", tz: "Africa/Johannesburg",
  kind, key: kind, data: { today }, tries: 0, switch: null, unsub_token: null, batch_key: null,
});

Deno.test("a login linked again mid-month cuts no days from the month report", async () => {
  spans.length = 0;
  const m = await build(row("report_month", "2026-12-01"));
  if (!m) throw new Error("no email");
  eq(spans[0], "2026-11-01..2026-11-30", "month summed");
  eq(spans[1], "2026-10-01..2026-10-31", "October summed");
  eq(m.text.includes("you added this plant"), false, "added note");
  eq(m.text.includes("From "), false, "any partial note");
  eq(m.text.includes("Made: 300.0 kWh"), true, `Made for 30 days in:\n${m.text}`);
  eq(m.text.includes("vs October"), true, "compared with October");
});

Deno.test("nor from the week report", async () => {
  spans.length = 0;
  const w = await build(row("report_week", "2026-11-16"));
  if (!w) throw new Error("no email");
  eq(spans[0], "2026-11-09..2026-11-15", "week summed");
  eq(w.text.includes("From "), false, "partial note");
});

Deno.test("days missing at the start after a full month before: no history-starts note, no change", async () => {
  rows = [...days("2026-10-01", 31), ...days("2026-11-12", 19)].map(day);
  const m = await build(row("report_month", "2026-12-01"));
  eq(m?.text.includes("From "), false, "note");
  // the app's rule (SOLAR-793): every day of both months, so no change against October
  eq(m?.text.includes("vs October"), false, "compared with October");
});

Deno.test("history that starts mid-month keeps its note", async () => {
  rows = days("2026-11-12", 19).map(day);
  const m = await build(row("report_month", "2026-12-01"));
  eq(m?.text.includes("From 12 Nov, when your history starts."), true, "note");
});

Deno.test("the changes are the server's, as the app shows them (SOLAR-729)", async () => {
  rows = [...days("2026-10-01", 31), ...days("2026-11-01", 30)].map(day);
  const m = await build(row("report_month", "2026-12-01"));
  if (!m) throw new Error("no email");
  const line = (label: string) => m.text.split("\n").find((l) => l.startsWith(label + ":")) ?? "";
  eq(line("Made").includes("↑ 3% vs October"), true, `Made: ${line("Made")}`);
  eq(line("Home").includes("↑ 0.3 kWh vs October"), true, `Home from nothing: ${line("Home")}`);
  eq(line("Imported").includes("vs October"), false, `Imported 0.0 vs 0.0: ${line("Imported")}`);
  eq(line("Independence").includes("vs October"), false, `Independence 100% both: ${line("Independence")}`);
});

Deno.test("worded as the app's badge: a decimal under 1%, kWh as every kWh figure (SOLAR-729, SOLAR-794)", async () => {
  trends = { pv: { as: "pct", pct: -0.5, delta: -1, prev: 200 }, load: { as: "delta", pct: null, delta: 10.4, prev: 0 },
             imp: { as: "pct", pct: 0.04, delta: 0.1, prev: 2500 }, independence: { as: "pct", pct: -3, dp: 1, prev: 90 }, saved: null };
  const m = await build(row("report_month", "2026-12-01"));
  if (!m) throw new Error("no email");
  const line = (label: string) => m.text.split("\n").find((l) => l.startsWith(label + ":")) ?? "";
  eq(line("Made").includes("↓ 0.5% vs October"), true, `Made: ${line("Made")}`);
  eq(line("Home").includes("↑ 10.4 kWh vs October"), true, `Home: ${line("Home")}`);
  eq(line("Imported").includes("→ 0% vs October"), true, `Imported: ${line("Imported")}`);
  eq(line("Independence").includes("↓ 3.0% vs October"), true, `Independence: ${line("Independence")}`);
});

Deno.test("Saved's % is the server's, also with the same rand both times (SOLAR-754)", async () => {
  rate = 1;
  const saved = async (t: unknown) => {
    trends = { pv: null, load: { as: "pct", pct: 1.9, delta: 0.1, prev: 5.2 }, imp: null, independence: null, saved: t };
    const m = await build(row("report_month", "2026-12-01"));
    const line = (label: string) => m?.text.split("\n").find((l) => l.startsWith(label + ":")) ?? "";
    return line("Est. saved");
  };
  const same = await saved({ as: "pct", pct: 1.9, delta: 0, prev: 5, kwh: 0.1 });
  eq(same.includes("↑ 2% vs October"), true, `Est. saved: ${same}`);
  const none = await saved({ as: "delta", pct: 300, delta: 0, prev: 0, kwh: 0.3 });
  eq(none.includes("vs October"), false, `Est. saved, an amount of R 0: ${none}`);
  // 500.0 to 500.1 kWh: Home says 0%, so does Saved; the same kWh both times has no line
  const tiny = await saved({ as: "pct", pct: 0, delta: 0, prev: 500, kwh: 0.1 });
  eq(tiny.includes("→ 0% vs October"), true, `Est. saved, under 0.05%: ${tiny}`);
  eq((await saved({ as: "pct", pct: 0, delta: 0, prev: 500, kwh: 0 })).includes("vs October"), false, "Est. saved, flat");
  rate = 0;
});

Deno.test("a year report's chart: each month's days summed by the server, its average the server's (SOLAR-807)", async () => {
  rows = [...days("2026-10-01", 31), ...days("2026-11-01", 30)].map(day);
  trends = { pv: null, load: null, imp: null, independence: null, saved: null };
  const y = await build(row("report_year", "2027-01-05"));
  if (!y) throw new Error("no email");
  eq(y.text.includes("O 310.0 kWh"), true, `October summed:\n${y.text}`);
  eq(y.text.includes("N 300.0 kWh"), true, "November summed");
  eq(y.html.includes("Average 300.0 kWh a month"), true, "the server's average");
});

Deno.test("Exported and Earned follow the owner's Show export switch, in week, month and year (SOLAR-976)", async () => {
  rows = [...days("2026-10-01", 31), ...days("2026-11-01", 30), ...days("2026-12-01", 31)].map(day);
  trends = { pv: null, load: null, imp: null, independence: null, saved: null,
             exp: { as: "pct", pct: 5, delta: 3, prev: 60 }, earned: { as: "pct", pct: 5, delta: 2.4, prev: 48, kwh: 3 } };
  const lines = async (kind: string, today: string) => {
    const m = await build(row(kind, today));
    if (!m) throw new Error(`no email ${kind}`);
    const line = (label: string) => m.text.split("\n").find((l) => l.startsWith(label + ":")) ?? "";
    return { exp: line("Exported"), earned: line("Earned"), html: m.html };
  };
  const runs: [string, string][] = [["report_week", "2026-11-16"], ["report_month", "2026-12-01"], ["report_year", "2027-01-05"]];
  // off (the default): neither, at any rate
  showExport = false; rateExp = 0.8;
  for (const [k, d] of runs) {
    const l = await lines(k, d);
    eq(l.exp, "", `${k} Exported with the switch off`); eq(l.earned, "", `${k} Earned with the switch off`);
  }
  // on with a rate: both, the server's figures and changes
  showExport = true;
  for (const [k, d] of runs) {
    const l = await lines(k, d);
    eq(l.exp.startsWith("Exported: "), true, `${k} Exported: ${l.exp}`);
    eq(l.earned.startsWith("Earned: "), true, `${k} Earned: ${l.earned}`);
  }
  const m = await lines("report_month", "2026-12-01");
  eq(m.exp.includes("60.0 kWh"), true, `Exported for 30 days: ${m.exp}`);
  eq(m.exp.includes("↑ 5% vs October"), true, `Exported change: ${m.exp}`);
  eq(m.earned.includes("48"), true, `Earned at 0.8 a kWh: ${m.earned}`);
  eq(m.earned.includes("↑ 5% vs October"), true, `Earned change: ${m.earned}`);
  // the year (Oct to Dec in it): 92 days, 2 kWh each, at 0.8
  const y = await lines("report_year", "2027-01-05");
  eq(y.exp.includes("184.0 kWh"), true, `Exported for the year: ${y.exp}`);
  eq(y.earned.includes("147"), true, `Earned for the year: ${y.earned}`);
  eq(y.html.includes("Earned"), true, "Earned tile in the html");
  // on with no export rate: Exported only
  rateExp = 0;
  const n = await lines("report_month", "2026-12-01");
  eq(n.exp.startsWith("Exported: "), true, "Exported with no rate"); eq(n.earned, "", "Earned with no rate");
  // off grid: neither, as the app
  rateExp = 0.8; offGrid = true;
  const g = await lines("report_month", "2026-12-01");
  eq(g.exp, "", "Exported off grid"); eq(g.earned, "", "Earned off grid");
  showExport = false; rateExp = 0; offGrid = false;
});
