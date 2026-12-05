// The figures the screens, the emails and the pop-ups share (SOLAR-715, SOLAR-794).
import { assertEquals } from "jsr:@std/assert@1";
import { changeWords, energyParts, moneyText, pctParts } from "./figures.ts";

Deno.test("kWh as shown: 0.1 kWh under 1,000, whole kWh from 1,000, MWh to 0.1 from 10,000, a dash for none", () => {
  assertEquals(energyParts(12.34), ["12.3", "kWh"]);
  assertEquals(energyParts(999.94), ["999.9", "kWh"]);
  assertEquals(energyParts(999.96), ["1,000", "kWh"]);
  assertEquals(energyParts(9949.6), ["9,950", "kWh"]);
  // the server's shared unit for figures side by side (plants.shown_unit): MWh under 10,000 too
  assertEquals(energyParts(9585, "MWh"), ["9.6", "MWh"]);
  assertEquals(energyParts(812.4, "MWh"), ["0.8", "MWh"]);
  assertEquals(energyParts(9585, "kWh"), ["9,585", "kWh"]);
  assertEquals(energyParts(9999.5), ["10.0", "MWh"]);
  assertEquals(energyParts(12345.6), ["12.3", "MWh"]);
  // decimal rounding, as plants.shown_kwh (SOLAR-729): binary 4.35 * 10 is 43.4999…
  assertEquals(energyParts(4.35), ["4.4", "kWh"]);
  assertEquals(energyParts(0), ["0.0", "kWh"]);
  // as Postgres: halves away from zero
  assertEquals(energyParts(-9999.5), ["-10.0", "MWh"]);
  assertEquals(energyParts(-0.04), ["0.0", "kWh"]);
  assertEquals(energyParts(null), ["—", ""]);
});

Deno.test("money as shown: cents under R1,000, whole rand from R1,000, R0.1k steps from R10,000", () => {
  assertEquals([moneyText(123.4), moneyText(0), moneyText(999.996), moneyText(9950.4), moneyText(12345)],
    ["R123.40", "R0.00", "R1,000", "R9,950", "R12.3k"]);
  assertEquals(moneyText(9999.6), "R10.0k");
  assertEquals(moneyText(-9999.5), "-R10.0k");
  assertEquals(moneyText(null), "—");
});

Deno.test("independence to one decimal", () => {
  assertEquals(pctParts(70.4), ["70.4", "%"]);
  assertEquals(pctParts(100), ["100.0", "%"]);
  assertEquals(pctParts(null), ["—", ""]);
});

Deno.test("changes: kWh as every kWh figure, % whole from 1%, the server's decimals for independence", () => {
  assertEquals(changeWords({ as: "delta", delta: 1250 })?.abs, "1,250 kWh");
  assertEquals(changeWords({ as: "delta", delta: 12345 })?.abs, "12.3 MWh");
  assertEquals(changeWords({ as: "delta", delta: 12.4 })?.abs, "12.4 kWh");
  assertEquals(changeWords({ as: "pct", pct: 0.4 })?.abs, "0.4%");
  assertEquals(changeWords({ as: "pct", pct: 12.4 })?.abs, "12%");
  assertEquals(changeWords({ as: "pct", pct: 2.4, dp: 1 })?.abs, "2.4%");
  assertEquals(changeWords({ as: "pct", pct: 0.03 }), { n: 0.03, abs: "0%", flat: true });
  assertEquals(changeWords({ as: "delta", delta: 300 }, "%", moneyText)?.abs, "R300.00");
});
