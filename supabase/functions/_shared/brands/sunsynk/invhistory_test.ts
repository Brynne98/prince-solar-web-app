// SOLAR-787: SunSynk's history series as banked. Hz is never read as grid watts.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { dayClock } from "../../localtime.ts";
import { historyRows, type InverterDay, parseSeries, spineSeries, WEB_DAY_PARAMS } from "./invhistory.ts";
import { brandOf } from "../index.ts";

const clock = dayClock("Africa/Johannesburg", "2026-11-20");
const day = (o: Partial<InverterDay>): InverterDay => ({
  sn: "A", failed: 0, pv: null, grid: null, load: null, soc: null, batt: null,
  acTemp: null, dcTemp: null, vac: null, fac: null, gridFac: null, labels: {}, ...o,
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

Deno.test("SOLAR-790 the power series are banked as SunSynk sends them, beside the temperatures", () => {
  const rows = historyRows({ ...day({ pv: [{ t: 60, v: 1200 }], grid: [{ t: 60, v: -300 }], batt: [{ t: 60, v: -900 }], soc: [{ t: 60, v: 55 }] }),
    acTemp: [{ t: 60, v: 40 }] }, clock);
  assertEquals(rows, [{ ts: clock.at(60), ac: 40, pv: 1200, grid: -300, batt: -900, soc: 55 }]);
});
