// SOLAR-1007: PostgREST caps set-returning RPC responses at max_rows (1,000 by default).
// Verifies postgrest.rpc paginates poll_jobs_v2, inverters_cached_many, sync_logins, temps_due
// and sync_logins_due cleanly below, at and above the cap (999, 1,000, 1,001, 1,200, 2,500),
// with zero missed or doubled rows, single-request behavior below the cap, mid-page 502 retry,
// and chunking of large p_accounts lists on inverters_cached_many.
// npm run test:deno -- _shared/db_pagination_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import type { Db } from "./db.ts";

function startMockPostgrest(opts: {
  maxRows: number;
  pollJobs: any[];
  syncLogins: any[];
  invertersByAccount: Map<string, any[]>;
  failOnceOnOffset?: number;
  beforePage2?: () => void;
}) {
  const calls: { fn: string; offset: number; limit: number; body: any; status: number; contentRange?: string }[] = [];
  let failedOnce = false;
  let inserted = false;

  const server = Deno.serve({ hostname: "127.0.0.1", port: 0, onListen: () => {} }, async (req) => {
    const url = new URL(req.url);
    const fn = url.pathname.replace(/^.*\/rpc\//, "");
    const body = await req.json().catch(() => ({}));
    // supabase-js .range() sends offset and limit in the URL, including for POST RPCs.
    if (!url.searchParams.has("offset") || !url.searchParams.has("limit") || !req.headers.get("prefer")?.includes("count=exact")) {
      return new Response("Expected offset, limit and count=exact", { status: 400 });
    }
    const from = Number(url.searchParams.get("offset"));
    const limit = Number(url.searchParams.get("limit"));
    if (from > 0 && !inserted && opts.beforePage2) {
      opts.beforePage2();
      inserted = true;
    }
    if (from === opts.failOnceOnOffset && !failedOnce) {
      failedOnce = true;
      calls.push({ fn, offset: from, limit, body, status: 502 });
      return new Response(JSON.stringify({ message: "Bad Gateway" }), { status: 502, headers: { "content-type": "application/json" } });
    }

    let full: any[] = [];
    if (fn === "poll_jobs_v2") full = opts.pollJobs;
    else if (fn === "sync_logins" || fn === "sync_logins_due") full = opts.syncLogins;
    else if (fn === "temps_due") full = [...opts.invertersByAccount.values()].flat();
    else if (fn === "inverters_cached_many") {
      const accts: string[] = Array.isArray(body.p_accounts) ? body.p_accounts : [];
      for (const a of accts) full.push(...(opts.invertersByAccount.get(a) ?? []));
    }

    const slice = full.slice(from, from + Math.min(limit, opts.maxRows));
    const endIdx = slice.length ? from + slice.length - 1 : from;
    const contentRange = slice.length ? `${from}-${endIdx}/${full.length}` : `*/${full.length}`;
    calls.push({ fn, offset: from, limit, body, status: 200, contentRange });
    return new Response(JSON.stringify(slice), {
      status: 200,
      headers: { "content-type": "application/json", "content-range": contentRange },
    });
  });

  return { server, calls };
}

for (const n of [999, 1000, 1001, 1200, 2500]) {
  Deno.test({
    name: `SOLAR-1007 pagination returns every row exactly once at ${n} rows (max_rows=1000)`,
    sanitizeOps: false,
    sanitizeResources: false,
    fn: async () => {
      const pollJobs = Array.from({ length: n }, (_, i) => ({ plant_id: i + 1, account_id: `a-${i + 1}` }));
      const syncLogins = Array.from({ length: n }, (_, i) => ({ id: `00000000-0000-4000-8000-${String(i + 1).padStart(12, "0")}` }));
      const invMap = new Map<string, any[]>();
      const acctIds: string[] = [];
      for (let i = 0; i < n; i++) {
        const aid = `00000000-0000-4000-8000-${String(i + 1).padStart(12, "0")}`;
        acctIds.push(aid);
        invMap.set(aid, [{ account_id: aid, sn: `SN${i + 1}A`, plant_id: i + 1 }]);
      }
      const { server, calls } = startMockPostgrest({ maxRows: 1000, pollJobs, syncLogins, invertersByAccount: invMap });
      try {
        Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
        const { postgrest }: { postgrest: Db } = await import(`./db.ts?cap_${n}`);

        const pages = Array.from({ length: Math.ceil(n / 1000) }, (_, i) => [i * 1000, 1000]);
        const inverters = [...invMap.values()].flat();
        for (const [fn, args, expected] of [
          ["poll_jobs_v2", { p_shard: 0, p_shards: 1, p_account: null }, pollJobs],
          ["sync_logins", {}, syncLogins],
          ["sync_logins_due", { p_ts: 123 }, syncLogins],
          ["temps_due", { p_ts: 123 }, inverters],
        ] as const) {
          const rows = await postgrest.rpc<any[]>(fn, args);
          assertEquals(rows, expected, fn);
          assertEquals(calls.filter((c) => c.fn === fn).map((c) => [c.offset, c.limit]), pages, fn);
        }

        // One large account must page independently of the 200-account chunking below.
        const single = "00000000-0000-4000-8000-000000000000";
        const fleet = inverters.map((row) => ({ ...row, account_id: single }));
        invMap.set(single, fleet);
        const singleRows = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: [single] });
        assertEquals(singleRows, fleet);
        assertEquals(calls.filter((c) => c.fn === "inverters_cached_many").map((c) => [c.offset, c.limit]), pages);

        const start = calls.length;
        const invs = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: acctIds });
        assertEquals(invs, inverters);
        const chunks = calls.slice(start);
        assertEquals(chunks.length, Math.ceil(n / 200));
        chunks.forEach((c, i) => {
          assertEquals(c.body.p_accounts, acctIds.slice(i * 200, (i + 1) * 200));
          assertEquals([c.offset, c.limit], [0, 1000]);
        });
      } finally {
        await server.shutdown();
      }
    },
  });
}

