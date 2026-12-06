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

Deno.test("a slave added on 11 Mar 2025: days and months before keep x1, after x2, March mixed", () => {
  const g = gridScales({ data: [{ from: "2024-01-05", scale: 1 }, { from: "2025-03-11", scale: 2 }], error: null });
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

Deno.test("one part (no change): today's scale everywhere, as before; null waits; a failure gives 1", () => {
  const g = gridScales({ data: [{ from: "2025-01-01", scale: 2 }], error: null });
  eq(g.atDay("2019-01-01"), 2, "old year");
  eq(g.atMonth(2019, 5), 2, "old month");
  eq(gridScales({ data: [{ from: null, scale: null }], error: null }).wait, true, "not known: wait");
  eq(gridScales({ data: [{ from: "2024-01-01", scale: 1 }, { from: "2025-01-01", scale: null }], error: null }).wait, true, "today's not known: wait");
  const f = gridScales({ data: null, error: { message: "timeout" } });
  eq(f.wait, false, "a failed lookup still writes");
  eq(f.atDay("2025-01-01"), 1, "x1");
  eq(f.gridErr, "q_grid_scales: timeout", "error");
});
