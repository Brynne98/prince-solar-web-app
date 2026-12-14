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
  failOnceOnCursor?: string;
  beforePage2?: () => void;
}) {
  const calls: { fn: string; after: string | null; limit: number; body: any; status: number; contentRange?: string }[] = [];
  let failedOnce = false;
  let changed = false;

  const server = Deno.serve({ hostname: "127.0.0.1", port: 0, onListen: () => {} }, async (req) => {
    const url = new URL(req.url);
    const fn = url.pathname.replace(/^.*\/rpc\//, "");
    const body = await req.json().catch(() => ({}));
    const params = url.searchParams;
    const composite = fn === "inverters_cached_many";
    const key = fn === "poll_jobs_v2" ? "plant_id" : fn === "temps_due" ? "sn" : "id";
    const order = composite ? "account_id.asc,sn.asc" : key + ".asc";
    if (params.get("order") !== order || params.has("offset") || !req.headers.get("prefer")?.includes("count=exact")) {
      return new Response("Expected key order and count=exact without offset", { status: 400 });
    }
    const limit = Number(params.get("limit"));
    const after = params.get(composite ? "or" : key);
    if (after && !changed && opts.beforePage2) {
      opts.beforePage2();
      changed = true;
    }
    if (after === opts.failOnceOnCursor && !failedOnce) {
      failedOnce = true;
      calls.push({ fn, after, limit, body, status: 502 });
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

    const first = composite ? "account_id" : key;
    const cmp = (a: string | number, b: string | number) => a < b ? -1 : a > b ? 1 : 0;
    full = [...full].sort((a, b) => cmp(a[first], b[first]) || cmp(a.sn, b.sn));
    if (after && composite) {
      const m = after.match(/^\(account_id\.gt\.([^,]+),and\(account_id\.eq\.\1,sn\.gt\.(.*)\)\)$/);
      if (!m) return new Response("Invalid account/serial cursor", { status: 400 });
      const sn = JSON.parse(m[2]);
      full = full.filter(r => r.account_id > m[1] || (r.account_id === m[1] && r.sn > sn));
    } else if (after) {
      if (!after.startsWith("gt.")) return new Response("Invalid cursor", { status: 400 });
      full = full.filter(r => r[key] > after.slice(3));
    }
    const slice = full.slice(0, Math.min(limit, opts.maxRows));
    const contentRange = slice.length ? `0-${slice.length - 1}/${full.length}` : "*/0";
    const status = slice.length < full.length ? 206 : 200;
    calls.push({ fn, after, limit, body, status, contentRange });
    return new Response(JSON.stringify(slice), {
      status,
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
        invMap.set(aid, [{ account_id: aid, sn: `SN${String(i + 1).padStart(5, "0")}A`, plant_id: i + 1 }]);
      }
      const { server, calls } = startMockPostgrest({ maxRows: 1000, pollJobs, syncLogins, invertersByAccount: invMap });
      try {
        Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
        const { postgrest }: { postgrest: Db } = await import(`./db.ts?cap_${n}`);

        const pages = Array.from({ length: Math.ceil(n / 1000) }, (_, i) => [i > 0, 1000]);
        const inverters = [...invMap.values()].flat();
        for (const [fn, args, expected] of [
          ["poll_jobs_v2", { p_shard: 0, p_shards: 1, p_account: null }, pollJobs],
          ["sync_logins", {}, syncLogins],
          ["sync_logins_due", { p_ts: 123 }, syncLogins],
          ["temps_due", { p_ts: 123 }, inverters],
        ] as const) {
          const rows = await postgrest.rpc<any[]>(fn, args);
          assertEquals(rows, expected, fn);
          assertEquals(calls.filter((c) => c.fn === fn).map((c) => [!!c.after, c.limit]), pages, fn);
        }

        // One large account must page independently of the 200-account chunking below.
        const single = "00000000-0000-4000-8000-000000000000";
        const fleet = inverters.map((row) => ({ ...row, account_id: single }));
        invMap.set(single, fleet);
        const singleRows = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: [single] });
        assertEquals(singleRows, fleet);
        assertEquals(calls.filter((c) => c.fn === "inverters_cached_many").map((c) => [!!c.after, c.limit]), pages);

        const start = calls.length;
        const invs = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: acctIds });
        assertEquals(invs, inverters);
        const chunks = calls.slice(start);
        assertEquals(chunks.length, Math.ceil(n / 200));
        chunks.forEach((c, i) => {
          assertEquals(c.body.p_accounts, acctIds.slice(i * 200, (i + 1) * 200));
          assertEquals([!!c.after, c.limit], [false, 1000]);
        });
      } finally {
        await server.shutdown();
      }
    },
  });
}

