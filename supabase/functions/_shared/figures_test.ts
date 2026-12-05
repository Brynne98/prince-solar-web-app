// The figures the screens and the emails share (SOLAR-715).
import { assertEquals } from "jsr:@std/assert@1";
import { changeWords, energyParts, moneyText } from "./figures.ts";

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

// SOLAR-794: the emails print money and changes with the app's words (scripts/trend-badge-test.mjs
// checks the same figures in the app)
Deno.test("money and changes as the app shows them", () => {
  assertEquals([moneyText(9950), moneyText(57.4), moneyText(-120)], ["R9,950", "R57", "-R120"]);
  assertEquals([moneyText(12300), moneyText(10000), moneyText(1234500)], ["R12.3k", "R10.0k", "R1,234.5k"]);
  assertEquals(changeWords({ as: "delta", delta: 1250 })?.abs, "1.25 MWh");
  assertEquals(changeWords({ as: "delta", delta: 12.4 })?.abs, "12 kWh");
  assertEquals(changeWords({ as: "pct", pct: 0.4 })?.abs, "0.4%");
  assertEquals(changeWords({ as: "pct", pct: 0.03 }), { n: 0.03, abs: "0%", flat: true });
  assertEquals(changeWords({ as: "delta", delta: 300 }, "%", moneyText)?.abs, "R300");
  // the number is always "en": a currency whose locale skips 4-digit grouping still gets ","
  assertEquals(moneyText(9950, "MZN").replace(/\s/g, " "), "9,950 MTn");
  assertEquals(moneyText(3.5, "ZAR", 2), "R3.50");
});
