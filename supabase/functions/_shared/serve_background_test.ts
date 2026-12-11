// SOLAR-690: a cron call (x-run-background) is answered at once and its work runs on; a plain call
// still waits for its answer.
// deno test -A --node-modules-dir=none _shared/serve_background_test.ts
import { assert, assertEquals } from "jsr:@std/assert@1";
import { serve } from "./errors.ts";

// the key the run already has (npm run test:deno sets one for every file), else one for this file
const KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "test-service-key";
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", KEY);
const fromServer = { "x-run-background": "1", Authorization: `Bearer ${KEY}` };

Deno.test({ name: "a cron call is answered within 1 s while its 3 s of work runs on and ends", sanitizeOps: false, sanitizeResources: false, fn: async () => {
  let done = false, body = "";
  const server = serve("bg_test", async (req) => {
    body = await req.text();
    await new Promise((r) => setTimeout(r, 3000));
    done = true;
    return new Response("{}");
  }) as Deno.HttpServer<Deno.NetAddr>;
  const url = `http://127.0.0.1:${server.addr.port}/`;
  try {
    const t0 = Date.now();
    const r = await fetch(url, { method: "POST", headers: fromServer, body: '{"task":"queue"}' });
    const ms = Date.now() - t0;
    assertEquals(r.status, 202);
    await r.body?.cancel();
    assert(ms < 1000, `answered in ${ms} ms`);
    assert(!done, "answered before the work ended");
    await new Promise((r) => setTimeout(r, 3500));
    assert(done, "the work ran on to its end");
    assertEquals(body, '{"task":"queue"}');   // the body still read after the answer

    const t1 = Date.now();
    const p = await fetch(url, { method: "POST", body: "{}" });
    await p.body?.cancel();
    assert(Date.now() - t1 >= 2900, "a plain call waits for the work");
    assertEquals(p.status, 200);

    // the header from anyone but the server is ignored: the call waits as a plain one
    const t2 = Date.now();
    const o = await fetch(url, { method: "POST", headers: { "x-run-background": "1", Authorization: "Bearer someone" }, body: "{}" });
    await o.body?.cancel();
    assertEquals(o.status, 200);
    assert(Date.now() - t2 >= 2900, "an outside caller cannot make it a background run");

    // a GET from the server, flagged, is answered too (no body to copy)
    const g = await fetch(url, { headers: fromServer });
    await g.body?.cancel();
    assertEquals(g.status, 202);

    // JOBS_OFF=1 (a restore under way): refused before any work; a plain call still works
    Deno.env.set("JOBS_OFF", "1");
    body = "";
    const off = await fetch(url, { method: "POST", headers: fromServer, body: '{"task":"queue"}' });
    await off.body?.cancel();
    // a call with another of the server's keys too (production's cron sends an sb_secret_ key)
    const off2 = await fetch(url, { method: "POST", headers: { "x-run-background": "1", Authorization: "Bearer sb_secret_other" }, body: "{}" });
    await off2.body?.cancel();
    assertEquals(off2.status, 503);
    Deno.env.delete("JOBS_OFF");
    assertEquals([off.status, body], [503, ""]);
  } finally {
    await server.shutdown();
  }
} });

Deno.test({ name: "a background run marks its start (function, task, shard) and its end with its status (SOLAR-794)", sanitizeOps: false, sanitizeResources: false, fn: async () => {
  const db = Deno.env.get("SUPABASE_URL") ?? "http://127.0.0.1:9";
  Deno.env.set("SUPABASE_URL", db);
  const marks: [string, unknown][] = [];
  const real = globalThis.fetch;
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const u = String(input instanceof Request ? input.url : input);
    const m = u.match(/\/rest\/v1\/rpc\/(fn_run_start|fn_run_end)$/);
    if (u.startsWith(db) && m) {
      marks.push([m[1], JSON.parse(String(init?.body))]);
      return new Response("null", { status: m[1] === "fn_run_end" && !marks.some(([k]) => k === "fn_run_end" + "!") ? (marks.push(["fn_run_end!", null]), 503) : 200 });
    }
    if (u.startsWith(db)) return new Response("null", { status: 200 });
    return real(input, init);
  }) as typeof fetch;
  // the reader marks nothing: it has its own timing (one server at a time: serve takes the default port)
  const reader = serve("poll", () => new Response("{}")) as Deno.HttpServer<Deno.NetAddr>;
  try {
    const p = await real(`http://127.0.0.1:${reader.addr.port}/`, { method: "POST", headers: { ...fromServer, Connection: "close" }, body: '{"shard":1}' });
    await p.body?.cancel();
    await new Promise((r) => setTimeout(r, 300));
    assertEquals(marks, []);
  } finally {
    await reader.shutdown();
  }
  const server = serve("bg_marks", async () => { await new Promise((r) => setTimeout(r, 300)); return new Response("{}", { status: 207 }); }) as Deno.HttpServer<Deno.NetAddr>;
  try {
    const r = await real(`http://127.0.0.1:${server.addr.port}/`, { method: "POST", headers: fromServer, body: '{"task":"queue","shard":3}' });
    await r.body?.cancel();
    await new Promise((r) => setTimeout(r, 800));
    // the end carries the whole run; its first try answered 503, so it was tried once more
    const start = marks[0][1] as Record<string, unknown>;
    assertEquals(Object.keys(start).sort(), ["p_fn", "p_id", "p_shard", "p_started", "p_task"]);
    assertEquals([start.p_fn, start.p_task, start.p_shard], ["bg_marks", "queue", 3]);
    assertEquals(marks.slice(1), [["fn_run_end", { ...start, p_status: 207 }], ["fn_run_end!", null], ["fn_run_end", { ...start, p_status: 207 }]]);
  } finally {
    globalThis.fetch = real;
    await server.shutdown();
  }
} });

