// SOLAR-794 B: the SunSynk calls each inverter costs, counted on the fake SunSynk (mock-fetch.mts)
// for a plant of 1, 2 and 3 inverters: linking, a steady minute, an outage, a retry, a backfill day
// and a day of the plant-sync side job. Each count must stay at or under its budget, which is
// what the code spends today: a change that spends more fails here, by its number.
// deno test -A --node-modules-dir=none _shared/call_budget_test.ts
import { assert } from "jsr:@std/assert@1";
import { useDb } from "./db.ts";
import { readAccount } from "./poller.ts";
import { linkAccount, type PlantJob } from "./plants.ts";
import { runSync } from "./sidejobs.ts";
import { type Account, brandOf, brandForUsername, type InverterInfo } from "./brands/index.ts";
import { watchMock } from "./mock-fetch.mts";
import { ACCOUNTS, PLANTS } from "./mock-sunsynk.mjs";
import { MOCK_PLANT_OFFSET } from "./gate.ts";
import { isSyncMinute } from "../poll/minutes.mts";
import { PastCallWindow } from "./side_window.ts";

// a plant of three inverters, which the fake has none of
const P = PLANTS as Record<number, any>, A = ACCOUNTS as Record<string, any>;
P[7003] = { ...P[6004], name: "Three", inverters: ["A", "B", "C"].map((x) => ({ ...P[6004].inverters[0], sn: `T7003${x}`, alias: x, share: 1 / 3 })) };
A["three@mock"] = { plants: [7003] };
const SHAPES = [{ k: 1, login: "flat@mock", plant: 6005 }, { k: 2, login: "shared@mock", plant: 6004 }, { k: 3, login: "three@mock", plant: 7003 }];
const ours = (vendor: number) => vendor + MOCK_PLANT_OFFSET;
const loginId = (login: string) => `00000000-0000-0000-0000-${String(SHAPES.find((s) => s.login === login)!.plant).padStart(12, "0")}`;
const account = (login: string, fresh = true): Account => ({
  id: loginId(login), user_id: `u-${login}`, username: login, brand: brandForUsername(login),
  access_token: `at:${login}`, access_expires_at: fresh ? Date.now() + 3_600_000 : Date.now() - 1,
});
const shapeOf = (id: string) => SHAPES.find((s) => loginId(s.login) === id)!;

// the adapter's 15 s call timers outlive a case; they are not this test's to check
const test = (name: string, fn: () => Promise<void> | void) => Deno.test({ name, fn, sanitizeOps: false, sanitizeResources: false });

let configured = false;
useDb({
  rpc: async (fn: string, a: any) => {
    if (fn === "plants_of_login") { const s = shapeOf(a.p_login); return [{ vendor_id: String(ours(s.plant)), id: ours(s.plant) }]; }
    if (fn === "plants_list_seen") return { plants: a.p_plants.map((p: any) => ({ id: Number(p.vendor_id), vendor_id: p.vendor_id, name: p.name })) };
    if (fn === "chosen_plant_ids") return SHAPES.map((s) => ours(s.plant));
    if (fn === "sync_logins_due") return SHAPES.map((s) => ({ ...account(s.login), user_id: `u-${s.login}` })).filter((x) => isSyncMinute(x.id, Number(a.p_ts)));
    if (fn === "account_refresh_get") return `rt:${shapeOf(a.p_account).login}`;
    return null;
  },
  configuredPlants: async (ids: number[]) => (configured ? ids : []),
} as any);

// every request the fake answers, by login; `fail` answers a path with a status, or a whole reply, instead
let asked: { path: string; login: string }[] = [];
let fail: ((path: string, login: string) => number | Response | null) | null = null;
watchMock((path, login) => {
  asked.push({ path, login });
  const status = fail?.(path, login);
  if (status) fired++;
  if (status instanceof Response) return status;
  if (status) return new Response(JSON.stringify({ code: status, msg: "test" }), { status });
});
// a case that sets `fail` must see it answer at least once, or it measured nothing broken
let fired = 0;
async function count(work: () => Promise<unknown>, only?: string): Promise<number> {
  asked = [];
  fired = 0;
  const failing = fail != null;
  try { await work(); } finally { fail = null; }
  assert(!failing || fired > 0, "the case's failure never happened");
  return asked.filter((x) => !only || x.login === only).length;
}

