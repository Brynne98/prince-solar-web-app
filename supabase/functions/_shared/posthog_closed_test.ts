// SOLAR-704: with neither POSTHOG_SEND=1 (production's secret) nor a test's POSTHOG_URL, nothing
// is sent anywhere: a local or staging function never reaches the real project.
// deno test -A --node-modules-dir=none _shared/posthog_closed_test.ts
import { assertEquals } from "jsr:@std/assert@1";

Deno.test({ name: "no POSTHOG_SEND and no POSTHOG_URL: errors and events are not sent", sanitizeOps: false, sanitizeResources: false, fn: async () => {
  const url = Deno.env.get("POSTHOG_URL"), send = Deno.env.get("POSTHOG_SEND");
  Deno.env.delete("POSTHOG_URL"); Deno.env.delete("POSTHOG_SEND");
  const calls: string[] = [];
  const real = globalThis.fetch;
  globalThis.fetch = ((u: string | URL | Request) => { calls.push(String(u)); return Promise.resolve(new Response("{}")); }) as typeof fetch;
  try {
    // a fresh copy of the module, read with this environment
    const m = await import(`./errors.ts?closed=${Date.now()}`);
    await m.reportError("closed_test", new Error("x"), null);
    await m.track("closed_test_done", "u1", "once", new Date().toISOString());
    assertEquals(calls.filter((c) => c.includes("posthog")), []);
  } finally {
    globalThis.fetch = real;
    if (url) Deno.env.set("POSTHOG_URL", url);
    if (send) Deno.env.set("POSTHOG_SEND", send);
  }
} });
