// `job-check` (SOLAR-428): every 5 minutes from pg_cron (0180). Reads job_check_inputs(),
// judges each check and saves the ones whose state flipped (private.job_checks, read by the admin
// health page, SOLAR-712). error-alert mails each failing check by name (SOLAR-758, 0331). Better
// Stack's job_check heartbeat is the dead-man signal: no beat when job-check, pg_cron, pg_net or the
// database stops, and /fail only while those emails can't go, so a failing check never hides another.
// A timed job or call fails a check only when its next run fails too; the other checks are work
// pending past a limit.
import { createHash } from "node:crypto";
import { heartbeat } from "../_shared/heartbeat.ts";
import { db } from "../_shared/db.ts";
import { denyUnlessServer } from "../_shared/server.ts";
import { isStatementTimeout, noteError, serve } from "../_shared/errors.ts";

// prev_status: the run before the last (SOLAR-711)
type Job = { job: string; schedule: string; active: boolean; last_start: string | null; last_status: string | null;
             prev_status?: string | null; last_end: string | null; message: string };
type Inputs = {
  now: string;
  shards: { shard: number; last_at: string | null }[];
  jobs: Job[];
  calls?: Call[];
  vendor: { calls: number; failed: number; since: string | null };
  /** kinds with rows no msg.kinds row routes (SOLAR-672): email still queued, pop-up never handled */
  unset_kinds: { channel: string; kind: string; waiting: number; oldest: string }[];
  checks: Record<string, { failing: boolean; since: string }>;
  signin?: Record<string, number> | null;
  /** billing.alerts() (0246); null when it could not be read */
  billing?: BillingAlert[] | null;
  /** job_check_partitions() (0249): whole UTC days from today each table covers; null when not read */
  partitions?: { table: string; days: number }[] | null;
  /** job_check_msg() (0261): per outbox channel and lane in use; null when not read */
  msg?: MsgLane[] | null;
  /** history.stuck() (SOLAR-686 H10): the History queue stopped; null when not read */
  history?: { waiting: number; last_step_at: string | null; stuck: boolean } | null;
  /** reader groups reader_watch called again in the last hour (SOLAR-690) */
  reader_recalls?: number;
  /** when the failing check waiting longest for its email became due (0331); null when none waits */
  mail_due?: string | null;
  /** job_check_costs() (SOLAR-794 C); null when not read */
  costs?: Costs | null;
  costs_timed_out?: boolean;   // SOLAR-870: job_check_costs cut by the statement timeout
  /** job_check_index_fix() (SOLAR-855): inverter_history's indexes and their last rebuild; null when not read */
  index_fix?: IndexFix[] | null;
};
type IndexFix = { idx: string; bytes: number; rows: number; valid: boolean; oversized: boolean; open: boolean;
  last: { started_at: string; ended_at: string | null; ok: boolean | null; before_bytes: number; after_bytes: number | null; message: string | null } | null };
