// SOLAR-778: SunSynk can leave a plant's inverter off the login-wide list while the plant's own
// list has it. The reader asks the plant's own list, says when a read plant has none, and asks
// again only on the login's list minute, not every minute.
// deno test -A --node-modules-dir=none _shared/plant_inverters_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import { useDb } from "./db.ts";
import { readAccount } from "./poller.ts";
import { withOwnLists } from "./plants.ts";
import { type Account, type InverterInfo, vendorPlantId } from "./brands/index.ts";
import { isListMinute } from "../poll/minutes.mts";

useDb({ rpc: async () => [], configuredPlants: async () => [], clearBookmarks: async () => {} } as any);

const LOGIN = "11111111-2222-3333-4444-555555555555";
const acc = { id: LOGIN, user_id: "u1", username: "owner@example.test", brand: "sunsynk", access_token: "at",
  access_expires_at: Date.now() + 3_600_000 } as Account;
const jobs = [{ plantId: 47, account: acc, timezone: "Africa/Johannesburg", version: 1, battPositiveMeans: null, hasGrid: true }] as any;
const minute = (list: boolean) => {
  for (let ts = Math.floor(Date.now() / 60000) * 60; ; ts += 60) if (isListMinute(LOGIN, ts) === list) return ts;
};

Deno.test("a plant missing from the login's list gets its own list", async () => {
  const asked: string[] = [];
  const own = async (v: string): Promise<InverterInfo[]> => { asked.push(v); return v === "354593" ? [{ sn: "S1", alias: "S1" }] : []; };
  const other: InverterInfo = { sn: "S9", alias: "S9", vendorPlantId: vendorPlantId("111"), plantId: 9 };
  const out = await withOwnLists(acc, [other], new Map([["354593", 47], ["111", 9]]), own);
  assertEquals(asked, ["354593"]);   // plant 9 has its inverter already: not asked
  assertEquals(out.map((i) => [i.sn, i.plantId]), [["S9", 9], ["S1", 47]]);
});

Deno.test("an inverter listed without a plant gets the plant that lists it", async () => {
  const bare: InverterInfo = { sn: "S1", alias: "S1" };
  const out = await withOwnLists(acc, [bare], new Map([["354593", 47]]), async () => [{ sn: "S1", alias: "S1" }]);
  assertEquals(out.map((i) => [i.sn, i.plantId]), [["S1", 47]]);
});

Deno.test("a failed own-list ask leaves the rest", async () => {
  const out = await withOwnLists(acc, [], new Map([["354593", 47]]), async () => { throw new Error("500"); });
  assertEquals(out, []);
});

Deno.test("no inverter found: asked at once, then again only on the list minute, and said in the result", async () => {
  let calls = 0;
  const liveList = async () => { calls++; return []; };
  const first = await readAccount(acc, jobs, minute(false), { cached: [], liveList });
  assertEquals([calls, first.result.listRefreshed, first.result.noInverters], [1, true, [47]]);
  const off = await readAccount(acc, jobs, minute(false), { cached: [], liveList });
  assertEquals([calls, off.result.listRefreshed, off.result.noInverters], [1, false, undefined]);
  const on = await readAccount(acc, jobs, minute(true), { cached: [], liveList });
  assertEquals([calls, on.result.listRefreshed, on.result.noInverters], [2, true, [47]]);
});
