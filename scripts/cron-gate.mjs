#!/usr/bin/env node
// Release gate (SOLAR-703): every pg_cron job's work, once, on a local seed of 500 fake plants,
// under production's time limits: a job's own SQL as postgres with 120 s (the server default), and
// each database call its edge function makes as service_role with 8 s (authenticator's limit, the
// one billing_alerts ran into on production every hour from 27 Nov). The jobs are read from
// private.schedule_jobs(), so a new job with no entry here fails the gate rather than passing it.
// Exit 0: every job ran in time. Exit 1: any did not, or a job has no entry.
//   STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres node scripts/cron-gate.mjs
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';
import { fleet } from '../load-test/v3/fleet.mjs';

const run = (sql, flags = []) => psql(sql, ['-At', ...flags]);
const must = (r, what) => {
  if (r.status !== 0) { console.error(`${what}: ${r.stderr.trim()}`); process.exit(1); }
  return r.stdout;
};

// the seed: 500 logins of one plant and two inverters (lt3), with history: 400 plants hold a day of
// minutes and 30 days of energy, 100 hold none; 100 seats closed two hours ago (half of each), so the
// paths over closed seats and over plants with and without history all run
must(run(fs.readFileSync(path.join(REPO, 'load-test/v3/fleet.sql'), 'utf8')), 'fleet.sql');
must(run('select lt3.clear()'), 'clear');
must(run(`select lt3.load($j$${JSON.stringify(fleet('500'))}$j$::jsonb)`), 'load');
must(run(`
  -- production keeps 5 weeks of day partitions: a plant's "any history?" probe crosses all of them.
  -- The ones made here are listed and dropped at the end, so the schema is as it was.
  create table if not exists lt3.made (name text primary key);
  do $$ declare d date; t text; begin
    for d in select generate_series(current_date - 35, current_date - 1, interval '1 day')::date loop
      foreach t in array array['readings', 'strings'] loop
        if to_regclass(format('public.%s_d%s', t, to_char(d, 'YYYYMMDD'))) is null then
          begin
            execute format('create table public.%I partition of public.%I for values from (%s) to (%s)',
              t || '_d' || to_char(d, 'YYYYMMDD'), t, extract(epoch from d::timestamp)::bigint, extract(epoch from d::timestamp)::bigint + 86400);
            insert into lt3.made values (t || '_d' || to_char(d, 'YYYYMMDD'));
          exception when invalid_object_definition then null;   -- a month partition holds that day already
          end;
        end if;
      end loop;
    end loop;
  end $$;
  set session_replication_role = replica;
  insert into public.readings (ts, sn, plant_id, pv_w)
  select m, i.sn, i.plant_id, 1000 from private.inverters i,
         generate_series(extract(epoch from date_trunc('day', now()) - interval '1 day')::bigint,
                         extract(epoch from date_trunc('day', now()))::bigint - 300, 300) m
   where i.plant_id between 980000001 and 980000400 on conflict do nothing;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w)
  select p.id, m, 1000, 800 from plants.plants p,
         generate_series(extract(epoch from date_trunc('day', now()) - interval '1 day')::bigint,
                         extract(epoch from date_trunc('day', now()))::bigint - 60, 60) m
   where p.id between 980000001 and 980000400 on conflict do nothing;
  -- yesterday's and today's 5-minute blocks, for job_check_costs' inverters read (SOLAR-794 C)
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s)
  select i.plant_id, m, i.sn, 300, 300 from private.inverters i,
         generate_series(extract(epoch from date_trunc('day', now()) - interval '1 day')::bigint,
                         extract(epoch from now())::bigint - 300, 300) m
   where i.plant_id between 980000001 and 980000400 on conflict do nothing;
  insert into public.plant_energy (plant_id, bucket, period, pv_kwh, load_kwh)
  select p.id, 'day', d::date, 20, 18 from plants.plants p,
         generate_series(current_date - 30, current_date - 1, interval '1 day') d
   where p.id between 980000001 and 980000400 on conflict do nothing;
  update billing.seats set closed_at = now() - interval '2 hours', close_reason = 'switched'
   where plant between 980000351 and 980000450 and closed_at is null;
  analyze;`), 'history');