// SOLAR-855: an index rebuilds itself at most once a week; still oversized within the week, or its rebuild failed: a person looks
export const INDEX_FIX_WEEK_MS = 7 * 86_400_000;
type Sizes = { name: string; bytes: number }[] | null;
type Costs = {
  calls: { day: string; calls: number; inverters: number };
  jobs: { job: string; schedule: string; runs: number; max_s: number }[] | null;
  /** background edge runs (0377): per function and task, 24 h */
  edge?: { fn: string; runs: number; max_s: number | null; overlaps: number; hung: number }[] | null;
  trend_lag_s: number | null;
  /** SOLAR-870: inverters polled now; statement timeouts, poll runs over 50 s or never logged, last 24 h; absent before 0430 */
  capacity?: { inverters: number; timeouts: number; poll_over_50: number; poll_unlogged: number; poll_max_s: number | null } | null;
  midnight: { at?: string; s?: number; behind: number };
  growth: { at: string; db: number; tables: Sizes; day_at: string | null; day_db: number | null; day_tables: Sizes;
            week_at: string | null; week_db: number | null; week_tables: Sizes } | null;
};
// SOLAR-794 C. The brand accepts a poll a minute per inverter, 5 calls (2026-11-10): over that a day
// is more than every reason to call adds up to.
export const CALLS_PER_INVERTER_DAY = 5 * 1440;
// a run past its next start overlaps itself; a daily job may take 10 minutes
export const LONGEST_RUN_S = 600;
// trends are built every 5 minutes (plants.now_build): three missed builds
export const TREND_LAG_S = 15 * 60;
// the plant builds' midnight run holds every plant's new day: it must end well inside its minute
// (live 2-6 s for 50 plants, 7.6 s for 500 locally, 5 Dec 2026)
export const MIDNIGHT_RUN_S = 30;
// a table that grew more than 3 times its usual day, and by more than 50 MB, in the last day
export const GROWTH_TIMES = 3, GROWTH_MIN_BYTES = 50 * 1024 * 1024;
// SOLAR-870, the capacity watch: the 1 GB plan holds about 800-900 inverters (SOLAR-857 with 0426);
// mail at 80%, and at any statement timeout or a poll run over 50 s in the last day
export const CAPACITY_INVERTERS = 640, POLL_RUN_S = 50;
const COST_CHECKS = /^(calls-per-inverter|run-time:|edge-run:|trend-lag|midnight-build|table-growth|capacity:)/;
// a background run that started while the one before it on the same shard was still going, or minutes
// whose runs never marked their end (a deploy cuts one minute's runs at once, a mark can be lost): more
// than this in a day is a job too slow for its schedule or one that hangs; one or two are hiccups
export const EDGE_OVERLAPS = 2, EDGE_HUNG = 2;
// A check's email goes the next minute: one this late means error-alert or the email service is down.
export const MAIL_STUCK_MS = 15 * 60_000;
// more re-calls than this in an hour: the cause of the late starts is back (SOLAR-690)
export const RECALLS_PER_HOUR = 5;
type MsgLane = { channel: string; lane: string; queued: number; oldest: string | null; expired: number; n429: number };
// An outbox row queued longer than this, or any that expired in the last hour, fails its lane.
export const MSG_STUCK_MS = 5 * 60_000;
type BillingAlert = { kind: string; ref: string } & Record<string, unknown>;
// Money lists, and the jobs: each item listed is a check of its own, so a new one is mailed while older
// ones are open (SOLAR-759). Named by a hash: payment references and ids stay out of the email.
export const BY_ITEM = ["attempt_pending", "refund_failed", "refund_pending", "refund_held", "event_unprocessed", "offer_over_cap", "job_quiet"];
const itemCheck = (a: BillingAlert) =>
  `billing:${a.kind}#${createHash("sha256").update(String(a.id ?? a.ref)).digest("hex").slice(0, 16)}`;
// Every other kind billing.alerts() can list, so each one also recovers when its list empties.
export const BILLING_ALERTS = ["outbox_backlog", "history_unprotected", "many_switches"];
// A function pg_cron calls through private.call_fn (0181): its last answered call per shard.
type Call = { fn: string; failing: boolean | null; result: string | null; error: string | null; last_call: string | null; failed_1h: number };
type Verdict = { name: string; job: string; failing: boolean | null; detail: Record<string, unknown> };

const SHARD_SILENT_MS = 5 * 60_000;
const CRON_GRACE_MS = 3 * 60_000;   // a run may start this late before it counts as missed
// readings/strings partitions are made 7 days ahead (0249): fewer than today + 5 days means
// at least two nightly runs made nothing, whatever pg_cron says about them.
export const PARTITION_MIN_DAYS = 6;

