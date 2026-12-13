// Mock of openapi.sunsynk.net: the pretend SunSynk logins and plants, and the answer to
// each request. Shared by the local server (scripts/mock-sunsynk/server.js) and, in
// production, the mock-sunsynk function the tester account's @mock logins reach (SOLAR-270).
//
// Each login has a different plant shape (see PLANTS / ACCOUNTS below). Values follow a
// simple daily simulation in the plant's own timezone: a clear-sky bell for PV, a
// household load profile, a battery that soaks up surplus and covers the evening,
// and the grid taking whatever is left. Deterministic for a given minute, so two
// polls in the same minute agree and history endpoints reproduce the same day.
//
// No signing, no real auth: any password works, the bearer token is the username.
// Plain JavaScript so both node and Deno load it.
// ---------------------------------------------------------------------------
// Plant shapes
// ---------------------------------------------------------------------------
// gridMode: 'import' (no export allowed), 'export' (surplus sold), 'off' (no grid at all)
// battSign: what a POSITIVE battery `power` means on this firmware
// banks: 'per-inverter' | 'shared' (one pack, every inverter reads the same BMS)
// upload: seconds between datalogger uploads (device_time only advances then)
const PLANTS = {
  5001: {
    name: "Prince home", tz: "Africa/Johannesburg", currency: "ZAR", lat: -26.2041, lon: 28.0473,
    kwp: 12.6, battKwh: 26.5, gridMode: "import", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 900, inverters: [
      { sn: "M5001A", alias: "Master", share: 0.5, upload: 60, ct: true, model: "SUNSYNK-8K-SG01LP1" },
      { sn: "S5001B", alias: "Slave", share: 0.5, upload: 300, ct: false, model: "SUNSYNK-8K-SG01LP1" },
    ],
  },
  // Lower id than 5001 on purpose: commissioned earlier at SunSynk.
  3001: {
    name: "Old exporter", tz: "Europe/London", currency: "GBP", lat: 51.5, lon: -0.12,
    kwp: 8, battKwh: 10, gridMode: "export", phases: 3, battSign: "charging", banks: "per-inverter",
    loadBase: 500, inverters: [
      { sn: "E3001A", alias: "Garage", share: 1, upload: 60, ct: true, model: "SUNSYNK-12K-SG04LP3" },
    ],
  },
  6002: {
    name: "Cabin", tz: "Africa/Windhoek", currency: "NAD", lat: -22.56, lon: 17.08,
    kwp: 4, battKwh: 10, gridMode: "off", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 300, inverters: [
      { sn: "C6002A", alias: "Cabin", share: 1, upload: 60, ct: false, model: "SUNSYNK-5K-SG04LP1" },
    ],
  },
  6003: {
    name: "Grid-tied", tz: "Australia/Sydney", currency: "AUD", lat: -33.87, lon: 151.21,
    kwp: 6.6, battKwh: 0, gridMode: "export", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 600, inverters: [
      { sn: "G6003A", alias: "Roof", share: 1, upload: 60, ct: true, model: "SUNSYNK-6K-SG03LP1" },
    ],
  },
  6004: {
    name: "Shared bank", tz: "Africa/Johannesburg", currency: "ZAR", lat: -33.93, lon: 18.42,
    kwp: 16, battKwh: 30, gridMode: "import", phases: 1, battSign: "discharging", banks: "shared", secondBank: true,
    loadBase: 1200, inverters: [
      { sn: "M6004A", alias: "Inverter 1", share: 0.5, upload: 60, ct: true, model: "SUNSYNK-8K-SG01LP1" },
      { sn: "S6004B", alias: "Inverter 2", share: 0.5, upload: 60, ct: true, model: "SUNSYNK-8K-SG01LP1" },
    ],
  },
  // Two plants no seeded user holds, so a test user has them alone (the free-week trim needs that).
  6005: {
    name: "Granny flat", tz: "Africa/Johannesburg", currency: "ZAR", lat: -25.75, lon: 28.19,
    kwp: 5, battKwh: 10, gridMode: "import", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 400, inverters: [
      { sn: "F6005A", alias: "Flat", share: 1, upload: 60, ct: true, model: "SUNSYNK-5K-SG04LP1" },
    ],
  },
  6006: {
    name: "Beach house", tz: "Africa/Johannesburg", currency: "ZAR", lat: -34.05, lon: 23.37,
    kwp: 8, battKwh: 15, gridMode: "import", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 700, inverters: [
      { sn: "B6006A", alias: "Beach", share: 1, upload: 60, ct: true, model: "SUNSYNK-8K-SG01LP1" },
    ],
  },
  // Plants only one login each sees, so several logins can be linked side by side without
  // one taking another's plants (a plant shows under the login linked last).
  6007: {
    name: "Townhouse", tz: "Africa/Johannesburg", currency: "ZAR", lat: -29.86, lon: 31.02,
    kwp: 5.5, battKwh: 10, gridMode: "import", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 500, inverters: [
      { sn: "T6007A", alias: "Townhouse", share: 1, upload: 60, ct: true, model: "SUNSYNK-5K-SG04LP1" },
    ],
  },
  6008: {
    name: "Farmhouse", tz: "Africa/Johannesburg", currency: "ZAR", lat: -29.12, lon: 26.21,
    kwp: 10, battKwh: 20, gridMode: "import", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 800, inverters: [
      { sn: "H6008A", alias: "House", share: 1, upload: 60, ct: true, model: "SUNSYNK-8K-SG01LP1" },
    ],
  },
  6009: {
    name: "Borehole", tz: "Africa/Johannesburg", currency: "ZAR", lat: -29.13, lon: 26.22,
    kwp: 3, battKwh: 5, gridMode: "off", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 250, inverters: [
      { sn: "P6009A", alias: "Pump", share: 1, upload: 60, ct: false, model: "SUNSYNK-3.6K-SG04LP1" },
    ],
  },
  6010: {
    name: "Office", tz: "Africa/Johannesburg", currency: "ZAR", lat: -26.1, lon: 28.05,
    kwp: 20, battKwh: 30, gridMode: "export", phases: 3, battSign: "discharging", banks: "per-inverter",
    loadBase: 1500, inverters: [
      { sn: "O6010A", alias: "Office", share: 1, upload: 60, ct: true, model: "SUNSYNK-12K-SG04LP3" },
    ],
  },
  6011: {
    name: "Warehouse", tz: "Africa/Johannesburg", currency: "ZAR", lat: -26.2, lon: 28.15,
    kwp: 30, battKwh: 40, gridMode: "import", phases: 3, battSign: "discharging", banks: "per-inverter",
    loadBase: 2000, inverters: [
      { sn: "W6011A", alias: "Bay 1", share: 0.5, upload: 60, ct: true, model: "SUNSYNK-12K-SG04LP3" },
      { sn: "W6011B", alias: "Bay 2", share: 0.5, upload: 60, ct: true, model: "SUNSYNK-12K-SG04LP3" },
    ],
  },
  6012: {
    name: "Shop", tz: "Africa/Johannesburg", currency: "ZAR", lat: -33.96, lon: 22.46,
    kwp: 6, battKwh: 10, gridMode: "import", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 600, inverters: [
      { sn: "K6012A", alias: "Shop", share: 1, upload: 60, ct: true, model: "SUNSYNK-5K-SG04LP1" },
    ],
  },
};

