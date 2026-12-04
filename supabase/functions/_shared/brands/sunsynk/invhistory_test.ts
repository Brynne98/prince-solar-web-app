// SOLAR-787: history minutes take SunSynk's own battery power where every inverter has it;
// the balance (pv + grid - load) is only a fallback and is marked as worked out. Hz is never
// read as grid watts.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { dayClock } from "../../localtime.ts";
import { type InverterDay, parseSeries, plantSpine, spineSeries, type Sample, WEB_DAY_PARAMS } from "./invhistory.ts";
import { brandOf } from "../index.ts";

const clock = dayClock("Africa/Johannesburg", "2026-11-20");
// one sample a minute from 10:00 to 11:00, the value given by f(minute)
const flat = (f: (m: number) => number): Sample[] =>
  Array.from({ length: 60 }, (_, m) => ({ t: 36000 + m * 60, v: f(m) }));
const day = (o: Partial<InverterDay>): InverterDay => ({
  sn: "A", failed: 0, pv: null, grid: null, load: null, soc: null, batt: null,
  acTemp: null, dcTemp: null, vac: null, fac: null, gridFac: null, labels: {}, ...o,
});
const at = (m: number) => clock.at(36000 + m * 60);

Deno.test("SOLAR-787 battery is SunSynk's P-bat, not the balance: losses are not charging", () => {
  // 3 kW solar, 1 kW home, no grid: the balance says 2 kW into the battery, the battery took 1.8 kW.
  // This firmware reports discharging as positive, so P-bat reads -1800.
  const d = day({ pv: flat(() => 3000), load: flat(() => 1000), grid: flat(() => 0), batt: flat(() => -1800), soc: flat(() => 50) });
  const r = plantSpine([d], clock).get(at(10))!;
  assertEquals(r.batt_w, 1800);
  assertEquals(r.batt_calc, false);
});

Deno.test("SOLAR-787 the P-bat sign is set per inverter: one reads charging positive, one negative", () => {
  const a = day({ sn: "A", pv: flat(() => 3000), load: flat(() => 1000), grid: flat(() => 0), batt: flat(() => 1900) });
  const b = day({ sn: "B", pv: flat(() => 0), load: flat(() => 1500), grid: flat(() => 0), batt: flat(() => 1600) });
  // A charges 1.9 kW (reads +), B discharges 1.6 kW (its firmware reads discharging +)
  const r = plantSpine([a, b], clock).get(at(30))!;
  assertEquals(r.batt_w, 1900 - 1600);
  assertEquals(r.batt_calc, false);
});

Deno.test("SOLAR-787 an inverter without P-bat: the minute uses the balance, marked worked out", () => {
  const a = day({ sn: "A", pv: flat(() => 3000), load: flat(() => 1000), grid: flat(() => 0), batt: flat(() => 1800) });
  const b = day({ sn: "B", pv: flat(() => 1000), load: flat(() => 500), grid: flat(() => 0) });
  const r = plantSpine([a, b], clock).get(at(30))!;
  assertEquals(r.batt_w, 2500);
  assertEquals(r.batt_calc, true);
});

Deno.test("SOLAR-787 P-bat with no sign to learn from (never above the noise): the balance, marked", () => {
  const d = day({ pv: flat(() => 0), load: flat(() => 40), grid: flat(() => 40), batt: flat(() => 0) });
  const r = plantSpine([d], clock).get(at(30))!;
  assertEquals(r.batt_w, 0);
  assertEquals(r.batt_calc, true);
});

Deno.test("SOLAR-787 F-grid (Hz) is never grid power", () => {
  const m = parseSeries({ infos: [{ label: "F-grid", records: [{ time: "10:00:00", value: "50.01" }] }] });
  assertEquals(spineSeries(m, "grid"), null);
  const both = parseSeries({ infos: [
    { label: "F-grid", records: [{ time: "10:00:00", value: "50.01" }] },
    { label: "Grid", records: [{ time: "10:00:00", value: "1234" }] },
  ] });
  assertEquals(spineSeries(both, "grid")?.[0].v, 1234);
  const load = parseSeries({ infos: [{ label: "F-load", records: [{ time: "10:00:00", value: "50" }] }] });
  assertEquals(spineSeries(load, "load"), null);
});

Deno.test("SOLAR-787 web host: P-bat rides along in the one call", () => {
  assert(WEB_DAY_PARAMS.split(",").includes("20"), "param 20 is P-bat");
});

Deno.test("SOLAR-787 an answer with no samples counts as not answered, so the day is tried again", async () => {
  const b = brandOf("mock");
  const t = await b.signIn("solo@mock", "any");
  const acc = { id: "787", user_id: "u", username: "solo@mock", brand: "mock", access_token: t.access_token, access_expires_at: t.expires_at };
  const [inv] = await b.listInverters(acc);
  // the fake's feed holds 60 days; a year back every endpoint answers with empty series
  const old = new Date(Date.now() - 365 * 86400e3).toISOString().slice(0, 10);
  const empty = await b.history.inverterDay(acc, inv.sn, old, false);
  assert(empty.failed > 0, `failed ${empty.failed}`);
  const recent = new Date(Date.now() - 2 * 86400e3).toISOString().slice(0, 10);
  assertEquals((await b.history.inverterDay(acc, inv.sn, recent, false)).failed, 0);
});
