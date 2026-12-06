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