// One cron field ("*", "*/5", "4-5", "10,40", "1-30/2") as the set of values it allows,
// or null when pg_cron syntax we don't read ("$", "30 seconds").
function field(spec: string, lo: number, hi: number): Set<number> | null {
  const out = new Set<number>();
  for (const part of spec.split(",")) {
    const m = part.match(/^(\*|(\d+)(?:-(\d+))?)(?:\/(\d+))?$/);
    if (!m) return null;
    const a = m[1] === "*" ? lo : Number(m[2]);
    const b = m[1] === "*" ? hi : m[3] != null ? Number(m[3]) : m[4] ? hi : a;
    const step = Number(m[4] ?? 1);
    if (a < lo || b > hi || step < 1) return null;
    for (let v = a; v <= b; v += step) out.add(v === 7 && hi === 7 ? 0 : v);
  }
  return out;
}

// The last minute at or before `t` the schedule fires (pg_cron runs in GMT), looking back 8
// days. Day of month and day of week both restricted: either may match, as in cron.
export function lastFire(schedule: string, t: number): number | null {
  const p = schedule.trim().split(/\s+/);
  if (p.length !== 5) return null;
  const [mi, ho, dm, mo, dw] = [field(p[0], 0, 59), field(p[1], 0, 23), field(p[2], 1, 31), field(p[3], 1, 12), field(p[4], 0, 7)];
  if (!mi || !ho || !dm || !mo || !dw) return null;
  const anyDm = p[2] === "*", anyDw = p[4] === "*";
  for (let x = Math.floor(t / 60_000) * 60_000, end = t - 8 * 86_400_000; x > end; x -= 60_000) {
    const d = new Date(x);
    if (!mi.has(d.getUTCMinutes()) || !ho.has(d.getUTCHours()) || !mo.has(d.getUTCMonth() + 1)) continue;
    const dayOk = anyDm || anyDw ? dm.has(d.getUTCDate()) && dw.has(d.getUTCDay())
                                 : dm.has(d.getUTCDate()) || dw.has(d.getUTCDay());
    if (dayOk) return x;
  }
  return null;
}

// Sign-in mail (SOLAR-469): Supabase Auth sends it through Infobip SMTP, so a bounce or a
// refusal shows only in Infobip's email logs. Statuses of sends in the last hour, as
// { DELIVERED: 3, UNDELIVERABLE: 1 }, or null when the key isn't set or Infobip didn't answer.
const SIGNIN_BAD = ["UNDELIVERABLE", "REJECTED", "EXPIRED"];
export async function signinMail(now: number): Promise<Record<string, number> | null> {
  const key = Deno.env.get("INFOBIP_API_KEY"), base = Deno.env.get("INFOBIP_BASE_URL");
  if (!key || !base) return null;
  try {
    const since = new Date(now - 3_600_000).toISOString();
    const r = await fetch(`https://${base.replace(/^https?:\/\//, "")}/email/1/logs?sentSince=${encodeURIComponent(since)}&limit=1000`,
      { headers: { Authorization: `App ${key}`, Accept: "application/json" }, signal: AbortSignal.timeout(8000) });
    if (!r.ok) throw new Error(`Infobip email logs ${r.status}`);
    const out: Record<string, number> = {};
    for (const x of (await r.json()).results ?? []) {
      const g = String(x?.status?.groupName ?? "UNKNOWN");
      out[g] = (out[g] ?? 0) + 1;
    }
    return out;
  } catch (e) {
    noteError("infobip_logs", e, { hourly: true });
    return null;
  }
}

