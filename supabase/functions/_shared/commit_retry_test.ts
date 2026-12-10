// SOLAR-771: a save that hits the statement timeout (57014) is tried once more and the minute is
// stored once; any other save error is not repeated. The save is a fake that keeps rows by
// inverter and minute, as poll_commit_v2 does (readings replaced per minute).
// deno test -A --node-modules-dir=none _shared/commit_retry_test.ts
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { useDb } from "./db.ts";
import { pollAccount } from "./poller.ts";
import { type Account, brandForUsername } from "./brands/index.ts";
import { MOCK_PLANT_OFFSET } from "./gate.ts";

const LOGIN = "00000000-0000-0000-0000-000000006005";
const PLANT = 6005 + MOCK_PLANT_OFFSET;
const acc: Account = { id: LOGIN, user_id: "u-flat", username: "flat@mock", brand: brandForUsername("flat@mock"),
  access_token: "at:flat@mock", access_expires_at: Date.now() + 3_600_000 } as Account;
const jobs = [{ plantId: PLANT, account: acc, timezone: "Africa/Johannesburg", version: 1, battPositiveMeans: null, hasGrid: true }] as any;

const stored = new Map<string, unknown>();
let saves = 0;
let failWith: { code: string; message: string } | null = null;
let failTimes = 1;
useDb({
  rpc: async (fn: string, a: any) => {
    if (fn === "inverters_cached") return [{ sn: "mock:F6005A", plant_id: PLANT, status: 1, upload_s: 60, last_reading: null }];
    if (fn === "poll_commit_v2") {
      saves++;
      // the first save fails whole, as a rolled-back transaction does: nothing kept
      if (failWith) { const e = failWith; if (--failTimes <= 0) failWith = null; throw Object.assign(new Error(`poll_commit_v2: ${e.message}`), { code: e.code }); }
      for (const r of a.p_readings) stored.set(`${r.sn}|${a.p_ts}`, r);
      return { readings: a.p_readings.length, strings: a.p_strings.length, plants: [PLANT], gaps: [] };
    }
    return null;
  },
  configuredPlants: async () => [],
} as any);

// the adapter's call timers outlive a case; they are not this test's to check
const test = (name: string, fn: () => Promise<void>) => Deno.test({ name, fn, sanitizeOps: false, sanitizeResources: false });
// the minute read is the one ahead, so a case never crosses out of it before the retry
const ts = Math.floor(Date.now() / 60000) * 60 + 60;

test("a statement timeout, then a good save: tried twice, the minute stored once", async () => {
  stored.clear(); saves = 0;
  failWith = { code: "57014", message: "canceling statement due to statement timeout" };
  const r = await pollAccount(acc, jobs, ts);
  assertEquals(saves, 2);
  assertEquals(r.error, undefined);
  assertEquals(r.readings, 1);
  // SOLAR-886: the brand reads end before the save answers
  assert(r.fetchMs! <= r.commitMs!);
  assertEquals([...stored.keys()], [`mock:F6005A|${ts}`]);
});

test("two statement timeouts: tried twice, then the error", async () => {
  stored.clear(); saves = 0; failTimes = 2;
  failWith = { code: "57014", message: "canceling statement due to statement timeout" };
  await assertRejects(() => pollAccount(acc, jobs, ts + 120), Error, "statement timeout");
  assertEquals(saves, 2);
  assertEquals(stored.size, 0);
  failTimes = 1;
});

test("a timeout after the minute read is over: not tried again", async () => {
  stored.clear(); saves = 0;
  failWith = { code: "57014", message: "canceling statement due to statement timeout" };
  await assertRejects(() => pollAccount(acc, jobs, ts - 120), Error, "statement timeout");
  assertEquals(saves, 1);
});

test("any other save error is not tried again", async () => {
  stored.clear(); saves = 0;
  failWith = { code: "23505", message: "duplicate key value" };
  await assertRejects(() => pollAccount(acc, jobs, ts + 60), Error, "duplicate key");
  assertEquals(saves, 1);
  assertEquals(stored.size, 0);
});
