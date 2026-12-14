// The alert words in text.ts (SOLAR-645 step 6; SOLAR-727 rewrote them: the event in 2-3 words,
// then what happened with its numbers, never the time the list shows beside it). A change here
// is a change of words on screen and in pop-ups.
//   npx --yes deno@2.5.6 test --node-modules-dir=none supabase/functions/_shared/alerts_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import { alertLine, alertMail, alertPush } from "./text.ts";
import { plantEvent } from "./email.ts";

const TZ = "Africa/Johannesburg", CREATED = 1764000060;
// kind, data, list title, list body, list time, pop-up with two plants [title, body]
const ROWS: [string, Record<string, unknown>, string, string | null, string, [string, string]][] = [
  ["grid_down", {"since": 1764000000, "chargePct": 62}, "Grid off", "Battery 62%.", "18:00", ["Prince Home", "Grid off. Battery 62%."]],
  ["grid_down", {"from": 1763995000, "since": 1764000000}, "Grid off", "Went off after 16:36.", "18:00", ["Prince Home", "Grid off. Went off after 16:36."]],
  ["grid_back", {"at": 1764000000, "since": 1763994420}, "Grid back", "Off for 1h 33m.", "18:00", ["Prince Home", "Grid back. Off for 1h 33m."]],
  ["batt_hot", {"at": 1764000000, "since": 1763999000, "tempC": 46.5, "limitC": 45}, "Battery hot", "46.5 °C. Notices start above 45 °C.", "18:00", ["Prince Home", "Battery hot. 46.5 °C. Notices start above 45 °C."]],
  ["batt_hot_back", {"at": 1764000000, "since": 1763996400, "tempC": 42}, "Battery cooled", "Down to 42 °C. Hot for 1h.", "18:00", ["Prince Home", "Battery cooled. Down to 42 °C. Hot for 1h."]],
  ["bank_drift", {"banks": [{"name": "Inv A", "chargePct": 70}, {"name": "Inv B", "chargePct": 52}], "since": 1764000000}, "Batteries uneven", "Charged to 70% and 52%, 18 points apart.", "18:00", ["Prince Home", "Batteries uneven. Charged to 70% and 52%, 18 points apart."]],
  ["battery_low", {"at": 1764000000, "chargePct": 28, "levelPct": 30, "reservePct": 20, "toEmpty": 100}, "Battery low", "28%, below your 30%. About 1h 40m left.", "18:00", ["Prince Home", "Battery low. 28%, below your 30%. About 1h 40m left."]],
  ["battery_low", {"at": 1764000000, "chargePct": 28, "levelPct": 30, "reservePct": 20, "toEmpty": null}, "Battery low", "28%, below your 30%.", "18:00", ["Prince Home", "Battery low. 28%, below your 30%."]],
  ["bank_drift_back", {"at": 1764000000, "banks": [{"name": "Inv A", "chargePct": 61}, {"name": "Inv B", "chargePct": 58}], "since": 1763997000}, "Batteries even", "Charged to 61% and 58%. Uneven for 50 min.", "18:00", ["Prince Home", "Batteries even. Charged to 61% and 58%. Uneven for 50 min."]],
  // SOLAR-937: the inverter as Equipment names it; a one-inverter plant's string alert names none
  ["string_dead", {"since": 1764000000, "string": "String 3", "inverter": "Inverter 2"}, "Panels stopped", "String 3 on Inverter 2 stopped.", "18:00", ["Prince Home", "Panels stopped. String 3 on Inverter 2 stopped."]],
  ["string_dead", {"since": 1764000000, "string": "String 3"}, "Panels stopped", "String 3 stopped.", "18:00", ["Prince Home", "Panels stopped. String 3 stopped."]],
  ["string_dead", {"since": 1764000000, "string": "String 3", "inverter": "2504193036"}, "Panels stopped", "String 3 on Inverter 2504193036 stopped.", "18:00", ["Prince Home", "Panels stopped. String 3 on Inverter 2504193036 stopped."]],
  ["string_dead", {"since": 1764000000, "string": "String 3", "inverter": ""}, "Panels stopped", "String 3 stopped.", "18:00", ["Prince Home", "Panels stopped. String 3 stopped."]],
  ["string_back", {"at": 1764000000, "since": 1763992200, "string": "Strings 1 and 2", "inverter": "Garage"}, "Panels back", "Strings 1 and 2 on Garage back after 2h 10m.", "18:00", ["Prince Home", "Panels back. Strings 1 and 2 on Garage back after 2h 10m."]],
  ["string_back", {"at": 1764000000, "since": 1763992200, "string": "Strings 1 and 2", "inverter": "Inverter 2512082438"}, "Panels back", "Strings 1 and 2 on Inverter 2512082438 back after 2h 10m.", "18:00", ["Prince Home", "Panels back. Strings 1 and 2 on Inverter 2512082438 back after 2h 10m."]],
  ["logger_stale", {"since": 1764000000}, "No readings", null, "18:00", ["Prince Home", "No readings"]],
  ["logger_stale", {"since": 1764000000, "inverter": "Inverter 2"}, "Inverter quiet", "Inverter 2 stopped sending.", "18:00", ["Prince Home", "Inverter quiet. Inverter 2 stopped sending."]],
  ["logger_stale", {"since": 1764000000, "inverter": "2504193036"}, "Inverter quiet", "Inverter 2504193036 stopped sending.", "18:00", ["Prince Home", "Inverter quiet. Inverter 2504193036 stopped sending."]],
  ["logger_back", {"at": 1764000000, "since": 1763993580, "inverter": "2504193036"}, "Inverter back", "Inverter 2504193036 sending again after 1h 47m.", "18:00", ["Prince Home", "Inverter back. Inverter 2504193036 sending again after 1h 47m."]],
  ["brand_down", {"brandName": "Deye", "since": 1764000000}, "Deye down", null, "18:00", ["Deye", "Deye down"]],
  ["brand_back", {"brandName": "Deye", "at": 1764000000, "since": 1763998500}, "Deye back", "Down for 25 min.", "18:00", ["Deye", "Deye back. Down for 25 min."]],
  ["needs_relink", {"brandName": "Deye", "since": 1764000000, "plants": ["Home"]}, "Deye disconnected", "Reconnect in Settings.", "18:00", ["Deye", "Deye disconnected. Reconnect in Settings."]],
  ["needs_relink", {"brandName": "Deye", "since": 1764000000, "plants": ["Home", "Gran", "Shop"]}, "Deye disconnected", "Covers Home, Gran and Shop. Reconnect in Settings.", "18:00", ["Deye", "Deye disconnected. Covers Home, Gran and Shop. Reconnect in Settings."]],
  ["relinked", {"brandName": "Deye", "at": 1764000000, "since": 1763992800, "plants": ["Home", "Gran"]}, "Deye reconnected", "Home and Gran were disconnected for 2h.", "18:00", ["Deye", "Deye reconnected. Home and Gran were disconnected for 2h."]],
  // SOLAR-944: from a day, days and hours
  ["relinked", {"brandName": "Deye", "at": 1764000000, "since": 1764000000 - 33233 * 60}, "Deye reconnected", "Disconnected for 23d 2h.", "18:00", ["Deye", "Deye reconnected. Disconnected for 23d 2h."]],
  ["grid_back", {"at": 1764000000, "since": 1764000000 - 2880 * 60}, "Grid back", "Off for 2d.", "18:00", ["Prince Home", "Grid back. Off for 2d."]],
  ["grid_back", {"at": 1764000000, "since": 1764000000 - 1439 * 60}, "Grid back", "Off for 23h 59m.", "18:00", ["Prince Home", "Grid back. Off for 23h 59m."]],
  ["grid_back", {"at": 1764000000, "since": 1764000000 - 1440 * 60}, "Grid back", "Off for 24h.", "18:00", ["Prince Home", "Grid back. Off for 24h."]],
  // 1A (SOLAR-682): sent once a plant reads again, naming it when the login has more than one
  ["relinked", {"brandName": "Deye", "at": 1764000000, "since": 1763992800, "plants": ["Home"], "plant": "Home"}, "Deye reconnected", "Readings are back.", "18:00", ["Deye", "Deye reconnected. Readings are back."]],
  ["relinked", {"brandName": "Deye", "at": 1764000000, "since": 1763992800, "plants": ["Home", "Gran"], "plant": "Gran"}, "Deye reconnected", "Readings from Gran are back.", "18:00", ["Deye", "Deye reconnected. Readings from Gran are back."]],
  // 3A (SOLAR-682): the shared plant's pop-up
  ["share_down", {"since": 1764000000, "plants": ["Home"]}, "No readings", null, "18:00", ["Prince Home", "No readings"]],
  ["share_back", {"at": 1764000000, "since": 1763993580, "plants": ["Home"]}, "Readings back", "Nothing came in for 1h 47m.", "18:00", ["Prince Home", "Readings back. Nothing came in for 1h 47m."]],
];