Deno.test({
  name: "SOLAR-1007 pagination handles smaller max_rows (250), mid-page 502 retry, boundary dedupe, and single-account >1000 inverters",
  sanitizeOps: false,
  sanitizeResources: false,
  fn: async () => {
    const pollJobs = Array.from({ length: 1005 }, (_, i) => ({ plant_id: i + 1, account_id: `a-${i + 1}` }));
    const bigAcct = "00000000-0000-4000-8000-000000000001";
    const invMap = new Map<string, any[]>([
      [bigAcct, Array.from({ length: 1205 }, (_, i) => ({ account_id: bigAcct, sn: `BIG-${i + 1}`, plant_id: 1 }))],
    ]);
    const { server, calls } = startMockPostgrest({
      maxRows: 250,
      pollJobs,
      syncLogins: [],
      invertersByAccount: invMap,
      failOnceOnOffset: 250,
      beforePage2: () => {
        // Insert once ahead of the cursor. Page 2 repeats ID 250, then continues at 251.
        pollJobs.unshift({ plant_id: 0, account_id: "a-0" });
      },
    });
    try {
      Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
      const { postgrest }: { postgrest: Db } = await import(`./db.ts?cap_edge_cases`);

      const jobs = await postgrest.rpc<any[]>("poll_jobs_v2", { p_shard: 0, p_shards: 1, p_account: null });
      assertEquals(jobs.map((r) => r.plant_id), Array.from({ length: 1005 }, (_, i) => i + 1));
      assertEquals(calls.map((c) => [c.offset, c.limit, c.status, c.contentRange]), [
        [0, 1000, 200, "0-249/1005"],
        [250, 1000, 502, undefined],
        [250, 1000, 200, "250-499/1006"],
        [500, 1000, 200, "500-749/1006"],
        [750, 1000, 200, "750-999/1006"],
        [1000, 1000, 200, "1000-1005/1006"],
      ]);
      assertEquals(calls[2].fn, calls[1].fn);
      assertEquals(calls[2].body, calls[1].body);

      const invs = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: [bigAcct] });
      assertEquals(invs, invMap.get(bigAcct));
      const pages = calls.filter((c) => c.fn === "inverters_cached_many");
      assertEquals(pages.map((c) => c.offset), [0, 250, 500, 750, 1000]);
    } finally {
      await server.shutdown();
    }
  },
});
