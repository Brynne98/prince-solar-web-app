// deno test -A --node-modules-dir=none job-check/judge_test.ts (SOLAR-469, SOLAR-472, 0249)
import { beatOk, judge } from "./index.ts";

const base = { now: "2026-11-10T21:00:00Z", shards: [], jobs: [], vendor: { calls: 0, failed: 0, since: null },
               unset_kinds: [], checks: {} };
const pick = (v: ReturnType<typeof judge>, n: string) => v.find((x) => x.name === n);
const eq = (a: unknown, b: unknown, what: string) => { if (a !== b) throw new Error(`${what}: ${a} !== ${b}`); };

Deno.test("a failed timed call flags call:<fn>; no outcome keeps the state", () => {
  const v = judge({ ...base, calls: [
    { fn: "notify", failing: true, result: "timeout", error: null, last_call: base.now, failed_1h: 1 },
    { fn: "history:queue", failing: null, result: null, error: null, last_call: null, failed_1h: 0 },
  ] });
  eq(pick(v, "call:notify")?.failing, true, "notify");
  eq(pick(v, "call:notify")?.job, "notify", "job");
  eq(pick(v, "call:history:queue")?.failing, null, "history:queue");
});

Deno.test("a call check of a function no longer called clears", () => {
  const v = judge({ ...base, calls: [], checks: { "call:billing": { failing: true, since: base.now } } });
  eq(pick(v, "call:billing")?.failing, false, "billing");
  eq(pick(v, "call:billing")?.job, "billing", "job");
});

Deno.test("sign-in mail: a bounce fails, a clean hour recovers, Infobip silent keeps it", () => {
  eq(pick(judge({ ...base, signin: { DELIVERED: 2, UNDELIVERABLE: 1 } }), "signin-email")?.failing, true, "bounce");
  eq(pick(judge({ ...base, signin: {} }), "signin-email")?.failing, false, "quiet");
  const kept = judge({ ...base, signin: null, checks: { "signin-email": { failing: true, since: base.now } } });
  eq(pick(kept, "signin-email"), undefined, "kept");
});

Deno.test("partitions: under 6 days covered fails, 6 passes, not read keeps the state", () => {
  const v = judge({ ...base, partitions: [{ table: "readings", days: 5 }, { table: "strings", days: 6 }] });
  eq(pick(v, "partitions:readings")?.failing, true, "readings");
  eq(pick(v, "partitions:readings")?.job, "ensure-partitions", "job");
  eq(pick(v, "partitions:strings")?.failing, false, "strings");
  const kept = judge({ ...base, partitions: null, checks: { "partitions:readings": { failing: true, since: base.now } } });
  eq(pick(kept, "partitions:readings"), undefined, "kept");
});

Deno.test("notify workers (0257): both calls watched", () => {
  const v = judge({ ...base, calls: [
    { fn: "notify-email", failing: false, result: null, error: null, last_call: base.now, failed_1h: 0 },
    { fn: "notify-push", failing: true, result: "timeout", error: null, last_call: base.now, failed_1h: 1 },
  ] });
  eq(pick(v, "call:notify-email")?.failing, false, "email call");
  eq(pick(v, "call:notify-push")?.failing, true, "push call");
});

Deno.test("kind not set up (SOLAR-672): one check per channel; unsent rows fail it, none clears; the old checks clear", () => {
  const v = judge({ ...base, unset_kinds: [{ channel: "push", kind: "grid_down", waiting: 2, oldest: base.now }] });
  eq(pick(v, "kind-not-set-up:push")?.failing, true, "push unset");
  eq(pick(v, "kind-not-set-up:push")?.job, "notify-push", "push job");
  eq(pick(v, "kind-not-set-up:email")?.failing, false, "email set up");
  eq(pick(v, "kind-not-set-up:email")?.job, "notify-email", "email job");
  eq(pick(judge(base), "kind-not-set-up:push")?.failing, false, "clear");
  const old = judge({ ...base, checks: { "push-queue": { failing: true, since: base.now }, "email-queue": { failing: true, since: base.now } } });
  eq(pick(old, "push-queue")?.failing, false, "push-queue gone");
  eq(pick(old, "email-queue")?.failing, false, "email-queue gone");
});