export function judge(i: Inputs): Verdict[] {
  const now = Date.parse(i.now);
  const out: Verdict[] = [];
  for (const s of i.shards) {
    // A shard with no run yet is new (more accounts this minute): judged once it has one.
    if (!s.last_at) continue;
    const ago = now - Date.parse(s.last_at);
    out.push({ name: `poll:s${s.shard}`, job: "poll", failing: ago > SHARD_SILENT_MS,
               detail: { shard: s.shard, last_run: s.last_at, minutes_silent: Math.floor(ago / 60_000) } });
  }
  for (const j of i.jobs) {
    if (!j.active) continue;
    const due = lastFire(j.schedule, now - CRON_GRACE_MS);
    // missed: no start at its last two fires, so one late start isn't an alarm (SOLAR-711) and a
    // schedule moved since its last start (a fire that never existed) isn't one either
    const prev = due == null ? null : lastFire(j.schedule, due - 60_000);
    const missed = prev != null && j.last_start != null && Date.parse(j.last_start) < prev - 30_000;
    const failed = j.last_status === "failed";
    // one failed run keeps the state; the next one failing too fails the check (SOLAR-711)
    out.push({ name: `cron:${j.job}`, job: j.job, failing: missed || (failed ? (j.prev_status === "failed" ? true : null) : false),
               detail: { reason: failed ? "failed" : missed ? "missed" : null, schedule: j.schedule,
                         last_start: j.last_start, ...(failed ? { message: j.message } : {}),
                         ...(missed ? { due: new Date(due!).toISOString() } : {}) } });
  }
  // A timed call that failed or timed out (SOLAR-472), the call before it too (SOLAR-711, fn_call_states).
  // null: no answered call yet, or only one bad one: keep the state.
  for (const c of i.calls ?? []) {
    out.push({ name: `call:${c.fn}`, job: c.fn, failing: c.failing,
               detail: { result: c.result, last_call: c.last_call, failed_last_hour: c.failed_1h,
                         ...(c.failing && c.error ? { error: c.error } : {}) } });
  }
  const { calls, failed } = i.vendor;
  const share = calls > 0 ? failed / calls : 0;
  // Under 20 calls the share says little: the state stays as it was.
  out.push({ name: "vendor", job: "vendor", failing: calls < 20 ? null : share >= 0.2 ? true : share < 0.1 ? false : null,
             detail: { calls, failed, failed_share: Math.round(share * 1000) / 1000, since: i.vendor.since } });
  // Failing while a sign-in email sent in the last hour bounced or was refused. Infobip not
  // answering (i.signin null) keeps the state.
  if (i.signin) {
    const failed = SIGNIN_BAD.reduce((n, g) => n + (i.signin![g] ?? 0), 0);
    const sent = Object.values(i.signin).reduce((a, b) => a + b, 0);
    out.push({ name: "signin-email", job: "signin-email", failing: failed > 0,
               detail: { failed_last_hour: failed, sent_last_hour: sent, statuses: i.signin } });
  }
  // A kind with no msg.kinds row for a channel: nothing sends it (SOLAR-672). Stuck sends are msg:*.
  for (const ch of ["email", "push"]) {
    const kinds = i.unset_kinds.filter((k) => k.channel === ch);
    out.push({ name: `kind-not-set-up:${ch}`, job: `notify-${ch}`, failing: kinds.length > 0, detail: { kinds } });
  }
  // Message outbox (SOLAR-645): one check per channel and lane. Not read (null) keeps the state.
  for (const m of i.msg ?? []) {
    const stuck = m.oldest != null && Date.parse(i.now) - Date.parse(m.oldest) > MSG_STUCK_MS;
    out.push({ name: `msg:${m.channel}:${m.lane}`, job: m.channel === "push" ? "notify-push" : "notify-email",
               failing: stuck || m.expired > 0,
               detail: { queued: m.queued, oldest: m.oldest, expired_last_hour: m.expired, refused_429_last_hour: m.n429 } });
  }
  // Billing (SOLAR-641): one check per alert kind, or per item. Not read (i.billing null) keeps the state.
  if (i.billing) {
    for (const kind of BILLING_ALERTS) {
      const hits = i.billing.filter((a) => a.kind === kind);
      out.push({ name: `billing:${kind}`, job: "billing", failing: hits.length > 0,
                 detail: { count: hits.length, first: hits.slice(0, 5) } });
    }
    for (const a of i.billing.filter((x) => BY_ITEM.includes(x.kind))) {
      out.push({ name: itemCheck(a), job: "billing", failing: true,
                 detail: { open: i.billing.filter((x) => x.kind === a.kind).length, first: [a] } });
    }
  }
  // Day partitions (0249): writes to a day with none fail. Not read (null) keeps the state.
  for (const p of i.partitions ?? []) {
    out.push({ name: `partitions:${p.table}`, job: "ensure-partitions", failing: p.days < PARTITION_MIN_DAYS,
               detail: { days_covered: p.days, needed: PARTITION_MIN_DAYS } });
  }
  // History's queue (SOLAR-686 H10): work due for 30 minutes and no step ended in 30 minutes.
  if (i.reader_recalls != null) out.push({ name: "reader-watch", job: "poll", failing: i.reader_recalls > RECALLS_PER_HOUR,
                                          detail: { recalls_last_hour: i.reader_recalls } });
  if (i.history) out.push({ name: "history-queue", job: "history", failing: i.history.stuck,
                            detail: { waiting: i.history.waiting, last_step_at: i.history.last_step_at } });
  if (i.costs) out.push(...judgeCosts(i.costs, now));
  // SOLAR-870: the capacity read itself cut by the statement timeout is a capacity sign too
  else if (i.costs_timed_out) out.push({ name: "capacity:slow", job: "poll", failing: true, detail: { job_check_costs: "statement timeout" } });
  // SOLAR-855: an index left invalid (a rebuild cut short), or oversized with no rebuild to come this week.
  // While a rebuild runs, its own _ccnew/_ccold copy is invalid: not a fault until that rebuild is closed.
  const rebuilding = (i.index_fix ?? []).filter((x) => x.open).map((x) => `${x.idx}_cc`);
  for (const x of i.index_fix ?? []) {
    const l = x.last, recent = l?.ended_at != null && now - Date.parse(l.ended_at) < INDEX_FIX_WEEK_MS;
    const ownCopy = rebuilding.some((p) => x.idx.startsWith(p));
    out.push({ name: `index-size:${x.idx}`, job: "job-check",
               failing: (!x.valid && !ownCopy) || (x.oversized && !x.open && l != null && (l.ok === false || recent)),
               detail: { bytes: x.bytes, rows: x.rows, valid: x.valid, oversized: x.oversized, rebuilding: x.open, last_rebuild: l } });
  }
  // The email path's own check (SOLAR-758): what the heartbeat says; every other check is mailed.
  out.push({ name: "error-mail", job: "error-alert", failing: i.mail_due != null && now - Date.parse(i.mail_due) > MAIL_STUCK_MS,
             detail: { oldest_due: i.mail_due ?? null } });
  // A failing check whose shard, job or item is gone (fewer shards, job unscheduled, refund sent) clears.
  for (const [name, c] of Object.entries(i.checks)) {
    if (c.failing && name !== "signin-email" && name !== "history-queue" && !(name.startsWith("msg:") && !i.msg) && !(name.startsWith("billing:") && !i.billing) && !name.startsWith("partitions:") && !(COST_CHECKS.test(name) && !i.costs) && !(name.startsWith("run-time:") && !i.costs?.jobs) && !(name.startsWith("edge-run:") && !i.costs?.edge) && !(name.startsWith("index-size:") && !i.index_fix) && !out.some((v) => v.name === name)) {
      const job = name.startsWith("poll:") ? "poll" : name.startsWith("billing:") ? "billing" : name.startsWith("msg:push:") ? "notify-push"
        : name.startsWith("msg:") ? "notify-email" : name.startsWith("index-size:") ? "job-check" : name.startsWith("edge-run:") ? name.slice(9).replace(/:.*/, "") : name.replace(/^(cron|call|run-time):/, "");
      out.push({ name, job, failing: false, detail: { gone: true } });
    }
  }
  return out;
}