Deno.test("alert list and pop-up: the words SQL wrote, per kind", () => {
  for (const [kind, data, title, body, time, push] of ROWS) {
    const t = alertLine({ kind, data, created: CREATED, tz: TZ })!;
    assertEquals([t.title, t.body, t.time, t.day], [title, body, time, "2025-11-24"], kind);
    assertEquals(alertPush(kind, t, "Prince Home", 1, "Deye"), { title, body }, kind);
    assertEquals(alertPush(kind, t, "Prince Home", 2, "Deye"), { title: push[0], body: push[1] }, kind);
  }
  // every alert kind is covered
  assertEquals(new Set(ROWS.map((r) => r[0])).size, 17);
});

// SOLAR-731: the brand is the row's (data.brandName); a row without one reads "Inverter cloud"
Deno.test("alert list and email: the brand's name, never a fixed one", () => {
  assertEquals(alertLine({ kind: "brand_down", data: { since: CREATED }, created: CREATED, tz: TZ })!.title, "Inverter cloud down");
  assertEquals(alertLine({ kind: "brand_down", data: { since: CREATED, brandName: "Test plants" }, created: CREATED, tz: TZ })!.title, "Test plants down");
  const words = JSON.stringify([alertMail({ kind: "logger_stale", since: "08:15" }, "Home", "Deye"),
    alertMail({ kind: "plant_off_login", plants: ["Home"] }, "", "Deye"), alertMail({ kind: "share_down", plants: ["Home"] }, "", "Deye")]);
  assertEquals([/sunsynk/i.test(words), (words.match(/Deye/g) ?? []).length], [false, 6]);
});

