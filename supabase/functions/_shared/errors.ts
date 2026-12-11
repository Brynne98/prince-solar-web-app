// Uncaught Edge Function errors go to PostHog as $exception (SOLAR-204), like the
// browser's crash reports (SOLAR-85, public/config.js). Same project, same public key,
// EU cloud. Tagged app = prince-solar-hub plus the function name.
//
// Only the error's type, message and stack are sent, with the signed-in user's Supabase
// id when the request has one (SOLAR-423): no request body, no email. Email addresses
// in a message are masked. A failed send is ignored: the error still goes to the
// Supabase log as before.

import { AsyncLocalStorage } from "node:async_hooks";
import { isFakePlant, isTestUser } from "./gate.ts";

const POSTHOG_KEY = "phc_nSjRSg8gz7TMY2vis42JcKchyia6FpwYJqFrV5CKSu3v";
// Fail closed (SOLAR-704): errors and events go to the real project only where POSTHOG_SEND=1, a
// secret production alone holds; a test run names its own POSTHOG_URL. Anywhere else nothing is sent.
const POSTHOG_URL = Deno.env.get("POSTHOG_URL")
  ?? (Deno.env.get("POSTHOG_SEND") === "1" ? "https://eu.i.posthog.com/i/v0/e/" : null);
// The release on every error and event: the web app version these functions were last
// deployed with. npm test fails when it is not public/config.js's APP_VERSION.
export const APP_VERSION = "v0.78.157";

const scrub = (s: string) => s.replace(/[^\s"'<>@]+@[^\s"'<>@]+\.[a-z]{2,}/gi, "[email]");

// "    at fn (file:///…/poll/index.ts:12:3)" → a PostHog raw frame.
function frames(stack: string) {
  return stack.split("\n").slice(1).map((line) => {
    const m = line.match(/at (?:(.+?) \()?(.+?):(\d+):(\d+)\)?$/);
    return m && {
      function: m[1] ?? "?", filename: m[2], lineno: Number(m[3]), colno: Number(m[4]),
      platform: "custom", lang: "javascript", in_app: !m[2].startsWith("ext:"),
    };
  }).filter(Boolean).reverse();
}

// The signed-in user behind a request, asked of Supabase Auth so a made-up token can't
// file an error under someone else. Some functions skip the gateway's sign-in check
// (config.toml verify_jwt = false). Only runs on an error. A cron run, the service key or
// a bad token gives null.
export async function userOf(req: Request): Promise<string | null> {
  const auth = req.headers.get("Authorization");
  const url = Deno.env.get("SUPABASE_URL"), key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!auth?.startsWith("Bearer ") || !url || !key) return null;
  try {
    const r = await fetch(`${url}/auth/v1/user`, { headers: { apikey: key, Authorization: auth }, signal: AbortSignal.timeout(3000) });
    return r.ok ? ((await r.json()).id ?? null) : null;
  } catch { return null; }
}

function send(fn: string, e: unknown, userId: string | null, handled: boolean, props: Record<string, unknown> = {}, type?: string) {
  const err = e instanceof Error ? e : new Error(String(e));
  if (!POSTHOG_URL) return Promise.resolve(false);
  return fetch(POSTHOG_URL, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    signal: AbortSignal.timeout(3000),
    body: JSON.stringify({
      api_key: POSTHOG_KEY,
      event: "$exception",
      distinct_id: userId ?? `edge:${fn}`,
      properties: {
        app: "prince-solar-hub",
        platform: "edge",
        app_version: APP_VERSION,
        function: fn,
        $process_person_profile: false,
        ...props,
        $exception_list: [{
          type: type ?? err.name,
          value: scrub(err.message),
          mechanism: { handled, synthetic: !(e instanceof Error) },
          stacktrace: { type: "raw", frames: frames(scrub(err.stack ?? "")) },
        }],
      },
    }),
  }).then((r) => r.ok, () => false); // PostHog down: the Supabase log still has it
}

// Every error is also counted in our own database (SOLAR-682 E5), before the hourly cap below:
// error_mail_take (error-alert) decides from the counts which email admin@ gets.
// old_app: from a cached copy of the web app older than this release (SOLAR-711): counted, never mailed
// on its own.
// blip: a network blip (isNetworkBlip), mailed only when it repeats (SOLAR-711); in_run: noted by a
// background run (serve), whose repeats are its runs' (private.fn_runs), not its minutes.
type Count = { fn: string; kind: string; n: number; crashed?: boolean; old_app?: boolean; blip?: boolean; in_run?: boolean; sample: string };
const sample = (e: unknown) => scrub(e instanceof Error ? e.message : String(e)).slice(0, 300);
async function count(rows: Count[]): Promise<void> {
  const url = Deno.env.get("SUPABASE_URL"), key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key || !rows.length) return;
  await fetch(`${url}/rest/v1/rpc/error_notes_add`, {
    method: "POST", headers: { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
    signal: AbortSignal.timeout(3000), body: JSON.stringify({ p_notes: rows }),
  }).then((r) => r.body?.cancel(), () => {});   // the database down: PostHog and the log still have it
}