// SunSynk logins. pageSize forces pagination for the accounts that carry it.
const ACCOUNTS = {
  "brynne@mock": { plants: [5001] },
  "family@mock": { plants: [5001] },              // same plant shared to a second login
  "export@mock": { plants: [3001, 6002], pageSize: 1 },
  "nobatt@mock": { plants: [6003] },
  "shared@mock": { plants: [6004] },
  // a login nobody seeds, and an installer login (the old plan check used them)
  "solo@mock": { plants: [6003] },
  "installer@mock": { plants: [3001, 5001, 6002, 6003, 6004] },
  "flat@mock": { plants: [6005] },
  "beach@mock": { plants: [6006] },
  "home@mock": { plants: [6007] },
  "farm@mock": { plants: [6008, 6009] },
  "business@mock": { plants: [6010, 6011, 6012] },
};

// Real-time test (SOLAR-585): live1@mock to live12@mock, one fresh plant each (6013 to 6024),
// so every test account starts with a plant whose free week is unused.
for (let i = 1; i <= 12; i++) {
  const id = 6012 + i;
  PLANTS[id] = {
    name: `Test home ${i}`, tz: "Africa/Johannesburg", currency: "ZAR", lat: -26.1 - i / 100, lon: 28.0 + i / 100,
    kwp: 5, battKwh: 10, gridMode: "import", phases: 1, battSign: "discharging", banks: "per-inverter",
    loadBase: 500, inverters: [
      { sn: `L${id}A`, alias: "House", share: 1, upload: 60, ct: true, model: "SUNSYNK-5K-SG04LP1" },
    ],
  };
  ACCOUNTS[`live${i}@mock`] = { plants: [id] };
}

