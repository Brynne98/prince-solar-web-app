// Fake SunSynk answered inside the calling function (SOLAR-637). A call to the old mock-sunsynk
// function (deleted, SOLAR-669) counted toward Supabase's 30 function-to-function calls per run,
// so a shard with many fake logins had its later readings refused.
// No Deno APIs: scripts/mock-fetch-test.mjs runs it under Node.
import { handle } from "./mock-sunsynk.mjs";

/** Tests (call_budget_test.ts): hears each request the fake answers, as path and login, and may
 *  answer it instead (a 502). Never set in a deployed function. */
type Watcher = (path: string, login: string) => Response | void;
let watcher: Watcher | null = null;
export const watchMock = (f: Watcher | null) => { watcher = f; };

/** A request to the hosted mock at `base`, answered without a network call; plant ids move up by idOffset. */
export async function mockFetch(base: string, idOffset: number, url: string, init: RequestInit = {}): Promise<Response> {
  init.signal?.throwIfAborted();
  const u = new URL(url);
  if (watcher) {
    const auth = new Headers(init.headers).get("authorization") ?? "";
    let login = auth.replace(/^Bearer\s+at:/i, "");
    if (!auth) try { const b = JSON.parse(String(init.body ?? "{}")); login = b.username ?? String(b.refresh_token ?? "").replace(/^rt:/, ""); } catch { /* none */ }
    const instead = watcher(u.pathname.slice(new URL(base).pathname.length), login);
    if (instead) return instead;
  }
  const r = handle({
    method: init.method ?? "GET",
    path: u.pathname.slice(new URL(base).pathname.length) || "/",
    query: u.searchParams,
    auth: new Headers(init.headers).get("authorization") ?? "",
    body: typeof init.body === "string" ? init.body : "",
    idOffset,
  });
  return new Response(JSON.stringify(r.json), { status: r.status, headers: { "Content-Type": "application/json" } });
}