const shards = must(run('select count(*) from private.poll_shards()'), 'shards').trim();
const svc = (sql) => ({ role: 'service_role', timeout: '8s', sql });
// each edge function's database calls, as it makes them (rolled back where they claim work)
const EDGE = {
  // each reader group is its own call with its own 8 s: one step per group, its start mark and one
  // login's save with it (rolled back)
  poll: Array.from({ length: Number(shards) }, (_, g) => svc(`begin;
      select public.poll_run_arrived(extract(epoch from date_trunc('minute', now()))::bigint, ${g}, ${shards});
      select public.poll_run_started(extract(epoch from date_trunc('minute', now()))::bigint, ${g}, ${shards});
      select count(*) from public.poll_jobs_v2(${g}, ${shards});
      select public.poll_commit_v2('{}'::jsonb, (select id from plants.logins where status = 'ok' order by id limit 1),
        extract(epoch from date_trunc('minute', now()))::bigint, '[]', '[]', '[]', '[]', '[]', null, null);
      rollback;`)),
  'plant-jobs:sync': [svc('select count(*) from public.sync_logins()')],
  'history:temps': [svc('select count(*) from public.poll_jobs_v2(0, 1)'),
                    svc(`select count(*) from public.inverters_cached_many(array(select id from plants.logins where status = 'ok'))`)],
  'history:queue': [svc(`begin; select public.history_jobs('take', '{"shard": 0, "shards": 1}'); rollback;`),
                    svc(`select public.history_jobs('next', '{}')`)],
  'history:check': [svc(`begin; select public.history_jobs('check', '{}'); rollback;`)],
  'history:trim': [svc(`select public.history_jobs('trim_plants', '{}')`)],
  'job-check': [svc('begin; select public.jobs_renew(); rollback;'), svc('begin; select public.job_check_inputs(); rollback;'),
                svc(`select public.billing_jobs('alerts', '{}')`), svc('select public.job_check_partitions()'),
                svc('select public.job_check_msg()'), svc('select public.job_check_costs()'),
                svc(`select public.history_jobs('stuck', '{}')`)],
  'notify-email': [svc('begin; select count(*) from public.msg_email_take(100); rollback;')],
  'notify-push': [svc('begin; select count(*) from public.msg_push_take(100); rollback;')],
  'error-alert': [svc('begin; select public.error_mail_take(); rollback;')],
  'billing/run': [svc(`begin; select public.billing_v2('run', '{}'); rollback;`)],
};