Deno.test("message outbox (0261): a lane stuck over 5 min or with expired rows fails; not read keeps", () => {
  const lane = { channel: "push", lane: "urgent", queued: 2, oldest: "2026-11-10T20:54:00Z", expired: 0, n429: 4 };
  const v = judge({ ...base, msg: [lane] });
  eq(pick(v, "msg:push:urgent")?.failing, true, "stuck");
  eq(pick(v, "msg:push:urgent")?.job, "notify-push", "job");
  eq(pick(v, "msg:push:urgent")?.detail.refused_429_last_hour, 4, "429s");
  eq(pick(judge({ ...base, msg: [{ ...lane, oldest: "2026-11-10T20:58:00Z" }] }), "msg:push:urgent")?.failing, false, "fresh");
  eq(pick(judge({ ...base, msg: [{ ...lane, queued: 0, oldest: null, expired: 1 }] }), "msg:push:urgent")?.failing, true, "expired");
  const kept = judge({ ...base, msg: null, checks: { "msg:push:urgent": { failing: true, since: base.now } } });
  eq(pick(kept, "msg:push:urgent"), undefined, "kept");
  const gone = judge({ ...base, msg: [], checks: { "msg:push:urgent": { failing: true, since: base.now } } });
  eq(pick(gone, "msg:push:urgent")?.failing, false, "lane no longer used clears");
  eq(pick(gone, "msg:push:urgent")?.job, "notify-push", "cleared under its worker");
});

Deno.test("message outbox, email lane (0262): its own check under notify-email, 429s shown", () => {
  const lane = { channel: "email", lane: "urgent", queued: 1, oldest: "2026-11-10T20:54:00Z", expired: 0, n429: 3 };
  const v = judge({ ...base, msg: [lane, { ...lane, channel: "push", oldest: null, n429: 0 }] });
  eq(pick(v, "msg:email:urgent")?.job, "notify-email", "job");
  eq(pick(v, "msg:email:urgent")?.failing, true, "stuck");
  eq(pick(v, "msg:email:urgent")?.detail.refused_429_last_hour, 3, "429s");
  eq(pick(v, "msg:push:urgent")?.failing, false, "the push lane apart");
});

Deno.test("reader-watch: more than RECALLS_PER_HOUR re-calls in an hour fail; none or few pass (SOLAR-690)", () => {
  eq(pick(judge({ ...base, reader_recalls: 0 }), "reader-watch")?.failing, false, "none");
  eq(pick(judge({ ...base, reader_recalls: 5 }), "reader-watch")?.failing, false, "five");
  eq(pick(judge({ ...base, reader_recalls: 6 }), "reader-watch")?.failing, true, "six");
  eq(pick(judge(base), "reader-watch"), undefined, "not read");
});

Deno.test("a timed job fails its check only when its next run fails too (SOLAR-711)", () => {
  const job = { job: "billing-delete", schedule: "* * * * *", active: true, last_start: "2026-11-10T20:59:00Z",
                last_end: "2026-11-10T20:59:01Z", message: "boom" };
  eq(pick(judge({ ...base, jobs: [{ ...job, last_status: "failed", prev_status: "succeeded" }] }), "cron:billing-delete")?.failing, null, "once: kept");
  eq(pick(judge({ ...base, jobs: [{ ...job, last_status: "failed", prev_status: "failed" }] }), "cron:billing-delete")?.failing, true, "twice");
  eq(pick(judge({ ...base, jobs: [{ ...job, last_status: "succeeded", prev_status: "failed" }] }), "cron:billing-delete")?.failing, false, "recovered");
  eq(pick(judge({ ...base, jobs: [{ ...job, last_start: "2026-11-10T20:50:00Z", last_status: "succeeded", prev_status: "succeeded" }] }),
     "cron:billing-delete")?.failing, true, "missed: past its limit");
});

Deno.test("a moved schedule's first new fire isn't a miss; two missed fires are (SOLAR-711)", () => {
  // billing-run moved from */5 4-5 to 3-59/5 4-5: its last start 05:55 under the old schedule, the new one's last fire 05:58
  const job = { job: "billing-run", schedule: "3-59/5 4-5 * * *", active: true, last_start: "2026-11-10T05:55:00Z",
                last_status: "succeeded", prev_status: "succeeded", last_end: "2026-11-10T05:55:01Z", message: "" };
  eq(pick(judge({ ...base, now: "2026-11-10T08:22:00Z", jobs: [job] }), "cron:billing-run")?.failing, false, "moved");
  eq(pick(judge({ ...base, now: "2026-11-11T08:22:00Z", jobs: [job] }), "cron:billing-run")?.failing, true, "a day of missed fires");
});

