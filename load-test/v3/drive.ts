// Poller v3 load test driver (SOLAR-656). LOCAL stack only. Plays pg_cron: each minute it
// posts today's poll shards, as 0181's cron job does. The edge lanes it also drove were
// dropped on 2026-11-25 (results in results-2026-11-25.jsonl, code in git history before
// the drop). It records the plants due each minute
// (lt3.expected), samples database connections every second and the edge container's CPU
// every minute, runs the scenario's steps, and prints one JSON result at the end.
//
//   npx deno@2.5.6 run -A --node-modules-dir=none load-test/v3/drive.ts '<json options>'
//   options: {label, minutes, db, api, key, mock, edge_container, history (post History's queue
//             groups each minute too, SOLAR-686 H26),
//             warm (first minutes left out of the counts, default 1: a new fleet reads its
//             inverter lists then), steps: [{minute, knobs?, sql?, stall_s?, post?}]}
//   SOLAR-790 additions (each optional):
//     fn: {poll, history, ...}   function URLs when each runs on its own (npx deno), not behind api
//     app: {rest, key_file, users}   open apps reading through PostgREST (app.ts), the fleet's own
//             users, from the end of warm-up to the last minute; key_file holds the stack's oct key
//     rest_admin: PostgREST's admin URL: pool waiting/available/timeouts sampled every second
//     db_container: the database's container: memory, swap and pages swapped in, each minute
//     jobs: [{sql | fn+body, second, every?}]   pg_cron's jobs, played at that second of each
//             (every-th) minute: sql on its own connection, fn as a call to that function; timed
//     post (a step): {fn, body, n?}   one call (or n at once) to a function at that minute
//   steps run at the start of their minute (0 = the first minute); sql runs on its own
//   connection; stall_s holds an exclusive lock on plants.plant_5m and readings that long.
import postgres from "npm:postgres@3.4.5";
import { runApps, summary } from "./app.ts";

const o = JSON.parse(Deno.args[0] ?? "{}");
const sql = postgres(o.db, { max: 3, onnotice: () => {} });
const sleep = (ms: number) => new Promise((r) => setTimeout(r, Math.max(0, ms)));
const mock = (path: string, body?: unknown) =>
  fetch(`${o.mock}${path}`, body ? { method: "POST", body: JSON.stringify(body) } : {}).then((r) => r.json());

async function cpuUsec(): Promise<number> {
  if (!o.edge_container) return 0;
  const out = await new Deno.Command("docker", { args: ["exec", o.edge_container, "cat", "/sys/fs/cgroup/cpu.stat"] }).output();
  return Number(/usage_usec (\d+)/.exec(new TextDecoder().decode(out.stdout))?.[1] ?? 0);
}

const first = Math.floor(Date.now() / 60000) * 60 + 60;   // the next whole minute
let peakConn = 0, peakActive = 0;
const conns: number[] = [];
let sampling = true;
const sampler = (async () => {
  while (sampling) {
    const [r] = await sql`select count(*)::int as n, count(*) filter (where state = 'active')::int as a
                            from pg_stat_activity where datname = 'postgres' and backend_type = 'client backend'`;
    peakConn = Math.max(peakConn, r.n); peakActive = Math.max(peakActive, r.a); conns.push(r.n);
    await sleep(1000);
  }
})();

const fnUrl = (name: string) => o.fn?.[name] ?? `${o.api}/functions/v1/${name}`;
const headers = { Authorization: `Bearer ${o.key}`, "Content-Type": "application/json" };

// PostgREST's pool, every second (SOLAR-790)
const pool = { waiting_max: 0, available_min: null as number | null, timeouts0: null as number | null, timeouts: 0, samples: 0 };
const metric = (t: string, k: string) => Number(new RegExp(`^${k}(?:\\{[^}]*\\})? (\\S+)`, "m").exec(t)?.[1] ?? NaN);
const poolSampler = o.rest_admin ? (async () => {
  while (sampling) {
    try {
      const t = await (await fetch(`${o.rest_admin}/metrics`, { signal: AbortSignal.timeout(2000) })).text();
      const w = metric(t, "pgrst_db_pool_waiting"), a = metric(t, "pgrst_db_pool_available"), to = metric(t, "pgrst_db_pool_timeouts_total");
      pool.waiting_max = Math.max(pool.waiting_max, w || 0);
      if (!Number.isNaN(a)) pool.available_min = pool.available_min === null ? a : Math.min(pool.available_min, a);
      if (!Number.isNaN(to)) { pool.timeouts0 ??= to; pool.timeouts = to - pool.timeouts0; }
      pool.samples++;
    } catch { /* a missed sample */ }
    await sleep(1000);
  }
})() : null;