// A dead sign-in on demand (SOLAR-733): this login's password signs in, its token runs out
// after a minute, and SunSynk refuses to renew it. Signing in again works for another minute.
const REFUSED = "refused@mock";
PLANTS[6025] = { ...PLANTS[6005], name: "Refused home", inverters: [{ ...PLANTS[6005].inverters[0], sn: "R6025A" }] };
ACCOUNTS[REFUSED] = { plants: [6025] };

// SOLAR-697: two faults on a clock, so a linked plant has readings before each starts. From
// minute 15 to 59 of each hour (Johannesburg time, whole hours from UTC):
// - quiet@mock: its logger stops uploading. SunSynk still answers, with no upload time (as
//   2504193036 on 31 Oct, SOLAR-296), and its history has nothing for those minutes.
// - down@mock: SunSynk itself fails; every data call is a 502. Sign-in still works.
const FAULT_FROM = 15;
const QUIET = "quiet@mock", DOWN = "down@mock";
PLANTS[6026] = { ...PLANTS[6005], name: "Quiet home", quiet: true, inverters: [{ ...PLANTS[6005].inverters[0], sn: "Q6026A" }] };
PLANTS[6027] = { ...PLANTS[6005], name: "Down home", inverters: [{ ...PLANTS[6005].inverters[0], sn: "D6027A" }] };
ACCOUNTS[QUIET] = { plants: [6026] };
ACCOUNTS[DOWN] = { plants: [6027] };
// SOLAR-772: away@mock's logger stops for 70 minutes, past the 60-minute "No readings" rule:
// from minute 15 of each even hour to minute 25 of the next (Johannesburg time), as quiet@mock
PLANTS[6028] = { ...PLANTS[6005], name: "Away home", quiet: "away", inverters: [{ ...PLANTS[6005].inverters[0], sn: "A6028A" }] };
ACCOUNTS["away@mock"] = { plants: [6028] };
// the logger sent nothing in this minute of the day
const silentAt = (plant, m) => plant.quiet === "away"
  ? (Math.floor(m / 60) % 2 === 0 ? m % 60 >= FAULT_FROM : m % 60 < 25)
  : !!plant.quiet && m % 60 >= FAULT_FROM;
const faultNow = (tz, now) => localParts(tz, now).mm >= FAULT_FROM;
const quietNow = (plant, now) => { const p = localParts(plant.tz, now); return silentAt(plant, p.hh * 60 + p.mm); };
// SOLAR-972: two more faults, from minute 15 to 19 of each hour (Johannesburg time), so the grid and
// string alert pairs can be seen end to end on a linked plant:
// - gridoff@mock: the grid goes: a dated 0 V, 0 Hz, 0 W, relay open. Back to normal at minute 20.
// - string@mock: both strings make at least 300 W, day and night; string 2 drops to 1.2 V and 0 W.
const SHORT_TO = 20;
const shortFault = (tz, now) => { const mm = localParts(tz, now).mm; return mm >= FAULT_FROM && mm < SHORT_TO; };
PLANTS[6029] = { ...PLANTS[6005], name: "Grid test home", fault: "grid", inverters: [{ ...PLANTS[6005].inverters[0], sn: "G6029A" }] };
PLANTS[6030] = { ...PLANTS[6005], name: "String test home", fault: "string", inverters: [{ ...PLANTS[6005].inverters[0], sn: "S6030A" }] };
ACCOUNTS["gridoff@mock"] = { plants: [6029] };
ACCOUNTS["string@mock"] = { plants: [6030] };

// ---------------------------------------------------------------------------
// Time helpers
// ---------------------------------------------------------------------------
function localParts(tz, d = new Date()) {
  const p = new Intl.DateTimeFormat("en-CA", {
    timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false,
  }).formatToParts(d);
  const g = (t) => Number(p.find((x) => x.type === t).value);
  return { y: g("year"), m: g("month"), d: g("day"), hh: g("hour") % 24, mm: g("minute"), ss: g("second") };
}
const ymd = (p) => `${p.y}-${String(p.m).padStart(2, "0")}-${String(p.d).padStart(2, "0")}`;
const hms = (p) => `${String(p.hh).padStart(2, "0")}:${String(p.mm).padStart(2, "0")}:${String(p.ss).padStart(2, "0")}`;

/** 0..1 cloudiness for a day, stable per date so history reproduces. */
function cloudFactor(day) {
  let h = 0;
  for (const c of day) h = (h * 31 + c.charCodeAt(0)) >>> 0;
  return 0.6 + ((h % 40) / 100); // 0.6 .. 0.99
}