/** SOLAR-794 C: calls per inverter, job durations, trend lag, the midnight build and table growth. */
export function judgeCosts(c: Costs, now: number): Verdict[] {
  const out: Verdict[] = [];
  const { calls, inverters, day } = c.calls;
  const per = inverters > 0 ? Math.round(calls / inverters) : null;
  out.push({ name: "calls-per-inverter", job: "poll", failing: per == null ? null : per > CALLS_PER_INVERTER_DAY,
             detail: { day, calls, inverters, per_inverter: per, limit: CALLS_PER_INVERTER_DAY } });
  // a job's longest run in the last day against the time to its next start
  for (const j of c.jobs ?? []) {
    // the shorter of its last two gaps, so a schedule with a window (every 3 min, 04:00-05:59) keeps its limit
    const due = lastFire(j.schedule, now), prev = due == null ? null : lastFire(j.schedule, due - 60_000);
    const prev2 = prev == null ? null : lastFire(j.schedule, prev - 60_000);
    if (due == null || prev == null) continue;
    const limit = Math.min((due - prev) / 1000, prev2 == null ? Infinity : (prev - prev2) / 1000, LONGEST_RUN_S);
    out.push({ name: `run-time:${j.job}`, job: j.job, failing: j.max_s > limit,
               detail: { longest_s: j.max_s, limit_s: limit, runs: j.runs } });
  }
  // background edge runs past their next start, or that never ended (killed, hung)
  for (const e of c.edge ?? []) {
    out.push({ name: `edge-run:${e.fn}`, job: e.fn.replace(/:.*/, ""), failing: e.hung > EDGE_HUNG || e.overlaps > EDGE_OVERLAPS,
               detail: { runs: e.runs, longest_s: e.max_s, overlaps: e.overlaps, overlaps_allowed: EDGE_OVERLAPS, never_ended: e.hung, never_ended_allowed: EDGE_HUNG } });
  }
  // SOLAR-870: the inverters polled now against the capacity bar; any timeout or slow or lost poll run
  // in the last day. Not read (before 0430): the state stays
  const cap = c.capacity;
  out.push({ name: "capacity:inverters", job: "poll", failing: cap ? cap.inverters >= CAPACITY_INVERTERS : null,
             detail: cap ? { inverters: cap.inverters, limit: CAPACITY_INVERTERS } : {} });
  out.push({ name: "capacity:slow", job: "poll", failing: cap ? cap.timeouts > 0 || cap.poll_over_50 > 0 || cap.poll_unlogged > 0 : null,
             detail: cap ? { statement_timeouts: cap.timeouts, poll_runs_over_50s: cap.poll_over_50,
                             poll_runs_never_ended: cap.poll_unlogged, longest_poll_s: cap.poll_max_s } : {} });
  // not read (null): the state stays
  out.push({ name: "trend-lag", job: "plant-now", failing: c.trend_lag_s == null ? null : c.trend_lag_s > TREND_LAG_S,
             detail: { oldest_s: c.trend_lag_s, limit_s: TREND_LAG_S } });
  const m = c.midnight;
  out.push({ name: "midnight-build", job: "plant-now", failing: m.behind > 0 || (m.s ?? 0) > MIDNIGHT_RUN_S,
             detail: { run_at: m.at ?? null, run_s: m.s ?? null, limit_s: MIDNIGHT_RUN_S, plants_on_yesterday: m.behind } });
  // growth in the last day against the usual day before it; without a day and a week back, apart, the
  // state stays
  const g = c.growth;
  const days = (a: string, b: string) => (Date.parse(a) - Date.parse(b)) / 86_400_000;
  const dayN = g?.day_at ? days(g.at, g.day_at) : 0, weekN = g?.day_at && g.week_at ? days(g.day_at, g.week_at) : 0;
  if (!g || g.day_db == null || g.week_db == null || !(dayN > 0) || !(weekN > 0)) {
    out.push({ name: "table-growth", job: "admin-snapshot", failing: null, detail: {} });
  } else {
    const sizes = (s: Sizes) => new Map((s ?? []).map((x) => [x.name, x.bytes]));
    const [now_, then, before] = [sizes(g.tables), sizes(g.day_tables), sizes(g.week_tables)];
    const rows = [["database", g.db, g.day_db, g.week_db] as const,
      ...[...now_].filter(([k]) => then.has(k) && before.has(k)).map(([k, v]) => [k, v, then.get(k)!, before.get(k)!] as const)];
    const grew = rows.map(([name, a, b, w]) => ({ name, last_day: Math.round((a - b) / dayN), usual_day: Math.round(Math.max(0, b - w) / weekN) }))
      .filter((x) => x.last_day > GROWTH_MIN_BYTES && x.last_day > GROWTH_TIMES * x.usual_day);
    out.push({ name: "table-growth", job: "admin-snapshot", failing: grew.length > 0, detail: { grew } });
  }
  return out;
}