// the database container's memory, each minute (SOLAR-790)
async function dbMem() {
  if (!o.db_container) return null;
  const out = await new Deno.Command("docker", { args: ["exec", o.db_container, "sh", "-c",
    "cat /sys/fs/cgroup/memory.current /sys/fs/cgroup/memory.swap.current; grep -E '^(pswpin|pgmajfault) ' /sys/fs/cgroup/memory.stat"] }).output();
  const [cur, swap, ...rest] = new TextDecoder().decode(out.stdout).trim().split("\n");
  const st = Object.fromEntries(rest.map((l) => l.split(" ")).map(([k, v]) => [k, Number(v)]));
  return { mb: Math.round(Number(cur) / 1048576), swap_mb: Math.round(Number(swap) / 1048576), pswpin: st.pswpin ?? 0, pgmajfault: st.pgmajfault ?? 0 };
}
const mem: { ts: number; mb: number; swap_mb: number; pswpin: number; pgmajfault: number }[] = [];

// pg_cron's database jobs, timed (SOLAR-790)
const jobRuns: { sql: string; ts: number; ms: number; error?: string }[] = [];
const jobSql = o.jobs?.some((j: any) => j.sql) ? postgres(o.db, { max: o.jobs.length, onnotice: () => {} }) : null;

const posts: Promise<unknown>[] = [];
const perMinute: { ts: number; mode: string; cpu_ms: number; calls: number }[] = [];
await sleep(first * 1000 - Date.now() - 1500);
await mock("/__stats?reset=1");
let cpu0 = await cpuUsec(), calls0 = 0;
const appRun = o.app ? (async () => {
  const users = (await sql`select u.id::text as sub, min(lp.plant)::bigint as plant
                             from auth.users u join plants.logins l on l.user_id = u.id
                             join plants.login_plants lp on lp.login = l.id and lp.gone_at is null
                            where u.email like '%@lt3.invalid' group by u.id order by u.id limit ${o.app.users ?? 500}`)
    .map((r) => ({ sub: r.sub, plant: Number(r.plant) }));
  const k = (await Deno.readTextFile(o.app.key_file)).trim();
  return runApps({ rest: o.app.rest, key_b64url: k, users, from_ms: (first + (o.warm ?? 1) * 60) * 1000, to_ms: (first + o.minutes * 60) * 1000 });
})() : null;
for (let m = 0; m < o.minutes; m++) {
  const ts = first + m * 60;
  // a minute's steps run just before its boundary (a stall holds its lock before the shards go)
  await sleep(ts * 1000 - 300 - Date.now());
  for (const s of (o.steps ?? []).filter((s: any) => s.minute === m)) {
    if (s.knobs) await mock("/__knobs", s.knobs);
    if (s.post) for (let i = 0; i < (s.post.n ?? 1); i++) {
      posts.push(fetch(fnUrl(s.post.fn), { method: "POST", headers, body: JSON.stringify(s.post.body ?? {}), signal: AbortSignal.timeout(60000) })
        .then((r) => r.text()).catch(() => {}));
    }
    if (s.sql) await sql.unsafe(s.sql);
    if (s.stall_s) {
      let held!: () => void;
      const locked = new Promise<void>((r) => { held = r; });
      posts.push(sql.begin(async (tx) => {
        await tx`lock table plants.plant_5m, public.readings in access exclusive mode`;
        held();
        await sleep(s.stall_s * 1000);
      }));
      await locked;
    }
  }
  await sleep(ts * 1000 - Date.now());
  for (const j of o.jobs ?? []) {
    if (m % (j.every ?? 1) !== 0) continue;
    posts.push(sleep(ts * 1000 + j.second * 1000 - Date.now()).then(async () => {
      const t0 = performance.now(), name = j.sql ?? `fn ${j.fn}`;
      try {
        if (j.sql) await jobSql!.unsafe(j.sql);
        else {
          const r = await fetch(fnUrl(j.fn), { method: "POST", headers, body: JSON.stringify(j.body ?? {}), signal: AbortSignal.timeout(55000) });
          const t = await r.text();
          if (!r.ok) throw new Error(`${r.status} ${t.slice(0, 120)}`);
        }
        jobRuns.push({ sql: name, ts, ms: performance.now() - t0 });
      } catch (e) { jobRuns.push({ sql: name, ts, ms: performance.now() - t0, error: String(e).slice(0, 200) }); }
    }));
  }
  const mm = await dbMem();
  if (mm) mem.push({ ts, ...mm });
  const shards = await sql`select * from private.poll_shards()`;
  for (const s of shards) {
    posts.push(fetch(fnUrl("poll"), { method: "POST", headers,
      body: JSON.stringify({ shard: s.shard, shards: s.shards, delay_ms: s.delay_ms }), signal: AbortSignal.timeout(55000) })
      .then((r) => r.text()).catch(() => {}));
  }
  if (o.history) {
    for (const s of await sql`select * from history.shards()`) {
      posts.push(fetch(fnUrl("history"), { method: "POST", headers,
        body: JSON.stringify({ task: "queue", shard: s.shard, shards: s.shards }), signal: AbortSignal.timeout(60000) })
        .then((r) => r.text()).catch(() => {}));
    }
  }
  // the plants due this minute, as the routes stand now
  await sql`insert into lt3.expected (ts, plant_id, read_second)
            select ${ts}, plant_id, read_second from public.poll_routes(array(select generate_series(0, 59)), now())
            on conflict do nothing`;
  const cpu = await cpuUsec();
  const st = await mock("/__stats");
  perMinute.push({ ts, mode: "edge", cpu_ms: Math.round((cpu - cpu0) / 1000), calls: st.calls - calls0 });
  cpu0 = cpu; calls0 = st.calls;
}
// let the last minute's reads and saves finish (50 s deadline + saves)
await sleep(first * 1000 + o.minutes * 60000 + 75000 - Date.now());
const cpuEnd = await cpuUsec();
const stEnd = await mock("/__stats");
perMinute.push({ ts: first + o.minutes * 60, mode: "drain", cpu_ms: Math.round((cpuEnd - cpu0) / 1000), calls: stEnd.calls - calls0 });
sampling = false;
await sampler;
await poolSampler;
await Promise.allSettled(posts);
const appCalls = appRun ? await appRun : null;
const memEnd = await dbMem();
if (memEnd) mem.push({ ts: first + o.minutes * 60 + 75, ...memEnd });