// ---------------------------------------------------------------------------
// The daily simulation: minute-by-minute from midnight to `uptoMin`, plant-wide.
// ---------------------------------------------------------------------------
function simulateDay(plant, day, uptoMin) {
  const cloud = cloudFactor(day);
  const reserve = 20;
  let soc = plant.battKwh > 0 ? 55 : 0;
  const rows = [];
  const tot = { pv: 0, load: 0, imp: 0, exp: 0, chg: 0, dischg: 0 };
  for (let m = 0; m <= uptoMin; m++) {
    const h = m / 60;
    const sun = Math.max(0, Math.sin(Math.PI * (h - 6) / 12.5));       // 06:00 .. 18:30
    const pv = plant.kwp * 1000 * 0.85 * cloud * sun * sun;
    let load = plant.loadBase;
    if (h >= 6 && h < 8) load += 1500;                                   // morning
    if (h >= 18 && h < 21.5) load += 2200;                               // evening
    if (h >= 12 && h < 13) load += 600;
    let batt = 0, grid = 0;
    let surplus = pv - load;
    if (plant.battKwh > 0) {
      const maxW = plant.battKwh * 250;                                  // ~C/4
      if (surplus > 0 && soc < 100) batt = Math.min(surplus, maxW);      // + = charging
      else if (surplus < 0 && soc > reserve) batt = Math.max(surplus, -maxW);
      soc += (batt / 60 / 1000) / plant.battKwh * 100;
      soc = Math.max(0, Math.min(100, soc));
      surplus -= batt;
    }
    if (plant.gridMode === "off") grid = 0;                              // surplus curtailed, deficit = brownout (ignored)
    else if (plant.gridMode === "export") grid = -surplus;               // + import / - export
    else grid = surplus < 0 ? -surplus : 0;                              // import only; surplus curtailed
    const pvEff = plant.gridMode === "off" || plant.gridMode === "import" ? Math.min(pv, load + Math.max(0, batt)) : pv;
    rows.push({ m, pv: pvEff, load, batt, grid, soc });
    tot.pv += pvEff / 60000; tot.load += load / 60000;
    if (grid > 0) tot.imp += grid / 60000; else tot.exp += -grid / 60000;
    if (batt > 0) tot.chg += batt / 60000; else tot.dischg += -batt / 60000;
  }
  return { rows, tot, cloud };
}

/** Plant state at `now` plus per-inverter split. */
function plantNow(plant, now = new Date()) {
  const p = localParts(plant.tz, now);
  const minute = p.hh * 60 + p.mm;
  const sim = simulateDay(plant, ymd(p), minute);
  const r = sim.rows[minute];
  return { p, minute, sim, r };
}

const r1 = (v) => Math.round(v * 10) / 10;
const r2 = (v) => Math.round(v * 100) / 100;

/** Datalogger time for an inverter: floors to its upload cadence. */
function deviceTime(plant, inv, now) {
  const step = inv.upload * 1000;
  return hms(localParts(plant.tz, new Date(Math.floor(now.getTime() / step) * step)));
}

