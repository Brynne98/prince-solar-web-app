// SOLAR-787: history minutes take SunSynk's own battery power where every inverter has it;
// the balance (pv + grid - load) is only a fallback and is marked as worked out. Hz is never
// read as grid watts.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { dayClock } from "../../localtime.ts";
import { historyRows, type InverterDay, parseSeries, plantSpine, spineSeries, type Sample, WEB_DAY_PARAMS } from "./invhistory.ts";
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
  // The plant's stored sign: + means discharging, so P-bat reads -1800.
  const d = day({ pv: flat(() => 3000), load: flat(() => 1000), grid: flat(() => 0), batt: flat(() => -1800), soc: flat(() => 50) });
  const r = plantSpine([d], clock, "discharging").get(at(10))!;
  assertEquals(r.batt_w, 1800);
  assertEquals(r.batt_calc, false);
  // the same firmware reading + as charging
  assertEquals(plantSpine([day({ ...d, batt: flat(() => 1800) })], clock, "charging").get(at(10))!.batt_w, 1800);
});

Deno.test("SOLAR-787 two inverters: P-bat summed per inverter, one charging, one discharging", () => {
  const a = day({ sn: "A", pv: flat(() => 3000), load: flat(() => 1000), grid: flat(() => 0), batt: flat(() => -1900) });
  const b = day({ sn: "B", pv: flat(() => 0), load: flat(() => 1500), grid: flat(() => 0), batt: flat(() => 1600) });
  const r = plantSpine([a, b], clock, "discharging").get(at(30))!;
  assertEquals(r.batt_w, 1900 - 1600);
  assertEquals(r.batt_calc, false);
});

Deno.test("SOLAR-787 an inverter without P-bat: the minute uses the balance, marked worked out", () => {
  const a = day({ sn: "A", pv: flat(() => 3000), load: flat(() => 1000), grid: flat(() => 0), batt: flat(() => -1800) });
  const b = day({ sn: "B", pv: flat(() => 1000), load: flat(() => 500), grid: flat(() => 0) });
  const r = plantSpine([a, b], clock, "discharging").get(at(30))!;
  assertEquals(r.batt_w, 2500);
  assertEquals(r.batt_calc, true);
});

Deno.test("SOLAR-787 the extra web-host series are banked with the temperatures", () => {
  const rows = historyRows({ acTemp: null, dcTemp: null, vac: null, fac: null, gridFac: null,
    battT: [{ t: 60, v: 24 }], battV: [{ t: 60, v: 52.3 }], gridV: [{ t: 60, v: 231 }], relay: [{ t: 60, v: 1 }],
    impKwh: [{ t: 60, v: 6198.6 }], expKwh: [{ t: 60, v: 21.3 }] }, clock);
  assertEquals(rows, [{ ts: clock.at(60), bt: 24, bv: 52.3, gv: 231, relay: 1, imp: 6198.6, exp: 21.3 }]);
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
  for (const id of ["20", "17", "18", "44", "751", "84", "85"]) assert(WEB_DAY_PARAMS.split(",").includes(id), `param ${id}`);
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

Deno.test("SOLAR-789 a history day has no hole before its first sample at ~00:04", async () => {
  const { toMinutes } = await import("./invhistory.ts");
  const m = toMinutes([{ t: 250, v: 700 }, { t: 550, v: 900 }]);
  assertEquals(m.slice(0, 10), [700, 700, 700, 700, 700, 700, 700, 700, 700, 900]);
  // a first sample later than the hold leaves the start empty, as before
  assertEquals(toMinutes([{ t: 1200, v: 5 }]).slice(0, 2), [null, null]);
  // an inverter that starts at 10:00 has nothing before it (only a day's start is filled)
  assertEquals(toMinutes([{ t: 36000, v: 5 }]).slice(594, 601), [null, null, null, null, null, null, 5]);
});

Deno.test("SOLAR-785 samples every 1, 2, 5, 10 minutes hold to the next, at most their 95th-percentile gap x 1.25 (120-900 s); an hour gap stays empty", async () => {
  const { toMinutes, usualHold } = await import("./invhistory.ts");
  for (const c of [1, 2, 5, 10]) {
    const samples = [];
    for (let t = 30; t < 86400; t += c * 60) if (t < 43200 || t >= 46800) samples.push({ t, v: 1000 });
    assertEquals(usualHold(samples), Math.min(900, Math.max(120, Math.round(1.25 * c * 60))), `hold at every ${c} min`);
    const m = toMinutes(samples);
    // every minute before noon is held; past noon only the hold's reach
    assertEquals(m.slice(0, 720).every((v) => v === 1000), true, `morning at every ${c} min`);
    const after = m.slice(720, 780).filter((v) => v !== null).length;
    const last = samples.filter((s) => s.t < 43200).at(-1)!.t;
    assertEquals(after, Math.max(0, Math.ceil((last + Math.min(900, Math.max(120, Math.round(1.25 * c * 60))) - 59 - 43200) / 60)), `noon gap at every ${c} min`);
    assertEquals(m.slice(781, 1440).every((v) => v === 1000), true, `afternoon at every ${c} min`);
  }
  // under 50 gaps to measure: toMinutes' 360 s
  assertEquals(usualHold(Array.from({ length: 40 }, (_, i) => ({ t: i * 600, v: 1 }))), 360);
  // a jittery 1-minute logger (one gap in ten is 6 minutes, as on 1000000000047): held 7.5 minutes, not 2
  const jitter = [];
  for (let t = 0, i = 0; t < 86400; t += i++ % 10 === 9 ? 360 : 60) jitter.push({ t, v: 1 });
  assertEquals(usualHold(jitter), 450);
  // a logger switching between ~62 s and ~124 s uploads (495944): every 2-minute gap held whole
  const alt = [];
  for (let t = 0, i = 0; t < 86400; t += i++ % 2 ? 124 : 62) alt.push({ t, v: 1 });
  assertEquals(usualHold(alt), 155);
});

Deno.test("SOLAR-787 no inverter day (history failed): no spine, not a day of 0 W", () => {
  assertEquals(plantSpine([], clock, "discharging").size, 0);
});
