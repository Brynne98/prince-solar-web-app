// SOLAR-788: small reading fixes from the 4 Dec audit.
import { assertEquals } from "jsr:@std/assert@1";
import { rowsFromEnergy } from "./plantfeed.ts";
import { type Fetched, heldPower } from "./realtime.ts";

Deno.test("SOLAR-788 a day SunSynk sends no value for is no figure, not 0.0 kWh", () => {
  const rows = rowsFromEnergy([
    { label: "PV", records: [{ time: "2026-11-01", value: "12.4" }, { time: "2026-11-02", value: null }, { time: "2026-11-03", value: "" }] },
  ], "day");
  assertEquals(rows.map((r) => r.pv), [12.4, null, null]);
  // a real zero stays zero
  assertEquals(rowsFromEnergy([{ label: "PV", records: [{ time: "2026-11-01", value: "0" }] }], "day")[0].pv, 0);
});

const fetched = (got: string[], asked = ["battery", "grid", "load"], carried = false): Fetched => ({
  inv: { sn: "A" } as any, carried, sign: null, answered: true,
  fetched: new Set(asked as any),
  raw: { input: { pvIV: [] }, battery: got.includes("battery") ? {} : null, grid: got.includes("grid") ? {} : null,
    load: got.includes("load") ? {} : null, output: got.includes("output") ? {} : null },
});

Deno.test("SOLAR-788 a minute whose battery, grid or load call failed holds old watts: marked partial", () => {
  assertEquals(heldPower(fetched(["battery", "grid", "load"])), false);
  assertEquals(heldPower(fetched(["grid", "load"])), true, "battery failed");
  assertEquals(heldPower(fetched(["battery", "load"])), true, "grid failed");
  // output is read every 10 minutes by design: not asked is not held
  assertEquals(heldPower(fetched(["battery", "grid", "load"], ["battery", "grid", "load"])), false);
  // a carried row is the last upload, on purpose (no new upload yet)
  assertEquals(heldPower(fetched([], [], true)), false);
});

Deno.test("Sol follow-up: a battery answer without its day counters keeps them unknown, not 0 kWh", async () => {
  const { extractReading } = await import("./extract.ts");
  const r = extractReading({ sn: "A" } as any, { battery: { power: 500, soc: 50, voltage: 52 }, grid: null, input: null, load: null, output: null } as any, {});
  assertEquals([r.batt_chg_today_kwh, r.batt_dischg_today_kwh, r.batt_chg_total_kwh, r.batt_dischg_total_kwh], [null, null, null, null]);
  const r2 = extractReading({ sn: "A" } as any, { battery: { power: 500, etodayChg: "12.3", etodayDischg: 0 }, grid: null, input: null, load: null, output: null } as any, {});
  assertEquals([r2.batt_chg_today_kwh, r2.batt_dischg_today_kwh], [12.3, 0]);
});

Deno.test("SOLAR-797 a lifetime counter SunSynk does not send stays unknown, not 0 kWh", async () => {
  const { extractReading } = await import("./extract.ts");
  const life = (r: any) => [r.pv_total_kwh, r.load_total_kwh, r.grid_import_total_kwh, r.grid_export_total_kwh];
  const none = extractReading({ sn: "A" } as any, { input: { pac: 100 }, grid: { pac: 10 }, load: { totalPower: 50 }, battery: null, output: null } as any, {});
  assertEquals(life(none), [null, null, null, null]);
  const some = extractReading({ sn: "A" } as any, { input: { etotal: "4100.4" }, grid: { etotalFrom: 0, etotalTo: "" }, load: { totalUsed: "9000" }, battery: null, output: null } as any, {});
  assertEquals(life(some), [4100.4, 9000, 0, null], "a real 0 stays 0");
});

Deno.test("Sol follow-up: one battery sign rule for live and history", async () => {
  const { battStored } = await import("./extract.ts");
  assertEquals([battStored(1800, "charging"), battStored(1800, "discharging"), battStored(-1800, null)], [1800, -1800, 1800]);
});
