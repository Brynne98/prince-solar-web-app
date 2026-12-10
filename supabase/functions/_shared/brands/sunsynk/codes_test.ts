// SOLAR-863: the stored SunSynk fault codes are whole, sourced and safe for owners.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { SUNSYNK_CODES, SUNSYNK_MANUALS, sunsynkCode } from "./codes.ts";

const pad = (n: number) => String(n).padStart(2, "0");
const meanings = () => SUNSYNK_CODES.flatMap((c) => [{ ...c, at: c.code }, ...(c.other ?? []).map((o) => ({ ...o, at: `${c.code}/${o.group}` }))]);

Deno.test("every code F01-F87, W01-W10, W31, W32 once, each meaning with a manual", () => {
  const want = [...Array.from({ length: 87 }, (_, i) => `F${pad(i + 1)}`), ...Array.from({ length: 10 }, (_, i) => `W${pad(i + 1)}`), "W31", "W32"];
  assertEquals(SUNSYNK_CODES.map((c) => c.code), want);
  for (const m of meanings()) {
    assert(m.name.trim() && m.says.trim(), m.at);
    assert(m.src.length > 0, `${m.at} has no source`);
    for (const [i, page] of m.src) assert(SUNSYNK_MANUALS[i] && page > 0, `${m.at} bad source ${i}/${page}`);
  }
  for (const c of SUNSYNK_CODES) {
    const groups = (c.other ?? []).map((o) => o.group);
    assertEquals(new Set(groups).size, groups.length, `${c.code} has a group twice`);
  }
});

Deno.test("owner text never sends them to change a setting or call someone", () => {
  for (const m of meanings()) {
    const text = `${m.says} ${m.check ?? ""}`;
    assert(!/install|setting|sunsynk|\breset|restart|\bopen\b|contact (us|sunsynk|your|the)|LCD/i.test(text), `${m.at}: ${text}`);
  }
});

Deno.test("lookup takes the code as the inverter shows it", () => {
  assertEquals(sunsynkCode("f56")?.says, "Battery voltage too low.");
  assertEquals(sunsynkCode(" F05 ")?.code, "F05");
  assertEquals(sunsynkCode("F99"), undefined);
  assertEquals(sunsynkCode("w31")?.name, "Battery_comm_warn");
});

Deno.test("a model group gets its own meaning, others the usual one", () => {
  assertEquals(sunsynkCode("F60")?.name, "AC_W_GridCurr_High_Fault");
  assertEquals(sunsynkCode("F60", "hv")?.name, "GEN_FAULT");
  assertEquals(sunsynkCode("F60", "lp")?.name, "Smoke alarm");
  assertEquals(sunsynkCode("F60", "lp")?.code, "F60");
  assertEquals(sunsynkCode("F01", "hv")?.name, "DC_Inversed_Failure");
  assertEquals(sunsynkCode("F07", "lv3")?.name, "DC_START_Failure");
  assertEquals(sunsynkCode("F46", "lv3")?.name, "Backup Battery Fault");
  assertEquals(sunsynkCode("F46", "hv")?.name, "AC_UV_UnderVolt_Fault");
  assertEquals(sunsynkCode("F33", "max")?.name, "LOAD short circuit");
  assertEquals(sunsynkCode("F33", "max")?.code, "F33");
  assertEquals(sunsynkCode("F62", "hv")?.name, "DRMs0_stop");
});

Deno.test("codes above F64 are Maximus only, from its manual", () => {
  const max = SUNSYNK_MANUALS.findIndex((u) => u.includes("Maximus"));
  assert(max >= 0);
  for (let n = 65; n <= 87; n++) {
    const c = sunsynkCode(`F${n}`);
    assert(c, `F${n} missing`);
    assertEquals(c.src.every(([i]) => i === max), true, `F${n} has a source besides Maximus`);
  }
  assertEquals(sunsynkCode("F77")?.name, "GEN voltage abnormal");
});
