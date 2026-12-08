// SOLAR-863: the stored SunSynk fault codes are whole, sourced and safe for owners.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { SUNSYNK_CODES, SUNSYNK_MANUALS, sunsynkCode } from "./codes.ts";

Deno.test("every code F01-F64 once, each with a meaning and a manual", () => {
  assertEquals(SUNSYNK_CODES.map((c) => c.code), Array.from({ length: 64 }, (_, i) => `F${String(i + 1).padStart(2, "0")}`));
  for (const c of SUNSYNK_CODES) {
    assert(c.name.trim() && c.says.trim(), c.code);
    assert(c.src.length > 0, `${c.code} has no source`);
    for (const [m, page] of c.src) assert(SUNSYNK_MANUALS[m] && page > 0, `${c.code} bad source ${m}/${page}`);
  }
});

Deno.test("owner text never sends them to change a setting or call someone", () => {
  for (const c of SUNSYNK_CODES) {
    const text = `${c.says} ${c.check ?? ""}`;
    assert(!/install|setting|sunsynk|\breset|restart|\bopen\b|contact (us|sunsynk|your|the)|LCD/i.test(text), `${c.code}: ${text}`);
  }
});

Deno.test("lookup takes the code as the inverter shows it", () => {
  assertEquals(sunsynkCode("f56")?.says, "Battery voltage too low.");
  assertEquals(sunsynkCode(" F05 ")?.code, "F05");
  assertEquals(sunsynkCode("F99"), undefined);
});
