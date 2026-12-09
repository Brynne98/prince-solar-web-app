// deno test -A --node-modules-dir=none _shared/errors_test.ts (SOLAR-595)
// A fake plant's note stays in the log; a real plant's note, or one naming both, goes to PostHog.
Deno.env.set("POSTHOG_URL", "http://posthog.test/e/");
Deno.env.set("TESTER_USERS", "tester-1");
const supabaseUrl = Deno.env.get("SUPABASE_URL");
Deno.env.delete("SUPABASE_URL");
const { noteError, flushErrors, reportError } = await import("./errors.ts");
// one deno test process loads every *_test.ts: put it back for the files after this one
if (supabaseUrl) Deno.env.set("SUPABASE_URL", supabaseUrl);

const sent: string[] = [], counted: string[] = [];
globalThis.fetch = (url: string | URL | Request, init?: RequestInit) => {
  const body = JSON.parse(String(init?.body));
  // SOLAR-682: every note is also counted in our database, for the error-email rules
  if (String(url).endsWith("/rpc/error_notes_add")) counted.push(...body.p_notes.map((n: { kind: string; n: number }) => `${n.kind}:${n.n}`));
  else sent.push(body.properties.kind);
  return Promise.resolve(new Response("{}"));
};
const quiet = console.warn;
const eq = (a: unknown, b: unknown) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${JSON.stringify(a)} !== ${JSON.stringify(b)}`); };

Deno.test("a test-plant note is not sent; a real-plant note is", async () => {
  sent.length = 0; counted.length = 0; console.warn = () => {};
  noteError("fake_only", new Error("x"), { plant: 900000123, day: "2026-11-18" });
  noteError("real_only", new Error("x"), { plant: 2345678 });
  noteError("mixed", new Error("x"), { plant: 900000123 });
  noteError("mixed", new Error("x"), { plant: 2345678 });
  noteError("tester_no_plant", new Error("x"), { user: "tester-1" });
  noteError("user_no_plant", new Error("x"), { user: "someone-else" });
  await flushErrors("history");
  console.warn = quiet;
  eq(sent.sort(), ["mixed", "real_only", "user_no_plant"]);
  // counted with their counts, test plants left out the same way (E5)
  if (Deno.env.get("SUPABASE_URL")) eq(counted.sort(), ["mixed:2", "real_only:1", "user_no_plant:1"]);
});

// SOLAR-870: a statement timeout is counted once, as statement_timeout; what it made fail (a login, a
// crash) is not counted again, and that kind's other failures still are, on their own
Deno.test("what a statement timeout made fail is counted once, as statement_timeout", async () => {
  sent.length = 0; counted.length = 0;
  const t = new Error("poll_commit_v2: canceling statement due to statement timeout");
  noteError("statement_timeout", t);
  noteError("account_failed_ours", t, { plant: 2345678 });
  noteError("account_failed_ours", new Error("poll_commit_v2: duplicate key"), { plant: 2345678 });
  await reportError("poll", t);
  await flushErrors("poll");
  if (Deno.env.get("SUPABASE_URL")) eq(counted.sort(), ["account_failed_ours:1", "statement_timeout:1"]);
});
