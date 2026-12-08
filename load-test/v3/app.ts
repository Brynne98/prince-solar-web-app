// SOLAR-790 load test: open apps, as the page reads (public/data.jsx, app.jsx). LOCAL stack only.
// Each user's page reads its plant at the plant's own second (12-42 s past the minute, app.jsx's
// 12000 + (plant * 7919 % 31) * 1000): the live answer (api_overview) and the bell (api_alerts, 30
// days); every 5th minute also the plant states and today's chart (api_plant_states, api_day).
// Through PostgREST with each user's own token (HS256, the stack's oct key), so the pool, the role
// switch and RLS are the app's.
import { createHmac } from "node:crypto";
import { Buffer } from "node:buffer";

export type AppOpts = { rest: string; key_b64url: string; users: { sub: string; plant: number }[];
                        from_ms: number; to_ms: number };
export type Call = { rpc: string; ms: number; status: number; bytes: number; at: number };

function token(keyB64: string, sub: string) {
  const b64 = (o: unknown) => Buffer.from(JSON.stringify(o)).toString("base64url");
  const body = `${b64({ alg: "HS256", typ: "JWT" })}.${b64({ role: "authenticated", aud: "authenticated", sub, exp: 4102444800 })}`;
  return `${body}.${createHmac("sha256", Buffer.from(keyB64, "base64url")).update(body).digest("base64url")}`;
}
const sleep = (ms: number) => new Promise((r) => setTimeout(r, Math.max(0, ms)));

export async function runApps(o: AppOpts): Promise<Call[]> {
  const calls: Call[] = [];
  const rpc = async (tok: string, name: string, args: unknown) => {
    const t0 = performance.now();
    let status = 0, bytes = 0;
    try {
      const r = await fetch(`${o.rest}/rpc/${name}`, { method: "POST", body: JSON.stringify(args), signal: AbortSignal.timeout(30000),
        headers: { Authorization: `Bearer ${tok}`, "Content-Type": "application/json" } });
      bytes = (await r.arrayBuffer()).byteLength; status = r.status;
    } catch { status = -1; }
    calls.push({ rpc: name, ms: performance.now() - t0, status, bytes, at: Date.now() });
  };
  await Promise.all(o.users.map(async (u) => {
    const tok = token(o.key_b64url, u.sub);
    const second = 12000 + (u.plant * 7919 % 31) * 1000;
    for (let m = Math.ceil(o.from_ms / 60000) * 60000; m + second < o.to_ms; m += 60000) {
      await sleep(m + second - Date.now());
      const reads = [rpc(tok, "api_overview", {}),
                     rpc(tok, "api_alerts", { p_from: new Date(Date.now() - 30 * 86400000).toISOString() })];
      if ((m / 60000) % 5 === 0) reads.push(rpc(tok, "api_plant_states", {}), rpc(tok, "api_day", { p_date: null }));
      await Promise.all(reads);
    }
  }));
  return calls;
}

export function summary(calls: Call[]) {
  const pct = (a: number[], p: number) => a.length ? Math.round(a[Math.min(a.length - 1, Math.floor(a.length * p))]) : null;
  const one = (c: Call[]) => {
    const ms = c.map((x) => x.ms).sort((a, b) => a - b);
    return { n: c.length, p50: pct(ms, 0.5), p95: pct(ms, 0.95), max: pct(ms, 1), over_1s: ms.filter((x) => x > 1000).length,
             errors: c.filter((x) => x.status !== 200).length, bytes_avg: c.length ? Math.round(c.reduce((n, x) => n + x.bytes, 0) / c.length) : null };
  };
  const by: Record<string, unknown> = {};
  for (const name of [...new Set(calls.map((c) => c.rpc))]) by[name] = one(calls.filter((c) => c.rpc === name));
  return { all: one(calls), by_rpc: by };
}