const minuteNow = () => Math.floor(Date.now() / 60000) * 60;
const jobsOf = (s: typeof SHAPES[number], acc: Account): PlantJob[] =>
  [{ plantId: ours(s.plant), account: acc, timezone: "Africa/Johannesburg", version: 1, battPositiveMeans: null, hasGrid: true } as any];
// the inverters as the reader has them cached, after a read with `last` as their last row
const cachedOf = (s: typeof SHAPES[number], last: (sn: string) => Record<string, unknown>, extra: Partial<InverterInfo> = {}): InverterInfo[] =>
  P[s.plant].inverters.map((i: any) => ({ sn: `mock:${i.sn}`, alias: i.alias, plantId: ours(s.plant), status: 1, uploadS: 60, lastReading: last(`mock:${i.sn}`), ...extra }));
// the upload time the fake shows now for each inverter, as a fresh read would store it
async function deviceTimes(s: typeof SHAPES[number], acc: Account) {
  const out = new Map<string, string>();
  for (const inv of cachedOf(s, () => ({}))) {
    const f = await brandOf(acc.brand).readNow(inv, acc, minuteNow(), { sign: null, offGrid: false });
    out.set(inv.sn, (f.raw as any).input?.pvIV?.[0]?.time);
  }
  return out;
}

/** calls(k) <= base + per * k for a plant of k inverters: the budget a case may not pass */
type Budget = { base: number; per: number };
const seen: Record<string, number[]> = {};
async function within(name: string, b: Budget, run: (s: typeof SHAPES[number]) => Promise<number>) {
  seen[name] = [];
  for (const s of SHAPES) {
    const n = await run(s);
    seen[name].push(n);
    // nothing asked is a case that failed before its calls, not a cheap one
    assert(n > 0 || b.base + b.per === 0, `${name}, ${s.k} inverter(s): no calls at all`);
    assert(n <= b.base + b.per * s.k, `${name}, ${s.k} inverter(s): ${n} calls, budget ${b.base} + ${b.per} per inverter = ${b.base + b.per * s.k}`);
  }
}

test("link: sign-in, lists, plant detail and the first minute's read", async () => {
  await within("link", { base: 5, per: 5 }, async (s) => count(async () => {
    configured = false;
    await linkAccount(`u-${s.login}`, s.login, "pw", async () => loginId(s.login), brandForUsername(s.login));
    const acc = account(s.login);
    await readAccount(acc, jobsOf(s, acc), minuteNow(), { cached: [] });
  }));
});

test("steady minute: a new upload reads 4 parts, a repeat only the upload time, a 5-minute logger between uploads nothing", async () => {
  const ts = minuteNow();
  await within("steady, new upload", { base: 0, per: 4 }, async (s) => {
    const acc = account(s.login);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: ts })) }));
  });
  await within("steady, output due", { base: 0, per: 5 }, async (s) => {
    const acc = account(s.login);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: 0 })) }));
  });
  await within("steady, no new upload", { base: 0, per: 1 }, async (s) => {
    const acc = account(s.login);
    // the fake's upload time moves each minute: measured again if the minute turned in between
    for (let tries = 0; ; tries++) {
      const t = await deviceTimes(s, acc);
      const n = await count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, (sn) => ({ device_time: t.get(sn), output_fetched_ts: ts })) }));
      if (n <= s.k || tries) return n;
    }
  });
  await within("steady, 5-minute logger between uploads", { base: 0, per: 0 }, async (s) => {
    const acc = account(s.login);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: ts }), { uploadS: 300, carriedRun: 0 }) }));
  });
});

test("outage: grid off reads the far side too; SunSynk down or no upload time asks input only", async () => {
  const ts = minuteNow();
  await within("outage, grid off", { base: 0, per: 5 }, async (s) => {
    const acc = account(s.login);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: ts, grid_relay_status: "0" })) }));
  });
  // input failed after its one retry: no row this minute, so the other parts are not asked (SOLAR-790)
  await within("outage, SunSynk down", { base: 0, per: 2 }, async (s) => {
    const acc = account(s.login);
    fail = (_p, login) => (login === s.login ? 502 : null);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: ts })) }));
  });
  // input answers with no upload time (a logger gone quiet): no anchor, nothing else asked
  await within("outage, no upload time", { base: 0, per: 1 }, async (s) => {
    const acc = account(s.login);
    fail = (p, login) => (login === s.login && /\/realtime\/input$/.test(p)
      ? new Response(JSON.stringify({ code: 0, msg: "Success", data: { pvIV: [] } }), { status: 200 }) : null);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: ts })) }));
  });
});