export async function reportError(fn: string, e: unknown, userId: string | null = null, oldApp = false): Promise<void> {
  const err = e instanceof Error ? e : new Error(String(e));
  const blip = isNetworkBlip(e), run = runTimeouts.getStore();
  if (blip && run) run.blips++;
  await Promise.all([send(fn, e, userId, false, oldApp ? { old_app: true } : {}),
    // a crash a statement timeout caused: counted once already, as statement_timeout (SOLAR-870)
    isStatementTimeout(e) ? undefined : count([{ fn, kind: `crash:${err.name}`, n: 1, crashed: !oldApp && !blip, old_app: oldApp, blip, in_run: !!run, sample: sample(e) }])]);
}

// "v0.74.2" older than these functions' release? A newer one is current: a frontend-only release
// ships the app ahead of the functions. Not a version: not older.
export function olderRelease(v: string | null | undefined): boolean {
  const n = (x: string) => x.match(/^v(\d+)\.(\d+)\.(\d+)$/)?.slice(1).map(Number);
  const a = v ? n(v) : undefined, b = n(APP_VERSION);
  if (!a || !b) return false;
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] < b[i];
  return false;
}

// A signed-in call from a cached old copy of the web app (x-app-version, public/link.jsx): an older
// release, or none at all (a copy from before SOLAR-711). Server calls (cron, webhooks) carry no user.
export const fromOldApp = (req: Request, userId: string | null) => {
  const v = req.headers.get("x-app-version");
  return userId != null && (v == null || olderRelease(v));
};

// Caught failures (SOLAR-336): a refund Paystack refused, a the brand 502, a Resend
// refusal. Noted as they happen, sent when the request ends (serve), one report per kind
// with a count, so a run where 40 plants hit the same the brand 504 is one report. Each
// kind is its own PostHog issue (the fingerprint), named by the kind, whatever ids its
// message holds.
// hourly: a kind that can repeat every minute (the brand, Resend) sends at most once an
// hour; the gap is kept in app_config, so it holds across runs. Only ids go with it:
// the user's Supabase id, plant ids, a payment reference.
// day: a date the failure is about (SOLAR-525); every "plant:day" pair is sent as `days`.
// blips: how many of count were network blips (SOLAR-711), counted apart; inRun: one was noted by a background run
type Note = { e: unknown; count: number; blips: number; inRun: boolean; user: string | null; plants: Set<number>; days: string[]; ref?: string; hourly: boolean };
const notes = new Map<string, Note>();
let served = "edge";

// SOLAR-870: a database statement the statement timeout cut. The database handle notes it once, as
// statement_timeout, and the capacity:slow check mails it; what failed because of it (a login, a side
// job, a crash, a run's 500) is not noted again, or the burst email (E1) would mail it a second time.
export const isStatementTimeout = (e: unknown) =>
  /canceling statement due to statement timeout/.test(e instanceof Error ? e.message : String(e));
// SOLAR-711: a call that never reached the other end or lost its connection ("connection reset"). It
// usually clears on the next run, so it is mailed only when it repeats (error_mail_take, 0445); the
// daily summary still counts it.
export const isNetworkBlip = (e: unknown) =>
  /connection reset|connection closed before message completed|broken pipe/i
    .test(e instanceof Error ? e.message : String(e));
// the statement timeouts and network blips noted by each background run (serve below), by the run's own
// async context
const runTimeouts = new AsyncLocalStorage<{ n: number; blips: number }>();

export function noteError(kind: string, e: unknown,
  at: { user?: string | null; plant?: number | string | null; day?: string; ref?: string; hourly?: boolean } = {}) {
  if (kind === "statement_timeout") { const r = runTimeouts.getStore(); if (r) r.n++; }
  else if (isStatementTimeout(e)) return;
  const n = notes.get(kind) ?? { e, count: 0, blips: 0, inRun: false, user: at.user ?? null, plants: new Set<number>(), days: [], ref: at.ref, hourly: !!at.hourly };
  n.count++;
  if (isNetworkBlip(e)) { const r = runTimeouts.getStore(); if (r) r.blips++; n.blips++; n.inRun ||= !!r; }
  if (at.plant != null && Number.isSafeInteger(Number(at.plant))) n.plants.add(Number(at.plant));
  if (at.day) n.days.push(`${at.plant ?? "?"}:${at.day}`);
  notes.set(kind, n);
}

