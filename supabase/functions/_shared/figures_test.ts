// The figures the screens and the emails share (SOLAR-715).
import { assertEquals } from "jsr:@std/assert@1";
import { energyParts, enoughToCompare } from "./figures.ts";

Deno.test("kWh as shown: 0.1 kWh, MWh to 0.01 from 1,000, a dash for none", () => {
  assertEquals(energyParts(12.34), ["12.3", "kWh"]);
  assertEquals(energyParts(999.96), ["1.00", "MWh"]);
  assertEquals(energyParts(4970.4), ["4.97", "MWh"]);
  // decimal rounding, as plants.shown_kwh (SOLAR-729): binary 4.35 * 10 is 43.4999…
  assertEquals(energyParts(4.35), ["4.4", "kWh"]);
  assertEquals(energyParts(1004.95), ["1.01", "MWh"]);
  assertEquals(energyParts(0), ["0.0", "kWh"]);
  assertEquals(energyParts(null), ["—", ""]);
});
Deno.test("a period before counts with readings on 90% of it", () => {
  assertEquals(enoughToCompare(6, 7), false);
  assertEquals(enoughToCompare(28, 31), true);
  assertEquals(enoughToCompare(0, 0), false);
});