Deno.test("alert list: a time over 12 hours before the row reads as the row's time", () => {
  const t = alertLine({ kind: "logger_stale", data: { since: CREATED - 50000 }, created: CREATED, tz: TZ })!;
  assertEquals([t.at, t.time, t.title], [CREATED, "18:01", "No readings"]);
});

Deno.test("alert list: a missing fact leaves the line out, as SQL did", () => {
  assertEquals(alertLine({ kind: "batt_hot", data: { at: CREATED }, created: CREATED, tz: TZ })!.body, null);
  assertEquals(alertPush("batt_hot", alertLine({ kind: "batt_hot", data: { at: CREATED }, created: CREATED, tz: TZ })!, null, 3, "Deye"),
    { title: "Your plant", body: "Battery hot" });
  assertEquals(alertLine({ kind: "welcome", data: {}, created: CREATED, tz: TZ }), null);
});

Deno.test("alert email: subjects and switch line, per kind", () => {
  const p = "Prince Home";
  const cases: [Parameters<typeof alertMail>[0], string, string | null][] = [
    [{ kind: "grid_down", at: "14:32" }, "Grid down at Prince Home", "grid"],
    [{ kind: "grid_back", since: "14:32", at: "16:05", lasted: "1h 33m" }, "Grid back at Prince Home", "grid"],
    [{ kind: "batt_hot", at: "13:20", tempC: 47, limitC: 45 }, "Battery hot at Prince Home", "battery"],
    [{ kind: "bank_drift", banks: [{ name: "A", chargePct: 70 }, { name: "B", chargePct: 50 }] }, "Battery levels differ at Prince Home", "battery"],
    [{ kind: "battery_low", at: "18:42", chargePct: 28, levelPct: 30, reservePct: 20, left: "1h 40m" }, "Low battery at Prince Home", "low battery"],
    [{ kind: "string_dead", string: "String 3", inverter: "Inverter 1", since: "11:40" }, "Some panels stopped producing at Prince Home", "panel"],
    [{ kind: "string_back", string: "String 3", inverter: "Inverter 1", since: "11:40", at: "12:00", lasted: "20 min" }, "Panels producing again at Prince Home", "panel"],
    [{ kind: "logger_stale", since: "08:15" }, "No readings from Prince Home", "reading"],
    [{ kind: "logger_back", since: "08:15", at: "09:00", lasted: "45 min", inverter: "Inverter 9" }, "Readings back from Inverter 9", "reading"],
    [{ kind: "brand_down", since: "09:10" }, "Deye is down", "Deye"],
    [{ kind: "brand_back", since: "09:10", at: "10:00", lasted: "50 min" }, "Deye is back", "Deye"],
    [{ kind: "needs_relink", plants: ["A", "B", "C", "D"] }, "Deye disconnected: A, B, C and 1 more", null],
    [{ kind: "relinked", plants: ["A"], at: "09:00", lasted: "2h" }, "Deye reconnected for A", null],
  ];
  for (const [e, subject, what] of cases) {
    const m = alertMail(e, p, "Deye");
    assertEquals([m.subject, m.footer], [subject, what && `You get ${what} alerts for Prince Home. Turn them off in notification settings.`], e.kind);
  }
});

