// The figures the screens and the emails share (SOLAR-715).
import { assertEquals } from "jsr:@std/assert@1";
import { changeWords, energyParts, moneyMail } from "./figures.ts";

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

// SOLAR-794: the emails print money and changes as before until the owner picks one form (ONE_FORM)
Deno.test("money and changes as they printed before", () => {
  assertEquals([moneyMail(9950), moneyMail(12300), moneyMail(57.4)], ["R9,950", "R12,300", "R57"]);
  assertEquals(changeWords({ as: "delta", delta: 1250 })?.abs, "1250 kWh");
  assertEquals(changeWords({ as: "delta", delta: 12.4 })?.abs, "12 kWh");
  assertEquals(changeWords({ as: "delta", delta: 8.44 })?.abs, "8.4 kWh");
  assertEquals(changeWords({ as: "pct", pct: 0.4 })?.abs, "0.4%");
  assertEquals(changeWords({ as: "pct", pct: 0.03 }), { n: 0.03, abs: "0%", flat: true });
  assertEquals(changeWords({ as: "delta", delta: 300 }, "%", moneyMail)?.abs, "R300");
});