function inverterRealtime(plantId, inv, now = new Date()) {
  const plant = PLANTS[plantId];
  // Sample at the inverter's last upload instant, so a slow logger repeats itself.
  const step = inv.upload * 1000;
  const at = new Date(Math.floor(now.getTime() / step) * step);
  const { p, r, sim } = plantNow(plant, at);
  const dayStr = ymd(p);
  const time = `${dayStr} ${hms(p)}`;
  const s = inv.share;
  let pv = r.pv * s, batt = r.batt * s;
  const load = r.load * s;
  // Grid: only CT-bearing inverters see it; they share it equally.
  const ctCount = plant.inverters.filter((i) => i.ct).length || 1;
  let grid = inv.ct ? r.grid / ctCount : 0;
  const nStrings = 2;
  // SOLAR-972: the battery takes up what the fault changes, so the row still balances
  // (solar + grid - battery = home) and the poller's hold keeps what was read
  const fault = plant.fault && shortFault(plant.tz, at) ? plant.fault : null;
  const stringW = Array.from({ length: nStrings }, (_, k) =>
    plant.fault !== "string" ? pv / nStrings : fault && k === 1 ? 0 : Math.max(300, pv / nStrings));
  if (plant.fault === "string") { const all = stringW[0] + stringW[1]; batt += all - pv; pv = all; }
  if (fault === "grid") { batt -= grid; grid = 0; }
  const hasBatt = plant.battKwh > 0;
  const sign = plant.battSign === "charging" ? 1 : -1;               // firmware's sign for + charging
  const battPowerRaw = hasBatt ? Math.round(batt * sign) : 0;
  const vBatt = hasBatt ? 48 + (r.soc / 100) * 5 : 0;
  const strings = Array.from({ length: nStrings }, (_, k) => {
    const ppv = stringW[k];
    const vpv = ppv > 5 ? 320 + k * 10 : 1.2;
    return { pvNo: k + 1, vpv: r1(vpv), ipv: r2(ppv > 5 ? ppv / vpv : 0), ppv: Math.round(ppv), todayPv: r1(sim.tot.pv * s / nStrings), sn: inv.sn, time };
  });
  const phaseVolt = plant.gridMode === "off" ? null : fault === "grid" ? 0 : 230 + (p.mm % 7) - 3;
  const phases = plant.phases;
  const vip = (power, volt) => Array.from({ length: phases }, (_, i) => ({
    volt: volt == null ? null : r1(volt + i * 1.5), current: volt ? r2(power / phases / volt) : 0, power: Math.round(power / phases),
  }));
  const gridGone = plant.gridMode === "off" || fault === "grid";
  const gridPayload = {
    pac: Math.round(grid), fac: gridGone ? 0 : 50.0, pf: 0.98, qac: 0,
    etodayFrom: r1(sim.tot.imp / ctCount), etodayTo: r1(sim.tot.exp / ctCount),
    etotalFrom: r1(4200 + sim.tot.imp / ctCount), etotalTo: r1(plant.gridMode === "export" ? 1800 + sim.tot.exp : 0),
    acRealyStatus: gridGone ? "0" : "1", status: gridGone ? 0 : 1,
  };
  if (plant.gridMode !== "off") gridPayload.vip = vip(grid, phaseVolt);
  const batteryPayload = hasBatt ? {
    power: battPowerRaw, soc: Math.round(r.soc), voltage: r1(vBatt), current: r1(battPowerRaw / vBatt), temp: 27 + (p.hh > 12 ? 3 : 0),
    capacity: Math.round(plant.battKwh * 1000 / 51.2 / (plant.banks === "shared" ? 1 : plant.inverters.length)), numberOfBatteries: plant.banks === "shared" ? 6 : 3,
    etodayChg: r1(sim.tot.chg * s), etodayDischg: r1(sim.tot.dischg * s), etotalChg: r1(3100 + sim.tot.chg * s), etotalDischg: r1(2900 + sim.tot.dischg * s),
    type: "Lithium", status: batt > 5 ? 1 : batt < -5 ? 2 : 0,
  } : { power: 0, soc: 0, voltage: 0, current: 0, temp: -100, capacity: 0, numberOfBatteries: 0, etodayChg: 0, etodayDischg: 0, etotalChg: 0, etotalDischg: 0, type: "", status: 0 };
  if (hasBatt && plant.secondBank && inv === plant.inverters[0]) {
    batteryPayload.soc2 = Math.max(0, Math.round(r.soc) - 2); batteryPayload.voltage2 = r1(vBatt - 0.3);
    batteryPayload.current2 = r1(battPowerRaw / vBatt / 2); batteryPayload.power2 = Math.round(battPowerRaw / 2); batteryPayload.temp2 = 26;
  }
  return {
    input: { pac: Math.round(pv), etoday: r1(sim.tot.pv * s), etotal: r1(9800 + sim.tot.pv * s), pvIV: strings, mpptIV: [] },
    grid: gridPayload,
    battery: batteryPayload,
    load: { totalPower: Math.round(load), dailyUsed: r1(sim.tot.load * s), totalUsed: r1(12000 + sim.tot.load * s), loadFac: 50.0, vip: vip(load, 230), upsPowerL1: Math.round(load) },
    output: { pac: Math.round(load + Math.max(0, -grid)), pInv: Math.round(pv), fac: 50.0, vip: vip(load, 230) },
    deviceTime: time,
  };
}

