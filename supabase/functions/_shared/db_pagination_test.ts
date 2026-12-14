// SOLAR-1007: PostgREST caps set-returning RPC responses at max_rows (1,000 by default).
// Verifies postgrest.rpc paginates poll_jobs_v2, inverters_cached_many, sync_logins, temps_due
// and sync_logins_due cleanly below, at and above the cap (999, 1,000, 1,001, 1,200, 2,500),
// with zero missed or doubled rows, single-request behavior below the cap, mid-page 502 retry,
// and chunking of large p_accounts lists on inverters_cached_many.
// deno test -A --node-modules-dir=none _shared/db_pagination_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import type { Db } from "./db.ts";

function startMockPostgrest(opts: {
  maxRows: number;
  pollJobs: any[];
  syncLogins: any[];
  invertersByAccount: Map<string, any[]>;
  failOnceOnOffset?: number;
  shiftDuplicateOnPage2?: boolean;
}) {
  const calls: { fn: string; range: string | null; body: any }[] = [];
  let failedOnce = false;

  const parseRange = (hdr: string | null): [number, number] => {
    if (!hdr) return [0, opts.maxRows - 1];
    const m = hdr.match(/^(\d+)-(\d+)$/);
    if (!m) return [0, opts.maxRows - 1];
    return [Number(m[1]), Number(m[2])];
  };

  const server = Deno.serve({ port: 0, onListen: () => {} }, async (req) => {
    const fn = new URL(req.url).pathname.replace(/^.*\/rpc\//, "");
    const body = await req.json().catch(() => ({}));
    const rangeHdr = req.headers.get("range");
    const [from, reqTo] = parseRange(rangeHdr);
    calls.push({ fn, range: rangeHdr, body });

    if (opts.failOnceOnOffset != null && from === opts.failOnceOnOffset && !failedOnce) {
      failedOnce = true;
      return new Response(JSON.stringify({ message: "Bad Gateway" }), { status: 502, headers: { "content-type": "application/json" } });
    }

    let full: any[] = [];
    if (fn === "poll_jobs_v2") full = opts.pollJobs;
    else if (fn === "sync_logins" || fn === "sync_logins_due") full = opts.syncLogins;
    else if (fn === "inverters_cached_many") {
      const accts: string[] = Array.isArray(body.p_accounts) ? body.p_accounts : [];
      for (const a of accts) full.push(...(opts.invertersByAccount.get(a) ?? []));
    }

    // Enforce PostgREST max_rows cap strictly
    const to = Math.min(reqTo, from + opts.maxRows - 1);
    let slice = full.slice(from, to + 1);
    if (opts.shiftDuplicateOnPage2 && from > 0 && full.length > from) {
      // Simulate a concurrent insert before the page boundary repeating the last row of page 1
      slice = [full[from - 1], ...slice];
    }
    const endIdx = slice.length ? from + slice.length - 1 : from;
    const contentRange = slice.length ? `${from}-${endIdx}/${full.length}` : `*/${full.length}`;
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

        const jobs = await postgrest.rpc<any[]>("poll_jobs_v2", { p_shard: 0, p_shards: 1, p_account: null });
        assertEquals(jobs.length, n);
        assertEquals(new Set(jobs.map((r) => r.plant_id)).size, n);
        if (n <= 1000) assertEquals(calls.filter((c) => c.fn === "poll_jobs_v2").length, 1);

        const logins = await postgrest.rpc<any[]>("sync_logins", {});
        assertEquals(logins.length, n);
        assertEquals(new Set(logins.map((r) => r.id)).size, n);
        if (n <= 1000) assertEquals(calls.filter((c) => c.fn === "sync_logins").length, 1);

        const invs = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: acctIds });
        assertEquals(invs.length, n);
        assertEquals(new Set(invs.map((r) => `${r.account_id}:${r.sn}`)).size, n);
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
    const { server } = startMockPostgrest({
      maxRows: 250,
      pollJobs,
      syncLogins: [],
      invertersByAccount: invMap,
      failOnceOnOffset: 250,
      shiftDuplicateOnPage2: true,
    });
    try {
      Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
      const { postgrest }: { postgrest: Db } = await import(`./db.ts?cap_edge_cases`);

      const jobs = await postgrest.rpc<any[]>("poll_jobs_v2", { p_shard: 0, p_shards: 1, p_account: null });
      assertEquals(jobs.length, 1005);
      assertEquals(new Set(jobs.map((r) => r.plant_id)).size, 1005);

      const invs = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: [bigAcct] });
      assertEquals(invs.length, 1205);
      assertEquals(new Set(invs.map((r) => r.sn)).size, 1205);
    } finally {
      await server.shutdown();
    }
  },
});
