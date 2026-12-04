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