// the bold marks (text.ts b()) as ** for reading
const bold = (s: string) => s.replace(/\u0001|\u0002/g, "**");

// SOLAR-975: names are as typed: a ** in one is not bold, and plurals agree
Deno.test("alert email: a name's ** stays as typed; several plants read as plural", () => {
  const html = plantEvent("Home", 1, "Deye", { kind: "string_dead", string: "String 3", inverter: "Inv**1", since: "11:40" }).html;
  assertEquals(html.includes("String 3 on Inv**1 has made no power since <b>11:40</b> today."), true);
  const lead = (e: Parameters<typeof alertMail>[0]) => (alertMail(e, "", "Deye").parts[0] as { lead: string }).lead;
  assertEquals(lead({ kind: "share_removed", plants: [] }).startsWith("Your plant is no longer shared"), true);
  assertEquals(lead({ kind: "share_removed", plants: ["Home", "Cabin"] }),
    "Home and Cabin are no longer shared with admin@princesolarhub.co.za in Deye, so we stopped reading them. Your history is safe.");
  assertEquals(lead({ kind: "plant_off_login", plants: ["Home", "Cabin"] }), "We can't find Home and Cabin on your Deye login. Their history stays, but no new readings come in.");
});

// SOLAR-975 (Sol): an outage across midnight names the day it started
Deno.test("alert email: a back email across midnight names both days", () => {
  const lead = (sinceDay?: string, on = "today") => bold((alertMail({ kind: "grid_back", since: "23:50", sinceDay, at: "00:10", lasted: "20 min" }, "Home", "Deye", on).parts[0] as { lead: string }).lead);
  assertEquals([lead("Sat 13 Dec"), lead("today"), lead(undefined)],
    ["The grid was off for **20 min** (23:50 Sat 13 Dec to 00:10 today).", "The grid was off for **20 min** (23:50 to 00:10 today).",
     "The grid was off for **20 min** (23:50 to 00:10 today)."]);
  const html = plantEvent("Home", 1, "Deye", { kind: "string_dead", string: "String 3", inverter: "A\u0001B", since: "11:40" });
  assertEquals([html.html.includes("\u0001"), html.text.includes("\u0001")], [false, false]);
});

Deno.test("reconnected email: names the login, and the plant reading again when there are more (1A)", () => {
  const lead = (e: Parameters<typeof alertMail>[0]) => bold((alertMail(e, "", "Deye").parts[0] as { lead: string }).lead);
  const gap = "We'll add back missed readings where we can.";
  assertEquals(lead({ kind: "relinked", plants: ["A"], since: "07:00", at: "09:00", lasted: "2h", login: "me@x.co", plant: "A" }),
    `No readings came in from A on me@x.co for **2h** (07:00 to 09:00 today). ${gap}`);
  assertEquals(lead({ kind: "relinked", plants: ["A", "B"], since: "07:00", at: "09:00", lasted: "2h", login: "me@x.co", plant: "B" }),
    `No readings came in from A and B on me@x.co for **2h** (07:00 to 09:00 today). B is reading again. ${gap}`);
  // the login's only plant changed during the outage: the one reading again is named
  assertEquals(lead({ kind: "relinked", plants: ["A"], since: "07:00", at: "09:00", lasted: "2h", login: "me@x.co", plant: "C" }),
    `No readings came in from A on me@x.co for **2h** (07:00 to 09:00 today). C is reading again. ${gap}`);
});

// SOLAR-937, SOLAR-975: a string alert names its inverter as the email gets it; a one-inverter plant's none
Deno.test("alert email: string alerts name the inverter", () => {
  const lead = (inverter?: string, string = "String 3") => bold((alertMail({ kind: "string_dead", string, inverter, since: "11:40" }, "Home", "Deye")
    .parts[0] as { lead: string }).lead);
  assertEquals([lead("Inverter 2 (2508290476)"), lead("Garage"), lead(undefined)],
    ["String 3 on Inverter 2 (2508290476) has made no power since **11:40** today.", "String 3 on Garage has made no power since **11:40** today.",
     "String 3 has made no power since **11:40** today."]);
  assertEquals(lead(undefined, "Strings 1 and 2"), "Strings 1 and 2 have made no power since **11:40** today.");
});
