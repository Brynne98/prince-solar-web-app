// deno test -A --node-modules-dir=none history/grid_test.ts (SOLAR-522)
import { gridScale } from "./totals.ts";

const eq = (a: unknown, b: unknown, what: string) => { if (a !== b) throw new Error(`${what}: ${a} !== ${b}`); };

Deno.test("a failed q_grid_feed_scale gives 1 and the error, not a throw", () => {
  const r = gridScale({ data: null, error: { message: "canceling statement due to statement timeout" } });
  eq(r.gridMul, 1, "gridMul");
  eq(r.gridErr, "q_grid_feed_scale: canceling statement due to statement timeout", "gridErr");
});

Deno.test("a good lookup keeps its multiplier", () => {
  eq(gridScale({ data: 2, error: null }).gridMul, 2, "two inverters, one CT");
  eq(gridScale({ data: 2, error: null }).gridErr, undefined, "no error");
  eq(gridScale({ data: 0, error: null }).gridMul, 1, "0 reads as 1");
});

Deno.test("SOLAR-788 a grid scale not known yet (no reading from a parallel plant) waits, not 1", () => {
  const r = gridScale({ data: null, error: null });
  eq(r.wait, true, "wait");
  eq(gridScale({ data: 2, error: null }).wait, false, "known: no wait");
  eq(gridScale({ data: null, error: { message: "x" } }).wait, false, "a failed lookup still writes (SOLAR-522)");
});

// SOLAR-790 item 7: the scale by date (q_grid_scales)
import { gridScales } from "./totals.ts";
import { rowsFromEnergy } from "../_shared/brands/sunsynk/plantfeed.ts";

const res = (parts: unknown[], now: number | null = 2) => ({ data: { parts, now }, error: null });

Deno.test("a slave added on 11 Mar 2025: days and months before keep x1, after x2, March mixed", () => {
  const g = gridScales(res([{ from: "2024-01-05", scale: 1 }, { from: "2025-03-11", scale: 2 }]));
  eq(g.wait, false, "known");
  eq(g.atDay("2023-06-01"), 1, "before the first part: the first");
  eq(g.atDay("2025-03-10"), 1, "the day before");
  eq(g.atDay("2025-03-11"), 2, "the day it came");
  eq(g.atMonth(2025, 2), 1, "February");
  eq(g.atMonth(2025, 4), 2, "April");
  eq(g.atMonth(2025, 3), (10 * 1 + 21 * 2) / 31, "March, by its days");
  const rows = rowsFromEnergy([{ label: "Purchased", records: [{ time: "2025-03-10", value: "10" }, { time: "2025-03-11", value: "10" }] }], "day", g.atDay);
  eq(rows[0].imp, 10, "row before");
  eq(rows[1].imp, 20, "row after");
});

Deno.test("the month under way averages its days to today only", () => {
  const g = gridScales(res([{ from: "2024-01-05", scale: 1 }, { from: "2026-12-05", scale: 2 }]), "2026-12-06");
  eq(g.atMonth(2026, 12), (4 * 1 + 2 * 2) / 6, "1-6 Dec: 4 days x1, 2 days x2");
  eq(g.atMonth(2026, 11), 1, "a finished month: all its days");
});

Deno.test("a dated change is kept when today's scale says otherwise; now only decides the wait", () => {
  // a slave that stopped reading but stays listed: q_grid_feed_scale still says x2, the spans x1 from 3 Dec
  const g = gridScales(res([{ from: "2024-01-05", scale: 1 }, { from: "2025-03-11", scale: 2 }, { from: "2026-12-03", scale: 1 }], 2));
  eq(g.atDay("2025-01-01"), 1, "before the slave");
  eq(g.atDay("2025-06-01"), 2, "with the slave");
  eq(g.atDay("2026-12-04"), 1, "after it stopped");
});

Deno.test("one part (no change): its scale everywhere, as before; null now waits; a failure gives 1", () => {
  const g = gridScales(res([{ from: "2025-01-01", scale: 2 }]));
  eq(g.atDay("2019-01-01"), 2, "old year");
  eq(g.atMonth(2019, 5), 2, "old month");
  eq(gridScales(res([{ from: null, scale: 1 }], null)).wait, true, "not known: wait");
  eq(gridScales(res([{ from: "2024-01-01", scale: 1 }, { from: "2025-01-01", scale: 2 }], null)).wait, true, "today's not known: wait");
  const f = gridScales({ data: null, error: { message: "timeout" } });
  eq(f.wait, false, "a failed lookup still writes");
  eq(f.atDay("2025-01-01"), 1, "x1");
  eq(f.gridErr, "q_grid_scales: timeout", "error");
});

Deno.test("a month the scale changes in takes its grid from its scaled days when all are there", () => {
  const g = gridScales(res([{ from: "2024-01-05", scale: 1 }, { from: "2025-04-16", scale: 2 }]));
  // April 2025: no import to the 15th, 100 kWh after; the brand's month row says 100
  const days = Array.from({ length: 30 }, (_, i) => ({ bucket: "day", period: `2025-04-${String(i + 1).padStart(2, "0")}`,
    imp_kwh: i < 15 ? 0 : (100 / 15) * g.atDay(`2025-04-${String(i + 1).padStart(2, "0")}`), exp_kwh: null }));
  const month = { bucket: "month", period: "2025-04-01", imp_kwh: 100 * g.atMonth(2025, 4), exp_kwh: 0 };
  const same = { bucket: "month", period: "2025-05-01", imp_kwh: 80, exp_kwh: 0 };
  g.fixMonths([month, same, ...days]);
  eq(month.imp_kwh, 200, "the days' sum, not 100 x 1.5");
  eq(month.exp_kwh, 0, "no export figure on any day: the month's own stays");
  eq(same.imp_kwh, 80, "a month with one scale: untouched");
  const part = { bucket: "month", period: "2025-04-01", imp_kwh: 150, exp_kwh: 0 };
  g.fixMonths([part, ...days.slice(1)]);
  eq(part.imp_kwh, 150, "a day missing: the average stays");
  const nulled = { bucket: "month", period: "2025-04-01", imp_kwh: 150, exp_kwh: 0 };
  g.fixMonths([nulled, { ...days[0], imp_kwh: null }, ...days.slice(1)]);
  eq(nulled.imp_kwh, 150, "a day with no import figure: the average stays");
});

Deno.test("no span yet: one part from no date, its scale everywhere", () => {
  const g = gridScales(res([{ from: null, scale: 2 }]));
  eq(g.atDay("2020-01-01"), 2, "any day");
  eq(g.atMonth(2024, 2), 2, "leap February");
});