test("retry: a 504 is asked once more; a stale token is renewed once per login", async () => {
  const ts = minuteNow();
  await within("retry, one 504 per inverter", { base: 0, per: 5 }, async (s) => {
    const acc = account(s.login);
    const failed = new Set<string>();
    fail = (p) => (/\/realtime\/input$/.test(p) && !failed.has(p) && failed.add(p) ? 504 : null);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: ts })) }));
  });
  await within("retry, token renewed", { base: 1, per: 4 }, async (s) => {
    const acc = account(s.login, false);
    return count(() => readAccount(acc, jobsOf(s, acc), ts, { cached: cachedOf(s, () => ({ device_time: "2000-01-01 00:00:00", output_fetched_ts: ts })) }));
  });
});

test("backfill: one past day per inverter, as history.cost reserves it (4), and with the strings fallback", async () => {
  const day = new Date(Date.now() - 2 * 86_400_000).toISOString().slice(0, 10);
  const days = (s: typeof SHAPES[number], acc: Account) => async () => {
    for (const inv of cachedOf(s, () => ({}))) await brandOf(acc.brand).history.inverterDay(acc, inv.sn, day, true);
  };
  await within("backfill day", { base: 0, per: 4 }, async (s) => count(days(s, account(s.login))));
  await within("backfill day, PV series refused", { base: 0, per: 7 }, async (s) => {
    fail = (p) => (/\/output\/day$/.test(p) ? 502 : null);
    return count(days(s, account(s.login)));
  });
});

test("plant-sync side job: a day costs each login its inverter list and its plant list once", async () => {
  configured = true;
  const day = Math.floor(Date.now() / 86_400_000) * 86_400;
  const per: Record<string, number> = {};
  asked = [];
  for (let m = 0; m < 1440; m++) {
    const r = await runSync(day + m * 60);
    assert(r.failed === 0, `plant-sync minute ${m}: ${r.failed} login(s) failed`);
  }
  const kinds: Record<string, Set<string>> = {};
  for (const x of asked) {
    per[x.login] = (per[x.login] ?? 0) + 1;
    (kinds[x.login] ??= new Set()).add(x.path.replace(/\?.*$/, ""));
  }
  seen["plant-sync, a day"] = SHAPES.map((s) => per[s.login] ?? 0);
  for (const s of SHAPES) {
    const minutes = Array.from({ length: 1440 }, (_, m) => day + m * 60).filter((ts) => isSyncMinute(loginId(s.login), ts)).length;
    assert(minutes === 1, `plant-sync, ${s.k} inverter(s): ${minutes} sync minutes a day`);
    // a sync that drops a login makes no calls for it; the inverter list and the plant list, one call each
    assert(per[s.login] === 2 && kinds[s.login]?.size === 2, `plant-sync, ${s.k} inverter(s): ${per[s.login] ?? 0} calls a day to ${[...kinds[s.login] ?? []].join(", ")}, budget one inverter list and one plant list`);
  }
});

test("side-job window: a call after it starts nothing, on the web host, the official API or a token renewal", async () => {
  for (const s of SHAPES) {
    const sn = cachedOf(s, () => ({}))[0].sn;
    for (const [how, fresh, web] of [["web host", true, true], ["official", true, false], ["renewal", false, false]] as const) {
      const acc = { ...account(s.login, fresh), callUntil: Date.now() - 1 };
      let cut = false;
      const n = await count(() => brandOf(acc.brand).history.inverterDay(acc, sn, "2026-12-01", web)
        // the cut is the first call's own: the web host's, not the official fallback's after it
        .catch((e) => { cut = e instanceof PastCallWindow && /^web:/.test(e.message) === web; }));
      assert(cut && n === 0, `${s.k} inverter(s), ${how}: ${n} calls after the window, refused ${cut}`);
    }
  }
});

test("the table", () => {
  console.log(`calls by case     1 inv  2 inv  3 inv\n${Object.entries(seen).map(([k, v]) => `${k.padEnd(42)} ${v.map((n) => String(n).padStart(5)).join("  ")}`).join("\n")}`);
});