const HOUR_S = 3600;
async function sentWithinHour(keys: string[]): Promise<{ recent: Set<string>; mark: (ks: string[]) => Promise<void> }> {
  const url = Deno.env.get("SUPABASE_URL"), key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const none = { recent: new Set<string>(), mark: async () => {} };
  if (!url || !key || !keys.length) return none;
  const headers = { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" };
  const now = Date.now() / 1000;
  try {
    const r = await fetch(`${url}/rest/v1/app_config?select=key,value&key=in.(${keys.map((k) => `"${k}"`).join(",")})`,
      { headers, signal: AbortSignal.timeout(3000) });
    const rows: { key: string; value: number }[] = r.ok ? await r.json() : [];
    return {
      recent: new Set(rows.filter((x) => now - x.value < HOUR_S).map((x) => x.key)),
      mark: async (ks) => {
        if (!ks.length) return;
        await fetch(`${url}/rest/v1/app_config?on_conflict=key`, {
          method: "POST", headers: { ...headers, Prefer: "resolution=merge-duplicates,return=minimal" },
          signal: AbortSignal.timeout(3000),
          body: JSON.stringify(ks.map((k) => ({ key: k, value: now, note: "last error report of this kind (SOLAR-336)" }))),
        }).catch(() => {});
      },
    };
  } catch { return none; }
}

// A note that only the tester set-up made (SOLAR-595): every plant it names is a fake plant,
// or it names none and its user is a tester. It goes to the Supabase log, not PostHog, so
// the admin inbox gets real problems only. A note that also names a real plant is sent whole.
const testOnly = (n: Note) =>
  n.plants.size ? [...n.plants].every(isFakePlant) : !!n.user && isTestUser(Deno.env.get("TESTER_USERS") ?? "", n.user);

/** Sends what noteError gathered. serve() calls it when a request ends; work left
 *  running after the response calls it itself. */
export async function flushErrors(fn = served): Promise<void> {
  const batch = [...notes.entries()].filter(([kind, n]) => {
    if (!testOnly(n)) return true;
    console.warn(`${fn} ${kind} x${n.count}, test plants only, not sent:`, n.e);
    return false;
  });
  notes.clear();
  if (!batch.length) return;
  // blips and other failures of one kind counted apart: only the others mail at once
  await count(batch.flatMap(([kind, n]) => [
    ...(n.count > n.blips ? [{ fn, kind, n: n.count - n.blips, sample: sample(n.e) }] : []),
    ...(n.blips ? [{ fn, kind, n: n.blips, blip: true, in_run: n.inRun, sample: sample(n.e) }] : []),
  ]));
  const keyOf = (kind: string) => `error_sent:${fn}:${kind}`;
  const gate = await sentWithinHour(batch.filter(([, n]) => n.hourly).map(([k]) => keyOf(k)));
  const due = batch.filter(([k, n]) => !n.hourly || !gate.recent.has(keyOf(k)));
  const sent = await Promise.all(due.map(([kind, n]) => send(fn, n.e, n.user, true, {
    kind, count: n.count, $exception_fingerprint: `${fn}:${kind}`,
    ...(n.plants.size ? { plant_ids: [...n.plants].slice(0, 50) } : {}),
    ...(n.days.length ? { days: n.days.slice(0, 50) } : {}),
    ...(n.ref ? { reference: n.ref } : {}),
  }, kind)));
  // Only what PostHog took starts the hour; a failed send goes again next run.
  await gate.mark(due.filter(([, n], i) => n.hourly && sent[i]).map(([k]) => keyOf(k)));
}

// A product event for one user, by Supabase user id only (CLAUDE.md, Analytics). The
// same `once` and `at` give the same uuid and time, which PostHog keeps as one event,
// so a step that runs twice counts once. A failed send is ignored.
export async function track(event: string, userId: string, once: string, at: string, properties: Record<string, unknown> = {}) {
  const h = [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${event}:${once}`)))]
    .slice(0, 16).map((b) => b.toString(16).padStart(2, "0")).join("");
  const uuid = `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-8${h.slice(17, 20)}-${h.slice(20, 32)}`;
  if (!POSTHOG_URL) return;
  try {
    await fetch(POSTHOG_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      signal: AbortSignal.timeout(3000),
      body: JSON.stringify({ api_key: POSTHOG_KEY, event, uuid, timestamp: at, distinct_id: userId, properties: { app: "prince-solar-hub", platform: "edge", app_version: APP_VERSION, ...properties } }),
    });
  } catch { /* PostHog down: the event is lost, nothing else */ }
}

// Deno.serve for a function: anything the handler throws is reported, then rethrown,
// so the response is the same 500 as before. Failures noted on the way are sent last.
export function serve(fn: string, handler: (req: Request) => Response | Promise<Response>) {
  served = fn;
  return Deno.serve(async (req) => {
    // A cron call (private.call_fn sends x-run-background) is answered at once and the work runs on
    // in the background: a call that held its connection held pg_net's queue, and the reader's calls
    // behind it (SOLAR-690). What the run returns is no longer read by anyone, so a failed run is
    // noted here; its own errors are reported as before.
    // only for the server's own calls: a caller from outside cannot turn a public function into a
    // background run
    // JOBS_OFF=1: set before a restore (DEPLOY.md), outside the database, so no cron job of a restored
    // database does anything, and job-check does not turn its jobs on (0339). Whatever key the call carries.
    if (req.headers.get("x-run-background") === "1" && Deno.env.get("JOBS_OFF") === "1") {
      return new Response(JSON.stringify({ error: "jobs off" }), { status: 503, headers: { "Content-Type": "application/json" } });
    }
    const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (req.headers.get("x-run-background") === "1" && key && req.headers.get("Authorization") === `Bearer ${key}`) {
      const body = req.method === "GET" || req.method === "HEAD" ? undefined : await req.arrayBuffer();
      const copy = new Request(req.url, { method: req.method, headers: req.headers, body });
      // its start and end (SOLAR-794): pg_cron sees the call end in 5 s, not the run (job-check edge-run).
      // Not the reader's: poll has its own timing (poll_run_arrived/started, reader-watch, poll:s<n>), and a
      // write beside its arrival would only slow it. The id is made here and the end carries the start
      // too, so the two marks may land in either order and a lost start loses nothing.
      const mark = fn === "poll" ? null : { p_id: crypto.randomUUID(), p_fn: fn, ...taskOf(body), p_started: new Date().toISOString() };
      if (mark) runMark("fn_run_start", mark);
      let status = 0;
      const timeouts = { n: 0, blips: 0 };
      const work = runTimeouts.run(timeouts, () => run(fn, handler, copy)).then((res) => {
        status = res.status;
        // a run a statement timeout failed: that timeout is noted already (SOLAR-870); only this
        // run's own timeouts count, not another request's in the same worker. A network blip the same
        // (SOLAR-711): noted already, mailed only when it repeats.
        if (res.status >= 400 && timeouts.n === 0 && timeouts.blips === 0) {
          console.error(`${fn}: answered ${res.status} in the background`);
          noteError(`${fn}_run_failed`, new Error(`${fn} answered ${res.status} in the background`), { hourly: true });
        }
      }).catch((e) => {
        status = 500;   // a thrown run ends as a 500 in fn_runs, as Deno.serve answers it (SOLAR-711's repeats)
        console.error(`${fn}: background run threw:`, e instanceof Error ? e.message : e);   // reported in run()
      })
        .finally(async () => {
          // tried twice: a lost end reads as hung
          const end = mark && { ...mark, p_status: status };
          await Promise.all([flushErrors(fn), end && runMark("fn_run_end", end).then((ok) => ok || runMark("fn_run_end", end))]);
        });
      // on Supabase the runtime keeps the worker for it; under plain Deno (tests) the server keeps running
      (globalThis as { EdgeRuntime?: { waitUntil(p: Promise<unknown>): void } }).EdgeRuntime?.waitUntil(work);
      return new Response(JSON.stringify({ accepted: true }), { status: 202, headers: { "Content-Type": "application/json" } });
    }
    try {
      return await run(fn, handler, req);
    } finally {
      await flushErrors(fn);
    }
  });
}

// a background run's task and shard, from its JSON body ({task, shard})
function taskOf(body: ArrayBuffer | undefined): { p_task: string | null; p_shard: number | null } {
  try {
    const b = JSON.parse(new TextDecoder().decode(body ?? new ArrayBuffer(0)) || "{}");
    return { p_task: typeof b.task === "string" ? b.task : null, p_shard: Number.isInteger(b.shard) ? b.shard : null };
  } catch { return { p_task: null, p_shard: null }; }
}
// a run mark (0377), true when the database took it; the run goes on without it after 2 s
async function runMark(rpcName: string, args: Record<string, unknown>): Promise<boolean> {
  const url = Deno.env.get("SUPABASE_URL"), key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) return false;
  try {
    const r = await fetch(`${url}/rest/v1/rpc/${rpcName}`, {
      method: "POST", headers: { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      signal: AbortSignal.timeout(2000), body: JSON.stringify(args),
    });
    // not noted as a statement timeout (SOLAR-870): a one-row insert, cut by its own 2 s deadline first
    await r.body?.cancel();
    return r.ok;
  } catch { return false; }
}

async function run(fn: string, handler: (req: Request) => Response | Promise<Response>, req: Request): Promise<Response> {
  try {
    return await handler(req);
  } catch (e) {
    const user = await userOf(req);
    await reportError(fn, e, user, fromOldApp(req, user));
    throw e;
  }
}