// ---------------------------------------------------------------------------
// History endpoints
// ---------------------------------------------------------------------------
function feedRecords(plant, day, key, stepMin = 5, fmt = "hm") {
  const p = localParts(plant.tz);
  const isToday = day === ymd(p);
  const upto = isToday ? p.hh * 60 + p.mm : 1439;
  const sim = simulateDay(plant, day, upto);
  const out = [];
  for (let m = 0; m <= upto; m += stepMin) {
    if (silentAt(plant, m)) continue;   // the logger sent nothing then
    const r = sim.rows[m];
    const v = key === "pv" ? r.pv : key === "load" ? r.load : key === "batt" ? -r.batt : key === "grid" ? r.grid : r.soc;
    const hh = String(Math.floor(m / 60)).padStart(2, "0"), mm = String(m % 60).padStart(2, "0");
    out.push({ time: fmt === "hm" ? `${hh}:${mm}` : `${day} ${hh}:${mm}:00`, value: String(Math.round(v)) });
  }
  return out;
}
/** Days the cloud "still has": last 10 days only, like the real feed. */
// The plant feed is kept ~10 days, per-inverter history ~60 (API.md: 1-2 weeks
// vs 2+ months on the real cloud). The 60-day link backfill (0044) leans on that gap.
function feedHasDay(plant, day, keepDays = 10) {
  const p = localParts(plant.tz);
  const today = Date.UTC(p.y, p.m - 1, p.d);
  const [y, m, d] = day.split("-").map(Number);
  const diff = (today - Date.UTC(y, m - 1, d)) / 86400000;
  return diff >= 0 && diff <= keepDays;
}
function plantDayFeed(plant, day) {
  if (!feedHasDay(plant, day)) return { infos: [] };
  return { infos: [
    { label: "PV", unit: "W", records: feedRecords(plant, day, "pv") },
    { label: "Battery", unit: "W", records: feedRecords(plant, day, "batt") },
    { label: "SOC", unit: "%", records: feedRecords(plant, day, "soc") },
    { label: "Load", unit: "W", records: feedRecords(plant, day, "load") },
    { label: "Grid", unit: "W", records: feedRecords(plant, day, "grid") },
  ] };
}
const COMMISSIONED = "2025-11-03";
function dayTotals(plant, day) {
  if (day < COMMISSIONED) return null;
  const sim = simulateDay(plant, day, 1439);
  return sim.tot;
}
function monthFeed(plant, ym) {
  const [y, m] = ym.split("-").map(Number);
  const days = new Date(Date.UTC(y, m, 0)).getUTCDate();
  const p = localParts(plant.tz);
  const rec = { pv: [], load: [], imp: [], exp: [], chg: [], dischg: [] };
  for (let d = 1; d <= days; d++) {
    const day = `${y}-${String(m).padStart(2, "0")}-${String(d).padStart(2, "0")}`;
    if (day > ymd(p)) break;
    const t = dayTotals(plant, day);
    if (!t) continue;
    for (const k of Object.keys(rec)) rec[k].push({ time: day, value: r1(t[k]).toString() });
  }
  return { infos: [
    { label: "PV", records: rec.pv }, { label: "Load", records: rec.load },
    { label: "Purchased", records: rec.imp }, { label: "Sold", records: rec.exp },
    { label: "Charge", records: rec.chg }, { label: "Discharge", records: rec.dischg },
  ] };
}
function yearFeed(plant, y) {
  const p = localParts(plant.tz);
  const rec = { pv: [], load: [], imp: [], exp: [], chg: [], dischg: [] };
  for (let m = 1; m <= 12; m++) {
    const ym = `${y}-${String(m).padStart(2, "0")}`;
    if (ym > ymd(p).slice(0, 7)) break;
    const mf = monthFeed(plant, ym).infos;
    const sum = (label) => r1((mf.find((i) => i.label === label).records).reduce((a, r) => a + Number(r.value), 0));
    if (!mf[0].records.length) continue;
    rec.pv.push({ time: String(m), value: String(sum("PV")) }); rec.load.push({ time: String(m), value: String(sum("Load")) });
    rec.imp.push({ time: String(m), value: String(sum("Purchased")) }); rec.exp.push({ time: String(m), value: String(sum("Sold")) });
    rec.chg.push({ time: String(m), value: String(sum("Charge")) }); rec.dischg.push({ time: String(m), value: String(sum("Discharge")) });
  }
  return { infos: [
    { label: "PV", records: rec.pv }, { label: "Load", records: rec.load },
    { label: "Purchased", records: rec.imp }, { label: "Sold", records: rec.exp },
    { label: "Charge", records: rec.chg }, { label: "Discharge", records: rec.dischg },
  ] };
}
/** Per-inverter history: one series, at the logger's cadence. */
function inverterDay(plantId, inv, day, column) {
  const plant = PLANTS[plantId];
  if (!feedHasDay(plant, day, 60)) return { infos: [] };
  const step = Math.max(1, Math.round(inv.upload / 60));
  const s = inv.share;
  const ctCount = plant.inverters.filter((i) => i.ct).length || 1;
  const scale = (k) => (rec) => rec.map((r) => ({ ...r, value: String(Math.round(Number(r.value) * (k === "grid" ? (inv.ct ? 1 / ctCount : 0) : s))) }));
  const rec = (k) => feedRecords(plant, day, k, step, "full");
  if (column === "soc") return { infos: [{ label: "SOC", unit: "%", records: plant.battKwh > 0 ? rec("soc") : [] }] };
  if (column === "ppv") return { infos: [{ label: "P-pv", unit: "W", records: scale("pv")(rec("pv")) }] };
  // the extras (recover's walk and the poller's 10-minute call, SOLAR-398): temperatures follow the sun
  if (/igbt_temp/.test(column || "")) {
    const pv = rec("pv");
    const warm = (base, k) => pv.map((r) => ({ time: r.time, value: String(r1(base + k * Number(r.value) / Math.max(1, plant.kwp * 1000))) }));
    return { infos: [
      // the history step asks P-pv with the extras in one call (OUTPUT_COLUMNS)
      ...(/(^|,)ppv(,|$)/.test(column) ? [{ label: "P-pv", unit: "W", records: scale("pv")(pv) }] : []),
      { label: "AC TEMP", unit: "℃", records: warm(44, 10) },
      { label: "DC TEMP", unit: "℃", records: warm(55, 12) },
      { label: "V-ac-1", unit: "V", records: pv.map((r) => ({ time: r.time, value: "238.5" })) },
      { label: "F-ac", unit: "Hz", records: pv.map((r) => ({ time: r.time, value: "50.01" })) },
    ] };
  }
  if (column === "pac" ) return { infos: [{ label: "P-Grid", unit: "W", records: scale("grid")(rec("grid")) }] };
  if (column === "pac-load") return { infos: [{ label: "P-Load", unit: "W", records: scale("load")(rec("load")) }] };
  if (column === "vpv" || column === "ipv") {
    const pvRec = scale("pv")(rec("pv"));
    const infos = [];
    for (let k = 1; k <= 2; k++) {
      infos.push({ label: `${column === "vpv" ? "V" : "I"}-PV-${k}`, records: pvRec.map((r) => {
        const ppv = Number(r.value) / 2; const vpv = ppv > 5 ? 320 + k * 10 : 1.2;
        return { time: r.time, value: column === "vpv" ? String(r1(vpv)) : String(r2(ppv > 5 ? ppv / vpv : 0)) };
      }) });
    }
    return { infos };
  }
  return { infos: [] };
}

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------
const ok = (data, extra = {}) => ({ status: 200, json: { code: 0, msg: "Success", success: true, data, ...extra } });
const fail = (status, msg) => ({ status, json: { code: status, msg, success: false, data: null } });
function page(list, q, pageSize) {
  const limit = Math.min(Number(q.get("limit")) || 20, pageSize || 1000);
  const pg = Math.max(1, Number(q.get("page")) || 1);
  return { pageSize: limit, pageNumber: pg, total: list.length, infos: list.slice((pg - 1) * limit, pg * limit) };
}
function findInverter(sn) {
  for (const [id, plant] of Object.entries(PLANTS)) {
    const inv = plant.inverters.find((i) => i.sn === sn);
    if (inv) return { plantId: Number(id), plant, inv };
  }
  return null;
}