// SOLAR-870: a run a statement timeout failed answers 500; the timeout is noted, the run's failure is
// not noted again (it would open a second email, E1); a run that failed for another reason still is,
// also while another request in the same worker notes a timeout of its own
Deno.test({ name: "a run a statement timeout failed is noted once, as statement_timeout", sanitizeOps: false, sanitizeResources: false, fn: async () => {
  const db = Deno.env.get("SUPABASE_URL") ?? "http://127.0.0.1:9";
  Deno.env.set("SUPABASE_URL", db);
  const kinds: string[] = [];
  const real = globalThis.fetch;
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const u = String(input instanceof Request ? input.url : input);
    if (u.startsWith(db) && u.endsWith("/rpc/error_notes_add")) kinds.push(...JSON.parse(String(init?.body)).p_notes.map((n: { kind: string }) => n.kind));
    if (u.startsWith(db) || u.includes("posthog")) return new Response("null", { status: 200 });
    return real(input, init);
  }) as typeof fetch;
  const { noteError } = await import("./errors.ts");
  const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
  const server = serve("timeout_test", async (req) => {
    const { mode } = await req.json();
    if (mode === "timeout500") { noteError("statement_timeout", new Error("poll_jobs_v2: canceling statement due to statement timeout")); return new Response("{}", { status: 500 }); }
    if (mode === "timeout200") { await sleep(50); noteError("statement_timeout", new Error("x: canceling statement due to statement timeout")); await sleep(300); return new Response("{}"); }
    await sleep(200);
    return new Response("{}", { status: 500 });
  }) as Deno.HttpServer<Deno.NetAddr>;
  const call = async (mode: string) => { const r = await real(`http://127.0.0.1:${server.addr.port}/`, { method: "POST", headers: fromServer, body: JSON.stringify({ mode }) }); await r.body?.cancel(); };
  try {
    await call("timeout500"); await sleep(300);
    assertEquals([...kinds].sort(), ["statement_timeout"]);
    // a plain failure while another run notes a timeout: still noted
    kinds.length = 0;
    await Promise.all([call("timeout200"), call("plain500")]); await sleep(700);
    assert(kinds.includes("timeout_test_run_failed"), `noted: ${kinds}`);
  } finally {
    globalThis.fetch = real;
    await server.shutdown();
  }
} });

// SOLAR-711: a run a network blip crashed is noted once, as a blip that is not a crash, so it mails
// only when it repeats (error_mail_take, 0445); the run's 500 is not noted again
Deno.test({ name: "a run a connection reset crashed is noted once, as a blip", sanitizeOps: false, sanitizeResources: false, fn: async () => {
  const db = Deno.env.get("SUPABASE_URL") ?? "http://127.0.0.1:9";
  Deno.env.set("SUPABASE_URL", db);
  const notes: { kind: string; crashed?: boolean; blip?: boolean; in_run?: boolean }[] = [];
  const ends: number[] = [];
  const real = globalThis.fetch;
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const u = String(input instanceof Request ? input.url : input);
    if (u.startsWith(db) && u.endsWith("/rpc/error_notes_add")) notes.push(...JSON.parse(String(init?.body)).p_notes);
    if (u.startsWith(db) && u.endsWith("/rpc/fn_run_end")) ends.push(JSON.parse(String(init?.body)).p_status);
    if (u.startsWith(db) || u.includes("posthog")) return new Response("null", { status: 200 });
    return real(input, init);
  }) as typeof fetch;
  const reset = "history_jobs take: TypeError: error sending request from 10.32.80.49:56932 for https://x.supabase.co/rest/v1/rpc/history_jobs (104.18.38.10:443): client error (SendRequest): connection error: connection reset";
  const { reportError } = await import("./errors.ts");
  // as history does: a step's crash reported, the run answers 500
  const server = serve("blip_test", async (req) => {
    const { mode } = await req.json();
    if (mode === "throw") throw new Error(reset);
    await reportError("blip_test", mode === "reset" ? new Error(reset) : new TypeError("Cannot read properties of null (reading 'split')"));
    return new Response("{}", { status: 500 });
  }) as Deno.HttpServer<Deno.NetAddr>;
  const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
  const call = async (mode: string) => { const r = await real(`http://127.0.0.1:${server.addr.port}/`, { method: "POST", headers: fromServer, body: JSON.stringify({ mode }) }); await r.body?.cancel(); };
  try {
    await call("reset"); await sleep(300);
    assertEquals(notes.map((n) => [n.kind, n.crashed, n.blip, n.in_run]), [["crash:Error", false, true, true]]);
    // a run that throws: the same note, and its end is a 500, so 3 in a row count as a repeat
    notes.length = 0; ends.length = 0;
    await call("throw"); await sleep(300);
    assertEquals(notes.map((n) => [n.kind, n.crashed, n.blip, n.in_run]), [["crash:Error", false, true, true]]);
    assertEquals(ends, [500]);
    // a real crash: a crash as before, and its run's 500 noted too
    notes.length = 0;
    await call("bug"); await sleep(300);
    assertEquals(notes.map((n) => [n.kind, n.crashed, !!n.blip]).sort(), [["blip_test_run_failed", undefined, false], ["crash:TypeError", true, false]]);
  } finally {
    globalThis.fetch = real;
    await server.shutdown();
  }
} });