const last = first + (o.minutes - 1) * 60;
const from = first + (o.warm ?? 1) * 60;
// the reader's own rows only: a minute an import filled is still a minute the reader missed (H26)
const lost = await sql`select * from lt3.lost_reader(${from}, ${last})`;
const exp = lost.reduce((n, r) => n + Number(r.expected), 0), lst = lost.reduce((n, r) => n + Number(r.lost), 0);
// second-to-save: a shard read starts at its delay
const save = await sql`
  with l as (
    select r.minute, r.shard, x->>'second' as second, (x->>'commit_ms')::int as commit_ms,
           extract(epoch from r.scheduled_at - r.minute) * 1000 as delay_ms
      from private.poll_runs r, jsonb_array_elements(r.logins) x
     where r.minute between to_timestamp(${from}) and to_timestamp(${last}) and x ? 'commit_ms' and x->>'commit_ms' is not null)
  select count(*)::int as n,
         percentile_cont(0.5) within group (order by commit_ms - coalesce(second::int * 1000, delay_ms)) as p50,
         percentile_cont(0.95) within group (order by commit_ms - coalesce(second::int * 1000, delay_ms)) as p95,
         max(commit_ms - coalesce(second::int * 1000, delay_ms)) as max
    from l`;
const runErr = await sql`select coalesce(error, '') as error, count(*)::int as n from private.poll_runs
                          where minute between to_timestamp(${first}) and to_timestamp(${last}) and error is not null group by 1`;
const cpuMs = perMinute.reduce((n, m) => n + m.cpu_ms, 0);
const result = {
  label: o.label, minutes: o.minutes, first,
  plant_minutes: exp, lost: lst, lost_pct: exp ? Math.round(lst / exp * 10000) / 100 : null,
  lost_by_minute: lost.filter((r) => Number(r.lost) > 0).map((r) => [(Number(r.ts) - first) / 60, Number(r.lost)]),
  save_s: { n: save[0].n, p50: save[0].p50 / 1000, p95: save[0].p95 / 1000, max: save[0].max / 1000 },
  db_connections: { peak: peakConn, peak_active: peakActive },
  sunsynk: { calls: stEnd.calls, per_s: Math.round(stEnd.calls / stEnd.seconds), peak_in_flight: stEnd.peak, results: stEnd.results },
  cpu: { total_ms: cpuMs, per_call_ms: stEnd.calls ? Math.round(cpuMs / stEnd.calls * 100) / 100 : null,
         per_minute_ms: perMinute.map((m) => m.cpu_ms) },
  run_errors: runErr,
  history: o.history ? (await sql`select lt3.history_result(to_timestamp(${first}), to_timestamp(${last + 60})) as r`)[0].r : null,
  app: appCalls ? summary(appCalls) : null,
  pool: o.rest_admin ? { waiting_max: pool.waiting_max, available_min: pool.available_min, timeouts: pool.timeouts, samples: pool.samples } : null,
  db_memory: mem.length ? { peak_mb: Math.max(...mem.map((x) => x.mb)), peak_swap_mb: Math.max(...mem.map((x) => x.swap_mb)),
                            pages_swapped_in: mem.at(-1)!.pswpin - mem[0].pswpin, major_faults: mem.at(-1)!.pgmajfault - mem[0].pgmajfault,
                            per_minute: mem.map((x) => [(x.ts - first) / 60, x.mb, x.swap_mb, x.pswpin - mem[0].pswpin]) } : null,
  jobs: o.jobs?.length ? Object.fromEntries(o.jobs.map((j: any) => {
    const name = j.sql ?? `fn ${j.fn}`;
    const r = jobRuns.filter((x) => x.sql === name), ms = r.map((x) => x.ms).sort((a, b) => a - b);
    return [name.slice(0, 60), { n: r.length, p50: Math.round(ms[Math.floor(ms.length / 2)] ?? 0), max: Math.round(ms.at(-1) ?? 0),
                                   errors: r.filter((x) => x.error).map((x) => x.error).slice(0, 3) }];
  })) : null,
};
console.log(JSON.stringify(result));
await sql.end();
if (jobSql) await jobSql.end();
Deno.exit(0);