/**
 * One request to the mock: { method, path, query (URLSearchParams), auth (Authorization
 * header), body (raw text), idOffset } -> { status, json }. idOffset moves every plant id
 * the mock shows up by that much (production, SOLAR-270), so a fake plant never shares
 * an id with a real SunSynk plant; paths carry the moved id.
 */
export function handle({ method, path, query: q, auth = "", body = "", idOffset = 0, now = new Date() }) {
  const pub = (id) => id + idOffset;
  const own = (s) => Number(s) - idOffset;
  if (path === "/oauth/token" && method === "POST") {
    let b = {};
    try { b = JSON.parse(body || "{}"); } catch { /* empty */ }
    const renewal = b.grant_type === "refresh_token";
    const user = renewal ? String(b.refresh_token || "").replace(/^rt:/, "") : String(b.username || "");
    if (!ACCOUNTS[user] || (b.grant_type === "password" && !b.password) || (renewal && user === REFUSED)) return ok(null, { msg: "username or password error" });
    return ok({ access_token: `at:${user}`, refresh_token: `rt:${user}`, token_type: "bearer", expires_in: user === REFUSED ? 60 : 604800, scope: "all" });
  }

  const user = auth.replace(/^Bearer\s+/i, "").replace(/^at:/, "");
  const acc = ACCOUNTS[user];
  if (!acc) return fail(401, "unauthorized");
  if (user === DOWN && faultNow(PLANTS[6027].tz, now)) return fail(502, "Bad Gateway");
  const myPlants = acc.plants.map((id) => ({ id: pub(id), name: PLANTS[id].name }));

  let m;
  if (path === "/plants") return ok(page(myPlants, q, acc.pageSize));
  if ((m = /^\/plant\/(\d+)$/.exec(path))) {
    const id = own(m[1]), plant = PLANTS[id];
    if (!plant || !acc.plants.includes(id)) return fail(404, "no such plant");
    return ok({ id: pub(id), name: plant.name, timezone: { code: plant.tz }, currency: { code: plant.currency }, lat: plant.lat, lon: plant.lon, totalPower: plant.kwp });
  }
  if (path === "/inverters") {
    const list = acc.plants.flatMap((id) => PLANTS[id].inverters.map((i) => ({
      sn: i.sn, alias: i.alias, plant: { id: pub(id), name: PLANTS[id].name }, model: i.model, equipModel: i.model, status: 1, gsn: `E${i.sn}`,
      version: { softVer: "1.6.2", hmiVer: "E.4.3.1" }, commTypeName: "WiFi",
    })));
    return ok(page(list, q, acc.pageSize));
  }
  if ((m = /^\/inverter\/([A-Z0-9]+)\/realtime\/(input|output)$/.exec(path))) {
    const f = findInverter(m[1]); if (!f) return fail(404, "no such inverter");
    // a quiet logger: an answer with no upload time and nothing in it
    if (quietNow(f.plant, now)) return ok(m[2] === "input" ? { pac: 0, etoday: 0, etotal: 0, pvIV: [], mpptIV: [] } : { pac: 0 });
    return ok(inverterRealtime(f.plantId, f.inv, now)[m[2]]);
  }
  if ((m = /^\/inverter\/(grid|battery|load)\/([A-Z0-9]+)\/realtime$/.exec(path))) {
    const f = findInverter(m[2]); if (!f) return fail(404, "no such inverter");
    if (quietNow(f.plant, now)) return ok({ pac: 0, power: 0, totalPower: 0 });
    return ok(inverterRealtime(f.plantId, f.inv, now)[m[1]]);
  }
  if ((m = /^\/plant\/energy\/(\d+)\/(day|month|year)$/.exec(path))) {
    const plant = PLANTS[own(m[1])]; if (!plant) return fail(404, "no such plant");
    const date = q.get("date") || "";
    if (m[2] === "day") return ok(plantDayFeed(plant, date));
    if (m[2] === "month") return ok(monthFeed(plant, date));
    return ok(yearFeed(plant, date));
  }
  if ((m = /^\/inverter\/battery\/([A-Z0-9]+)\/day$/.exec(path))) { const f = findInverter(m[1]); return f ? ok(inverterDay(f.plantId, f.inv, q.get("date"), "soc")) : fail(404, "x"); }
  if ((m = /^\/inverter\/grid\/([A-Z0-9]+)\/day$/.exec(path))) { const f = findInverter(m[1]); return f ? ok(inverterDay(f.plantId, f.inv, q.get("date"), "pac")) : fail(404, "x"); }
  if ((m = /^\/inverter\/([A-Z0-9]+)\/output\/day$/.exec(path))) { const f = findInverter(m[1]); return f ? ok(inverterDay(f.plantId, f.inv, q.get("date"), q.get("column"))) : fail(404, "x"); }
  if ((m = /^\/inverter\/load\/([A-Z0-9]+)\/day$/.exec(path))) { const f = findInverter(m[1]); return f ? ok(inverterDay(f.plantId, f.inv, q.get("date"), "pac-load")) : fail(404, "x"); }
  if ((m = /^\/inverter\/([A-Z0-9]+)\/input\/day$/.exec(path))) { const f = findInverter(m[1]); return f ? ok(inverterDay(f.plantId, f.inv, q.get("date"), q.get("column"))) : fail(404, "x"); }
  return fail(404, `mock: no route for ${path}`);
}
export const LOGINS = Object.keys(ACCOUNTS);
export { PLANTS, ACCOUNTS };   // the load test adds its fleet (load-test/v3/sunsynk.mjs)