Deno.test({
  name: "SOLAR-1007 pagination handles smaller max_rows (250), mid-page 502 retry, insert before cursor, and single-account >1000 inverters",
  sanitizeOps: false,
  sanitizeResources: false,
  fn: async () => {
    const pollJobs = Array.from({ length: 1005 }, (_, i) => ({ plant_id: i + 1, account_id: `a-${i + 1}` }));
    const bigAcct = "00000000-0000-4000-8000-000000000001";
    const invMap = new Map<string, any[]>([
      [bigAcct, Array.from({ length: 1205 }, (_, i) => ({ account_id: bigAcct, sn: `BIG-${String(i + 1).padStart(5, "0")}`, plant_id: 1 }))],
    ]);
    const { server, calls } = startMockPostgrest({
      maxRows: 250,
      pollJobs,
      syncLogins: [],
      invertersByAccount: invMap,
      failOnceOnCursor: "gt.250",
      beforePage2: () => {
        // Insert once ahead of the cursor. The first key after 250 must still be 251.
        pollJobs.unshift({ plant_id: 0, account_id: "a-0" });
      },
    });
    try {
      Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
      const { postgrest }: { postgrest: Db } = await import(`./db.ts?cap_edge_cases`);

      const jobs = await postgrest.rpc<any[]>("poll_jobs_v2", { p_shard: 0, p_shards: 1, p_account: null });
      assertEquals(jobs.map((r) => r.plant_id), Array.from({ length: 1005 }, (_, i) => i + 1));
      assertEquals(calls.map((c) => [c.after, c.limit, c.status, c.contentRange]), [
        [null, 1000, 206, "0-249/1005"],
        ["gt.250", 1000, 502, undefined],
        ["gt.250", 1000, 206, "0-249/755"],
        ["gt.500", 1000, 206, "0-249/505"],
        ["gt.750", 1000, 206, "0-249/255"],
        ["gt.1000", 1000, 200, "0-4/5"],
      ]);
      assertEquals(calls[2].fn, calls[1].fn);
      assertEquals(calls[2].body, calls[1].body);

      const invs = await postgrest.rpc<any[]>("inverters_cached_many", { p_accounts: [bigAcct] });
      assertEquals(invs, invMap.get(bigAcct));
      const pages = calls.filter((c) => c.fn === "inverters_cached_many");
      assertEquals(pages.map((c) => c.contentRange), ["0-249/1205", "0-249/955", "0-249/705", "0-249/455", "0-204/205"]);
    } finally {
      await server.shutdown();
    }
  },
});

Deno.test("SOLAR-1007 deleting an earlier login cannot skip the next daily sync", async () => {
  const logins = Array.from({ length: 501 }, (_, i) => ({ id: String(i + 1).padStart(4, "0") }));
  const expected = [...logins];
  const { server } = startMockPostgrest({
    maxRows: 250, pollJobs: [], syncLogins: logins, invertersByAccount: new Map(),
    beforePage2: () => { logins.shift(); },
  });
  try {
    Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
    const { postgrest, db } = await import(`./db.ts?deleted`);
    const rows = await postgrest.rpc("sync_logins_due", { p_ts: 120 });
    await db.auth.stopAutoRefresh();
    assertEquals(rows, expected);
  } finally {
    await server.shutdown();
  }
});

Deno.test("SOLAR-1007 seek by account and serial across shared devices and mutable display order", async () => {
  const a = "00000000-0000-4000-8000-000000000001", b = "00000000-0000-4000-8000-000000000002";
  const first = { account_id: a, sn: "A", ord: 3 };
  const boundary = { account_id: a, sn: 'B),."😀', ord: 1 };
  const last = { account_id: a, sn: "C", ord: 2 };
  const shared = { account_id: b, sn: "A", ord: 1 };
  const account = [first, boundary, last];
  const { server, calls } = startMockPostgrest({
    maxRows: 2, pollJobs: [], syncLogins: [],
    invertersByAccount: new Map([[a, account], [b, [shared]]]),
    beforePage2: () => { account.shift(); },
  });
  try {
    Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
    const { postgrest, db } = await import(`./db.ts?shared`);
    const rows = await postgrest.rpc("inverters_cached_many", { p_accounts: [b, a, a] });
    await db.auth.stopAutoRefresh();
    assertEquals(calls.length, 2);
    assertEquals(rows, [boundary, last, first, shared]);
  } finally {
    await server.shutdown();
  }
});

for (const maxRows of [1000, 2]) {
  Deno.test(`SOLAR-1007 temperatures keep SQL priority before cutoff (cap ${maxRows})`, async () => {
    const a = "00000000-0000-4000-8000-000000000001", b = "00000000-0000-4000-8000-000000000002";
    // Serial order is the cursor, not the order in which the side-job pool must start work.
    const rows = [
      { account_id: a, ord: 1, sn: "Z" }, { account_id: a, ord: 2, sn: "C" },
      { account_id: a, ord: 2, sn: "D" }, { account_id: a, ord: 9999, sn: "B" },
      { account_id: b, ord: 1, sn: "A" },
    ];
    const { server, calls } = startMockPostgrest({
      maxRows, pollJobs: [], syncLogins: [],
      invertersByAccount: new Map([[a, rows.slice(0, 4)], [b, rows.slice(4)]]),
    });
    try {
      Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
      const { postgrest, db } = await import(`./db.ts?priority_${maxRows}`);
      const due = await postgrest.rpc("temps_due", { p_ts: 120 });
      await db.auth.stopAutoRefresh();
      assertEquals(calls.map(c => c.after), maxRows === 2 ? [null, "gt.B", "gt.D"] : [null]);
      assertEquals(due, rows);
    } finally {
      await server.shutdown();
    }
  });
}