const def = must(run(`select pg_get_functiondef('private.schedule_jobs'::regproc)`), 'schedule_jobs');
const jobs = [...def.matchAll(/\('([a-z0-9-]+)',\s*'([^']+)',\s*\$c\$([\s\S]*?)\$c\$\)/g)].map((m) => ({ name: m[1], cmd: m[3] }));
// every job pg_cron is given, read: a definition this pattern misses fails the gate, not passes it
const given = (def.match(/\$c\$/g) ?? []).length / 2;
if (jobs.length < 10 || jobs.length !== given) {
  console.error(`read ${jobs.length} of ${given} jobs from private.schedule_jobs()`); process.exit(1);
}

// a job's own SQL that calls an edge function (reader_watch) runs with the call kept, not sent: a local
// stack has no function URL to call, and the call itself is the edge function's step above
const stubCalls = (sql) => /call_fn|reader_watch|reader_call/.test(sql)
  ? `create or replace function private.call_fn(p_path text, p_body jsonb default '{}', p_timeout_ms int default 55000)
       returns bigint language sql as $f$ select 1::bigint $f$; ${sql}`
  : sql;
// a job whose own SQL waits for its second: its work at that second (the minute loop's looks are reader_watch)
const OWN = {
  'reader-watch': `select private.reader_watch(date_trunc('minute', now()) + interval '9 seconds')`,
  // the reader's calls at 50 s for the next minute (SOLAR-711)
  reader: `select private.reader_call(date_trunc('minute', now()) + interval '1 minute')`,
};
const later = [];
// No cron call may hold pg_net's queue (SOLAR-690): every job reaches its edge function through
// private.call_fn, which asks for an answer at once and waits at most 5 s. A job that posts any other way,
// or a call_fn that no longer does both, fails the gate. (load-test/v3/hold-check.mjs measures it live.)
const noComments = (sql) => sql.replace(/--[^\n]*/g, '');
const callFn = noComments(must(run(`select pg_get_functiondef('private.call_fn'::regproc)`), 'call_fn'));
const HOLD_S = 5;
if (!/least\(p_timeout_ms, (\d+)\)/.test(callFn) || Number(callFn.match(/least\(p_timeout_ms, (\d+)\)/)[1]) > HOLD_S * 1000
    || !/'x-run-background', '1'/.test(callFn)) {
  console.log(`FAIL  private.call_fn: must ask for an answer at once and wait at most ${HOLD_S} s`); process.exitCode = 1;
}
// no job, and no function anywhere, posts to pg_net except call_fn
for (const j of jobs) if (/net\.http_(post|get)/.test(j.cmd)) { console.log(`FAIL  ${j.name}: calls pg_net directly, not through call_fn`); process.exitCode = 1; }
const direct = must(run(`select string_agg(p.oid::regprocedure::text, ', ') from pg_proc p
  where p.prosrc ~ 'net\\.http_(post|get)' and p.oid <> 'private.call_fn'::regproc
    and p.pronamespace::regnamespace::text not in ('net', 'pg_catalog', 'extensions', 'supabase_functions')`), 'direct').trim();
for (const f of direct ? direct.split(', ') : []) {
  if (/net\.http_(post|get)/.test(noComments(must(run(`select prosrc from pg_proc where oid = '${f}'::regprocedure`), f)))) {
    console.log(`FAIL  ${f}: calls pg_net directly, not through call_fn`); process.exitCode = 1;
  }
}
const hasCron = must(run(`select to_regclass('cron.job_run_details') is not null`), 'cron').trim() === 't';
let failed = 0;
for (const j of jobs) {
  const fn = [...j.cmd.matchAll(/call_fn\('([^']+)', (?:'(\{[^']*\})'|jsonb_build_object\((?:'task', '([a-z]+)')?)/g)];
  // pg_cron's own log and pg_net live in production only; a local stack has neither
  if (!fn.length && /\b(cron|net)\./.test(j.cmd) && !hasCron) { console.log(`skip  ${j.name}: pg_cron's own table, not on a local stack`); continue; }
  // the job's own SQL first (with a call to an edge function kept, not sent), then that function's calls.
  // Rolled back, so one job does not change what the next measures (billing-delete purging the plants
  // the alerts then had no need to check); a procedure that commits runs as itself, after the rest.
  const sql = OWN[j.name] ?? j.cmd.replace(/select pg_sleep\(\d+\);\s*/, '');
  if (/^\s*call\b/i.test(sql)) { later.push({ name: j.name, sql }); continue; }
  const own = { role: 'postgres', timeout: '120s', sql: `begin; ${stubCalls(sql)}; rollback;` };
  const steps = [own, ...fn.flatMap((m) => {
    const task = m[3] ?? (m[2] ? JSON.parse(m[2]).task : undefined);
    const key = task ? `${m[1]}:${task}` : m[1];
    return EDGE[key] ?? [{ missing: key }];
  })];
  for (const s of steps) {
    if (s.missing) { failed++; console.log(`FAIL  ${j.name}: no gate entry for ${s.missing}`); continue; }
    const t0 = Date.now();
    const r = run(`set statement_timeout = '${s.timeout}'; set role ${s.role}; ${s.sql}`);
    const ms = Date.now() - t0;
    if (r.status === 0) console.log(`ok    ${j.name} (${s.role}, ${s.timeout}): ${ms} ms`);
    else { failed++; console.log(`FAIL  ${j.name} (${s.role}, ${s.timeout}): ${ms} ms: ${r.stderr.trim().split('\n')[0]}`); }
  }
}
for (const l of later) {
  const t0 = Date.now();
  const r = run(`set statement_timeout = '120s'; ${l.sql}`);
  const ms = Date.now() - t0;
  if (r.status === 0) console.log(`ok    ${l.name} (postgres, 120s, commits): ${ms} ms`);
  else { failed++; console.log(`FAIL  ${l.name} (postgres, 120s, commits): ${ms} ms: ${r.stderr.trim().split('\n')[0]}`); }
}
must(run('select lt3.clear()'), 'clear');
must(run('delete from plants.inverter_5m where plant_id between 980000001 and 980000500'), 'blocks');
must(run(`do $$ declare n text; begin
  for n in select name from lt3.made loop execute format('drop table if exists public.%I', n); end loop;
  drop table lt3.made;
end $$;`), 'drop the day partitions made');
console.log(`${jobs.length} cron jobs on 500 plants (${shards} reader groups): ${failed ? failed + ' failed' : 'all in time'}${process.exitCode ? '; call_fn rule broken (above)' : ''}`);
process.exit(failed || process.exitCode ? 1 : 0);
