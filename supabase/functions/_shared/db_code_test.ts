// SOLAR-771: an rpc that PostgREST refuses throws with the Postgres error code on it (57014: statement
// timeout), so the reader can tell a timeout from other failures (poller.ts tries those saves again).
// A local server answers as PostgREST does; db.ts is loaded after SUPABASE_URL points at it.
// deno test -A --node-modules-dir=none _shared/db_code_test.ts
import { assertEquals, assertRejects } from "jsr:@std/assert@1";

Deno.test({ name: "a PostgREST refusal keeps its code", sanitizeOps: false, sanitizeResources: false, fn: async () => {
  const server = Deno.serve({ port: 0, onListen: () => {} }, () =>
    new Response(JSON.stringify({ code: "57014", details: null, hint: null, message: "canceling statement due to statement timeout" }),
      { status: 500, headers: { "content-type": "application/json" } }));
  try {
    Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
    const { postgrest } = await import(`./db.ts?code_test`);
    const e = await assertRejects(() => postgrest.rpc("poll_commit_v2", {}), Error, "poll_commit_v2: canceling statement");
    assertEquals((e as { code?: string }).code, "57014");
  } finally { await server.shutdown(); }
} });

// SOLAR-870: each call the statement timeout cut is noted as statement_timeout (the capacity watch counts
// them), a retried one too, and a direct db.rpc caller's (history/step.ts): three refusals, three in the note
Deno.test({ name: "a statement timeout is noted for the capacity watch", sanitizeOps: false, sanitizeResources: false, fn: async () => {
  const sent: unknown[] = [];
  const server = Deno.serve({ port: 0, onListen: () => {} }, async (req) => {
    if (new URL(req.url).pathname.endsWith("/rpc/error_notes_add")) { sent.push(await req.json()); return new Response("null"); }
    return new Response(JSON.stringify({ code: "57014", details: null, hint: null, message: "canceling statement due to statement timeout" }),
      { status: 500, headers: { "content-type": "application/json" } });
  });
  try {
    Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${server.addr.port}`);
    const { postgrest, db } = await import(`./db.ts?timeout_note_test`);
    const { flushErrors } = await import(`./errors.ts`);
    await flushErrors("poll"); sent.length = 0;   // the test above's call is noted too
    await assertRejects(() => postgrest.rpc("poll_commit_v2", {}));
    await assertRejects(() => postgrest.rpc("poll_commit_v2", {}));
    assertEquals((await db.rpc("history_jobs", {})).error?.code, "57014");
    await flushErrors("poll");
    const notes = sent.flatMap((b) => ((b as { p_notes?: { kind: string; n: number }[] }).p_notes ?? []));
    assertEquals(notes.filter((x) => x.kind === "statement_timeout").map((x) => x.n), [3]);
  } finally { await server.shutdown(); }
} });
