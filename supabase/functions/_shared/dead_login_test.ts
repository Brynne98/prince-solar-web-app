// SOLAR-701: a login whose sign-in is refused is marked needs_reconnect within the minute, by the
// reader and by plant-jobs; it is never reported as "the brand sent no reading". A failed single
// call on a working login is still only a missing reading.
// deno test -A --node-modules-dir=none _shared/dead_login_test.ts
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { useDb } from "./db.ts";
import { accountFailed, emailOutcome, readAccount } from "./poller.ts";
import { type Account, RelinkNeeded } from "./brands/index.ts";
import { runSync } from "./sidejobs.ts";
import { runTemps, TEMP_EVERY_MIN, tempMinute } from "../history/temps.ts";
import { isSyncMinute } from "../poll/minutes.mts";

const marks: Record<string, unknown>[] = [];
useDb({
  rpc: async (fn: string, args: Record<string, unknown>) => {
    if (fn === "account_mark") marks.push(args);
    if (fn === "account_refresh_get") return "rt-old";
    if (fn === "temps_due") {
      const m = Math.floor(Number(args.p_ts) / 60) % TEMP_EVERY_MIN;
      return ["2303222237", "2303222273"]
        .filter((sn) => tempMinute(sn) === m)
        .map((sn) => ({ account_id: LOGIN, user_id: "u1", brand: "sunsynk", username: "owner@example.test", access_token: "at-old", access_expires_at: 1, plant_id: 495944, timezone: "Africa/Johannesburg", plant_version: 1, sn }));
    }
    if (fn === "sync_logins_due") {
      return isSyncMinute(LOGIN, Number(args.p_ts))
        ? [{ id: LOGIN, user_id: "u1", username: "owner@example.test", brand: "sunsynk", access_token: "at-old", access_expires_at: 1 }]
        : [];
    }
    return [];
  },
  configuredPlants: async () => [],
  clearBookmarks: async () => {},
} as any);

const LOGIN = "11111111-2222-3333-4444-555555555555";
const realFetch = globalThis.fetch;
// SunSynk answers the refresh normally and refuses it (no access_token in data); input may 404
function brand(inputStatus = 200, otherStatus = 200, inputTime: string | null = "2026-11-28 10:00:00") {
  globalThis.fetch = (async (u: string | URL | Request) => {
    const url = String(u);
    if (url.endsWith("/oauth/token")) return new Response(JSON.stringify({ code: 102, msg: "refresh token invalid", data: null }));
    if (url.includes("/realtime/input")) {
      return new Response(JSON.stringify({ code: 0, data: { pvIV: inputTime ? [{ time: inputTime }] : [] } }), { status: inputStatus });
    }
    return new Response(JSON.stringify({ code: 0, data: {} }), { status: otherStatus });
  }) as typeof fetch;
}
const acc = (expired: boolean): Account =>
  ({ id: LOGIN, user_id: "u1", username: "owner@example.test", brand: "sunsynk", access_token: "at-old",
     access_expires_at: expired ? 1 : Date.now() + 3_600_000 }) as Account;
const inv = { sn: "2303222237", plantId: 495944, status: 1, lastReading: null } as any;
const jobs = [{ plantId: 495944, account: acc(true), timezone: "Africa/Johannesburg", version: 1, battPositiveMeans: null, hasGrid: false }] as any;
const ts = Math.floor(Date.now() / 60000) * 60;

Deno.test({ name: "a refused refresh reaches the reader and marks the login needs_reconnect", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  brand();
  const a = acc(true);
  await assertRejects(() => readAccount(a, jobs, ts, { cached: [inv] }), RelinkNeeded);
  // what poll/index.ts does with it
  const r = await readAccount(a, jobs, ts, { cached: [inv] }).then((x) => x.result).catch((e) => accountFailed(a, jobs, e));
  assertEquals(marks.at(-1)?.p_status, "needs_reconnect");
  assertEquals(emailOutcome(r), null);   // not mailed as "the brand sent no reading"
  } finally { globalThis.fetch = realFetch; }
} });

Deno.test({ name: "the input answers, then another endpoint's 401 meets a refused refresh: still marked", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  brand(200, 401);
  const a = acc(false);
  const r = await readAccount(a, jobs, ts, { cached: [inv] }).then((x) => x.result).catch((e) => accountFailed(a, jobs, e));
  assertEquals(marks.at(-1)?.p_status, "needs_reconnect");
  assertEquals(emailOutcome(r), null);
  } finally { globalThis.fetch = realFetch; }
} });

Deno.test({ name: "one failed call on a working login is still only a missing reading", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  brand(404);
  const read = await readAccount(acc(false), jobs, ts, { cached: [inv] });
  assertEquals(read.row, null);
  assertEquals(read.result.noData, [inv.sn]);
  assertEquals(marks.length, 0);
  } finally { globalThis.fetch = realFetch; }
} });

// SOLAR-697: a logger gone quiet is the plant's news, not the login's or SunSynk's
Deno.test({ name: "every logger quiet but SunSynk answering: the login's minute is ok", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  brand(200, 200, null);
  const read = await readAccount(acc(false), jobs, ts, { cached: [inv] });
  assertEquals(read.row, null);
  assertEquals(read.result.noData, [inv.sn]);
  assertEquals(emailOutcome(read.result)?.outcome, "ok");
  } finally { globalThis.fetch = realFetch; }
} });

Deno.test({ name: "an error body in a 200 is no answer: still the brand's fault", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  globalThis.fetch = (async (u: string | URL | Request) =>
    String(u).endsWith("/oauth/token") ? new Response(JSON.stringify({ code: 102, data: null }))
      : new Response(JSON.stringify({ code: 102, msg: "system error", data: {} }))) as typeof fetch;
  const read = await readAccount(acc(false), jobs, ts, { cached: [inv] });
  assertEquals(emailOutcome(read.result)?.outcome, "vendor");
  } finally { globalThis.fetch = realFetch; }
} });

Deno.test({ name: "SunSynk failing every call: the minute is the brand's fault", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  brand(502, 502);
  const read = await readAccount(acc(false), jobs, ts, { cached: [inv] });
  assertEquals(read.row, null);
  assertEquals(emailOutcome(read.result)?.outcome, "vendor");
  } finally { globalThis.fetch = realFetch; }
} });

Deno.test({ name: "plant-jobs marks a login whose refresh is refused", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  brand();
  let t = ts;
  while (!isSyncMinute(LOGIN, t)) t += 60;
  const out = await runSync(t);
  assert(out.failed >= 1);
  assertEquals(marks.at(-1)?.p_account, LOGIN);
  assertEquals(marks.at(-1)?.p_status, "needs_reconnect");
  } finally { globalThis.fetch = realFetch; }
} });

Deno.test({ name: "history temps marks a refused login once, however many of its inverters were due", sanitizeOps: false, sanitizeResources: false, fn: async () => { try {
  marks.length = 0;
  brand();
  let t = ts;
  while (tempMinute("2303222237") !== Math.floor(t / 60) % TEMP_EVERY_MIN) t += 60;   // both serials share the minute
  const out = await runTemps(t);
  assertEquals(out.failed, 2);
  assertEquals(marks.length, 1);
  assertEquals(marks[0].p_status, "needs_reconnect");
  } finally { globalThis.fetch = realFetch; }
} });
