// `job-check` (SOLAR-428): every 5 minutes from pg_cron (0180). Reads job_check_inputs(),
// judges each check, saves the ones whose state flipped and sends PostHog
// job_check_failed / job_check_recovered for them, distinct id edge:<job>. Each run also
// sends job_check_ran, so a PostHog alert hears when the check itself stops.
import { heartbeat } from "../_shared/heartbeat.ts";
import { db } from "../_shared/db.ts";
import { denyUnlessServer } from "../_shared/server.ts";
import { noteError, serve, track } from "../_shared/errors.ts";

type Job = { job: string; schedule: string; active: boolean; last_start: string | null; last_status: string | null; last_end: string | null; message: string };
type Inputs = {
  now: string;
  shards: { shard: number; last_at: string | null }[];
  jobs: Job[];
  calls?: Call[];
  vendor: { calls: number; failed: number; since: string | null };
  email: { waiting: number; oldest_due: string | null };
  checks: Record<string, { failing: boolean; since: string }>;
  signin?: Record<string, number> | null;
  /** billing.alerts() (0246); null when it could not be read */
  billing?: BillingAlert[] | null;
  /** job_check_partitions() (0249): whole UTC days from today each table covers; null when not read */
  partitions?: { table: string; days: number }[] | null;
  /** job_check_push() (0257): pop-ups due over 5 minutes and not sent; null when not read */
  push?: { waiting: number; oldest: string | null } | null;
  /** job_check_msg() (0261): per outbox channel and lane in use; null when not read */
  msg?: MsgLane[] | null;
  /** history.stuck() (SOLAR-686 H10): the History queue stopped; null when not read */
  history?: { waiting: number; last_step_at: string | null; stuck: boolean } | null;
  /** reader groups reader_watch called again in the last hour (SOLAR-690) */
  reader_recalls?: number;
};
// more re-calls than this in an hour: the cause of the late starts is back (SOLAR-690)
export const RECALLS_PER_HOUR = 5;
type MsgLane = { channel: string; lane: string; queued: number; oldest: string | null; expired: number; n429: number };
// An outbox row queued longer than this, or any that expired in the last hour, fails its lane.
export const MSG_STUCK_MS = 5 * 60_000;
type BillingAlert = { kind: string; ref: string } & Record<string, unknown>;
// Every kind billing.alerts() can list, so each one also recovers when its list empties.
export const BILLING_ALERTS = ["attempt_pending", "refund_failed", "outbox_backlog", "history_unprotected",
  "many_switches", "job_quiet"];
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
    const missed = due != null && j.last_start != null && Date.parse(j.last_start) < due - 30_000;
    const failed = j.last_status === "failed";
    out.push({ name: `cron:${j.job}`, job: j.job, failing: failed || missed,
               detail: { reason: failed ? "failed" : missed ? "missed" : null, schedule: j.schedule,
                         last_start: j.last_start, ...(failed ? { message: j.message } : {}),
                         ...(missed ? { due: new Date(due!).toISOString() } : {}) } });
  }
  // A timed call that failed or timed out (SOLAR-472). null: no answered call yet, keep the state.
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
  out.push({ name: "email-queue", job: "notify-email", failing: i.email.waiting > 0,
             detail: { waiting: i.email.waiting, oldest_due: i.email.oldest_due } });
  // notify-push answering but sending nothing (SOLAR-645). Not read (null) keeps the state.
  if (i.push) {
    out.push({ name: "push-queue", job: "notify-push", failing: i.push.waiting > 0,
               detail: { waiting: i.push.waiting, oldest: i.push.oldest } });
  }
  // Message outbox (SOLAR-645): one check per channel and lane. Not read (null) keeps the state.
  for (const m of i.msg ?? []) {
    const stuck = m.oldest != null && Date.parse(i.now) - Date.parse(m.oldest) > MSG_STUCK_MS;
    out.push({ name: `msg:${m.channel}:${m.lane}`, job: m.channel === "push" ? "notify-push" : "notify-email",
               failing: stuck || m.expired > 0,
               detail: { queued: m.queued, oldest: m.oldest, expired_last_hour: m.expired, refused_429_last_hour: m.n429 } });
  }
  // Billing (SOLAR-641): one check per alert kind. Not read (i.billing null) keeps the state.
  if (i.billing) {
    for (const kind of BILLING_ALERTS) {
      const hits = i.billing.filter((a) => a.kind === kind);
      out.push({ name: `billing:${kind}`, job: "billing", failing: hits.length > 0,
                 detail: { count: hits.length, first: hits.slice(0, 5) } });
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
  // A failing check whose shard or job is gone (fewer shards, job unscheduled) clears.
  for (const [name, c] of Object.entries(i.checks)) {
    if (c.failing && name !== "signin-email" && name !== "push-queue" && name !== "history-queue" && !(name.startsWith("msg:") && !i.msg) && !name.startsWith("billing:") && !name.startsWith("partitions:") && !out.some((v) => v.name === name)) {
      const job = name.startsWith("poll:") ? "poll" : name.startsWith("msg:push:") ? "notify-push"
        : name.startsWith("msg:") ? "notify-email" : name.replace(/^(cron|call):/, "");
      out.push({ name, job, failing: false, detail: { gone: true } });
    }
  }
  return out;
}

const rpc = async (fn: string, args: Record<string, unknown> = {}) => {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data;
};

if (import.meta.main) serve("job-check", async (req) => {
  const denied = denyUnlessServer(req);
  if (denied) return denied;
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
  i.push = await rpc("job_check_push").catch((e) => {
    noteError("job_check_push", e, { hourly: true });
    return null;
  }) as Inputs["push"];
  i.history = await rpc("history_jobs", { p_cmd: "stuck" }).catch((e) => {
    noteError("job_check_history", e, { hourly: true });
    return null;
  }) as Inputs["history"];
  i.msg = await rpc("job_check_msg").catch((e) => {
    noteError("job_check_msg", e, { hourly: true });
    return null;
  }) as Inputs["msg"];
  const verdicts = judge(i);
  const changes = verdicts.filter((v) => v.failing != null && v.failing !== (i.checks[v.name]?.failing ?? false));
  if (changes.length) await rpc("job_check_save", { p_changes: changes.map(({ name, failing, detail }) => ({ name, failing, detail })) });
  const at = i.now;
  await Promise.all([
    ...changes.map((v) => {
      const since = i.checks[v.name]?.since;
      return v.failing
        ? track("job_check_failed", `edge:${v.job}`, `${v.name}:${at}`, at, { check: v.name, job: v.job, ...v.detail, $process_person_profile: false })
        : track("job_check_recovered", `edge:${v.job}`, `${v.name}:${at}`, at, {
            check: v.name, job: v.job, ...v.detail, $process_person_profile: false,
            minutes_down: since ? Math.round((Date.parse(at) - Date.parse(since)) / 60_000) : null });
    }),
    track("job_check_ran", "edge:job-check", `ran:${at.slice(0, 16)}`, at, {
      failing: verdicts.filter((v) => v.failing ?? i.checks[v.name]?.failing).map((v) => v.name),
      $process_person_profile: false }),
  ]);
  // F12: a check failing now pages through job-check's heartbeat; no beat at all pages too
  // a check not judged this run (its input failed to read) keeps its stored state
  const judged = new Set(verdicts.map((v) => v.name));
  const failing = verdicts.some((v) => v.failing ?? i.checks[v.name]?.failing)
    || Object.entries(i.checks).some(([n, c]) => !judged.has(n) && c?.failing);
  await heartbeat("job_check", !failing);
  return new Response(JSON.stringify({ changes: changes.map((v) => ({ name: v.name, failing: v.failing })) }),
                      { headers: { "Content-Type": "application/json" } });
});