/** The beat to send: /fail only while the checks' own emails can't go (SOLAR-758). */
export const beatOk = (verdicts: Verdict[]) => !verdicts.some((v) => v.name === "error-mail" && v.failing);

const rpc = async (fn: string, args: Record<string, unknown> = {}) => {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data;
};

if (import.meta.main) serve("job-check", async (req) => {
  const denied = denyUnlessServer(req);
  if (denied) return denied;
  // SOLAR-871: the cron call asks for its start offset here (off second 0, where the reader's minute
  // starts), in the background run, so no database backend waits it out as pg_sleep(30) did
  const { wait_s } = (await req.json().catch(() => null) ?? {}) as { wait_s?: unknown };
  if (typeof wait_s === "number" && wait_s > 0) await new Promise((r) => setTimeout(r, Math.min(wait_s, 55) * 1000));
  // first and on its own, so a failing check never keeps the jobs off (0339)
  await rpc("jobs_renew").catch((e) => noteError("jobs_renew", e, { hourly: true }));
  const i = await rpc("job_check_inputs") as Inputs;
  i.signin = await signinMail(Date.parse(i.now));
  i.billing = await rpc("billing_jobs", { p_cmd: "alerts" }).catch((e) => {
    noteError("billing_alerts", e, { hourly: true });
    return null;
  }) as BillingAlert[] | null;
  i.partitions = await rpc("job_check_partitions").catch((e) => {
    noteError("job_check_partitions", e, { hourly: true });
    return null;
  }) as Inputs["partitions"];
  i.history = await rpc("history_jobs", { p_cmd: "stuck" }).catch((e) => {
    noteError("job_check_history", e, { hourly: true });
    return null;
  }) as Inputs["history"];
  i.costs = await rpc("job_check_costs").catch((e) => {
    i.costs_timed_out = isStatementTimeout(e);
    noteError("job_check_costs", e, { hourly: true });
    return null;
  }) as Inputs["costs"];
  i.index_fix = await rpc("job_check_index_fix").catch((e) => {
    noteError("job_check_index_fix", e, { hourly: true });
    return null;
  }) as Inputs["index_fix"];
  i.msg = await rpc("job_check_msg").catch((e) => {
    noteError("job_check_msg", e, { hourly: true });
    return null;
  }) as Inputs["msg"];
  const verdicts = judge(i);
  const changes = verdicts.filter((v) => v.failing != null && v.failing !== (i.checks[v.name]?.failing ?? false));
  if (changes.length) await rpc("job_check_save", { p_changes: changes.map(({ name, failing, detail }) => ({ name, failing, detail })) });
  await heartbeat("job_check", beatOk(verdicts));
  return new Response(JSON.stringify({ changes: changes.map((v) => ({ name: v.name, failing: v.failing })) }),
                      { headers: { "Content-Type": "application/json" } });
});