Deno.test("a failing check, of any kind, doesn't fail the beat; its email stuck 15 minutes does (SOLAR-758)", () => {
  const bad = { ...base, billing: [{ kind: "many_switches", ref: "a" }],
                calls: [{ fn: "poll", failing: true, result: "timeout", error: null, last_call: base.now, failed_1h: 2 }] };
  const v = judge({ ...bad, mail_due: "2026-11-10T20:50:00Z" });
  eq(pick(v, "billing:many_switches")?.failing && pick(v, "call:poll")?.failing, true, "both fail");
  eq(beatOk(v), true, "10 min: beats");
  eq(beatOk(judge({ ...bad, mail_due: "2026-11-10T20:44:00Z" })), false, "16 min: /fail");
  const back = judge({ ...bad, mail_due: null, checks: { "error-mail": { failing: true, since: base.now } } });
  eq(beatOk(back), true, "sent: beats again");
  eq(pick(back, "error-mail")?.failing, false, "recovered");
});

Deno.test("each new failed refund or stuck payment is a check of its own, with no reference in its name (SOLAR-759)", () => {
  const a = { kind: "refund_failed", ref: "psh_one", id: "r1" }, b = { kind: "refund_failed", ref: "psh_one", id: "r2" };
  const names = (v: ReturnType<typeof judge>) => v.filter((x) => x.name.startsWith("billing:") && x.failing).map((x) => x.name);
  const one = names(judge({ ...base, billing: [a] }));
  const both = judge({ ...base, billing: [a, b], checks: { [one[0]]: { failing: true, since: base.now } } });
  eq(one.length, 1, "one");
  eq(names(both).length, 2, "the second has its own, though it is of the same payment");
  eq(names(both).includes(one[0]), true, "the first keeps its name");
  eq(/psh|r1|r2/.test(names(both).join().replace(/#[0-9a-f]+/g, "")), false, "no reference");
  const open = { [one[0]]: { failing: true, since: base.now } };
  eq(pick(judge({ ...base, billing: [], checks: open }), one[0])?.failing, false, "cleared");
  eq(pick(judge({ ...base, billing: null, checks: open }), one[0]), undefined, "not read: kept");
  for (const kind of ["refund_pending", "refund_held", "attempt_pending", "event_unprocessed", "offer_over_cap", "job_quiet"]) {
    eq(names(judge({ ...base, billing: [{ kind, ref: "a" }, { kind, ref: "b" }] })).length, 2, kind);
  }
});

Deno.test("SOLAR-1014 pending refund keeps one check through repeated reads and clears on settlement", () => {
  const hit = { kind: "refund_pending", ref: "psh_one", id: "r1" };
  const billing = [hit];
  const first = judge({ ...base, billing }).filter(x => x.name.startsWith("billing:refund_pending#"));
  eq(first.length, 1, "one alert");
  const name = first[0].name;
  const checks = { [name]: { failing: true, since: base.now } };
  eq(pick(judge({ ...base, billing, checks }), name)?.failing, true, "same check");
  eq(pick(judge({ ...base, billing: null, checks }), name), undefined, "no read keeps state");
  eq(pick(judge({ ...base, billing: [], checks }), name)?.failing, false, "resolved");
});

// SOLAR-794 C: cost and timing
const costs = (o: Record<string, unknown> = {}) => ({
  calls: { day: "2026-11-09", calls: 30_000, inverters: 6 },
  jobs: [{ job: "plant-now", schedule: "* * * * *", runs: 1440, max_s: 15 }, { job: "blocks-nightly", schedule: "23 3 * * *", runs: 1, max_s: 32 }],
  trend_lag_s: 297,
  capacity: { inverters: 6, timeouts: 0, poll_over_50: 0, poll_unlogged: 0, poll_max_s: 31.1 },
  midnight: { at: "2026-11-09T22:00:00Z", s: 2.4, behind: 0 },
  growth: { at: "2026-11-10T20:00:00Z", db: 1_400e6, tables: [{ name: "public.readings", bytes: 344e6 }],
            day_at: "2026-11-09T20:00:00Z", day_db: 1_390e6, day_tables: [{ name: "public.readings", bytes: 340e6 }],
            week_at: "2026-11-03T20:00:00Z", week_db: 1_330e6, week_tables: [{ name: "public.readings", bytes: 316e6 }] },
  ...o,
});
const C = ["calls-per-inverter", "run-time:plant-now", "run-time:blocks-nightly", "trend-lag", "midnight-build", "table-growth",
           "capacity:inverters", "capacity:slow"];

Deno.test("costs: today's live figures pass every check", () => {
  const v = judge({ ...base, costs: costs() } as any);
  for (const n of C) eq(pick(v, n)?.failing, false, n);
});

Deno.test("costs: each broken figure fails its own check only", () => {
  const broke: [string, Record<string, unknown>][] = [
    ["calls-per-inverter", { calls: { day: "2026-11-09", calls: 6 * 7_201, inverters: 6 } }],
    ["run-time:plant-now", { jobs: [{ job: "plant-now", schedule: "* * * * *", runs: 1440, max_s: 61 }, { job: "blocks-nightly", schedule: "23 3 * * *", runs: 1, max_s: 32 }] }],
    ["run-time:blocks-nightly", { jobs: [{ job: "plant-now", schedule: "* * * * *", runs: 1440, max_s: 15 }, { job: "blocks-nightly", schedule: "23 3 * * *", runs: 1, max_s: 601 }] }],
    ["trend-lag", { trend_lag_s: 901 }],
    ["midnight-build", { midnight: { at: "2026-11-09T22:00:00Z", s: 31, behind: 0 } }],
    ["midnight-build", { midnight: { behind: 1 } }],
    ["table-growth", { growth: { ...costs().growth, db: 1_390e6 + 60e6 } }],
    ["capacity:inverters", { capacity: { ...costs().capacity, inverters: 640 } }],
    ["capacity:slow", { capacity: { ...costs().capacity, timeouts: 1 } }],
    ["capacity:slow", { capacity: { ...costs().capacity, poll_over_50: 1, poll_max_s: 50.2 } }],
    ["capacity:slow", { capacity: { ...costs().capacity, poll_unlogged: 1 } }],
  ];
  for (const [name, o] of broke) {
    const v = judge({ ...base, costs: costs(o) } as any);
    for (const n of C) eq(pick(v, n)?.failing, n === name, `${name} broken: ${n}`);
  }
});

Deno.test("costs: what is not read or not yet kept keeps its state; a windowed schedule keeps its limit", () => {
  eq(pick(judge({ ...base, costs: costs({ calls: { day: "d", calls: 0, inverters: 0 } }) } as any), "calls-per-inverter")?.failing, null, "no inverters");
  const kept = judge({ ...base, costs: null, checks: { "trend-lag": { failing: true, since: base.now } } } as any);
  eq(pick(kept, "trend-lag"), undefined, "kept");
  eq(pick(judge({ ...base, costs: costs({ growth: { ...costs().growth, week_at: null } }) } as any), "table-growth")?.failing, null, "no week");
  // a week back that is the day back (a gap in the snapshots): not judged, not a pass
  eq(pick(judge({ ...base, costs: costs({ growth: { ...costs().growth, week_at: costs().growth.day_at, week_db: costs().growth.day_db } }) } as any), "table-growth")?.failing, null, "week = day");
  eq(pick(judge({ ...base, costs: costs({ trend_lag_s: null }) } as any), "trend-lag")?.failing, null, "trend lag not read");
  // jobs not read: a failing run-time check stays failing
  eq(pick(judge({ ...base, costs: costs({ jobs: null }), checks: { "run-time:x": { failing: true, since: base.now } } } as any), "run-time:x"), undefined, "run-time kept");
  // a windowed schedule keeps its 3-minute limit at its first fire of the window
  const w = judge({ ...base, now: "2026-11-10T04:02:00Z", costs: costs({ jobs: [{ job: "billing-run", schedule: "1-58/3 4-5 * * *", runs: 40, max_s: 200 }] }) } as any);
  eq(pick(w, "run-time:billing-run")?.failing, true, "window first fire");
});

Deno.test("edge runs (0377): more than EDGE_HUNG unended runs or EDGE_OVERLAPS overlaps fails; not read keeps the state", () => {
  const e = (o: Record<string, unknown>) => ({ fn: "plant-jobs:sync", runs: 1440, max_s: 3.2, overlaps: 0, hung: 0, ...o });
  const at = (x: unknown) => pick(judge({ ...base, costs: costs({ edge: [x] }) } as any), "edge-run:plant-jobs:sync");
  eq(at(e({}))?.failing, false, "healthy");
  eq(at(e({}))?.job, "plant-jobs", "job");
  eq(at(e({ overlaps: 2 }))?.failing, false, "two hiccups");
  eq(at(e({ overlaps: 3 }))?.failing, true, "too slow for its schedule");
  eq(at(e({ hung: 2 }))?.failing, false, "two ends lost");
  eq(at(e({ hung: 3 }))?.failing, true, "never ended");
  const kept = judge({ ...base, costs: costs({ edge: null }), checks: { "edge-run:plant-jobs:sync": { failing: true, since: base.now } } } as any);
  eq(pick(kept, "edge-run:plant-jobs:sync"), undefined, "kept");
});

Deno.test("index-size (SOLAR-855): oversized fails only when no rebuild comes this week; invalid fails; not read keeps", () => {
  const x = (o: Record<string, unknown> = {}, last: Record<string, unknown> | null = null) => ({ idx: "public.ix", bytes: 80e6, rows: 120_000,
    valid: true, oversized: true, open: false, last: last && { started_at: base.now, before_bytes: 80e6, after_bytes: 5e6, message: "REINDEX", ...last }, ...o });
  const f = (e: unknown) => pick(judge({ ...base, index_fix: [e] } as any), "index-size:public.ix")?.failing;
  eq(f(x()), false, "never rebuilt: the fixer takes it");
  eq(f(x({ open: true }, { ended_at: null, ok: null })), false, "rebuilding");
  eq(f(x({}, { ended_at: "2026-11-10T20:00:00Z", ok: false })), true, "rebuild failed");
  eq(f(x({}, { ended_at: "2026-11-08T21:00:00Z", ok: true })), true, "oversized again within the week");
  eq(f(x({}, { ended_at: "2026-11-01T21:00:00Z", ok: true })), false, "a week on: rebuilt again");
  eq(f(x({ oversized: false }, { ended_at: "2026-11-10T20:00:00Z", ok: true })), false, "rebuilt, small");
  eq(f(x({ valid: false, oversized: false })), true, "invalid index left");
  const copy = { idx: "public.ix_ccnew", bytes: 1e6, rows: 120_000, valid: false, oversized: false, open: false, last: null };
  const both = (o: boolean) => pick(judge({ ...base, index_fix: [x({ open: o }, o ? { ended_at: null, ok: null } : null), copy] } as any), "index-size:public.ix_ccnew")?.failing;
  eq(both(true), false, "the rebuild's own invalid copy while it runs");
  eq(both(false), true, "the copy left after the rebuild closed");
  const other = { ...x({ idx: "public.iy", open: true }, { ended_at: null, ok: null }) };
  eq(pick(judge({ ...base, index_fix: [other, copy] } as any), "index-size:public.ix_ccnew")?.failing, true, "another index's rebuild doesn't hide a left copy");
  const open = { "index-size:public.ix": { failing: true, since: base.now } };
  eq(pick(judge({ ...base, index_fix: null, checks: open } as any), "index-size:public.ix"), undefined, "not read: kept");
  eq(pick(judge({ ...base, index_fix: [], checks: open } as any), "index-size:public.ix")?.failing, false, "index gone: cleared");
});

Deno.test("capacity (SOLAR-870): mails at its bar, quiet below it, keeps its state when not read", () => {
  const cap = (o: Record<string, unknown> | null) => judge({ ...base, costs: costs({ capacity: o && { ...costs().capacity, ...o } }) } as any);
  eq(pick(cap({ inverters: 639 }), "capacity:inverters")?.failing, false, "639 inverters");
  eq(pick(cap({ inverters: 640 }), "capacity:inverters")?.failing, true, "640 inverters");
  // the capacity read itself timed out: capacity:slow fails; another failure of it keeps the state
  eq(pick(judge({ ...base, costs: null, costs_timed_out: true } as any), "capacity:slow")?.failing, true, "job_check_costs timed out");
  eq(pick(judge({ ...base, costs: null } as any), "capacity:slow"), undefined, "job_check_costs failed otherwise");
  eq(pick(cap({ poll_max_s: 50 }), "capacity:slow")?.failing, false, "a 50 s poll run, no timeout");
  eq(pick(cap({ timeouts: 1 }), "capacity:slow")?.failing, true, "one statement timeout");
  eq(pick(cap({ poll_over_50: 1, poll_max_s: 50.1 }), "capacity:slow")?.failing, true, "one poll run over 50 s");
  eq(pick(cap({ poll_unlogged: 1 }), "capacity:slow")?.failing, true, "one poll run that never ended");
  eq(pick(cap(null), "capacity:slow")?.failing, null, "not read (before 0430)");
  eq(pick(cap(null), "capacity:inverters")?.failing, null, "not read (before 0430)");
});
