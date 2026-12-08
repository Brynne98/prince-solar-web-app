#!/usr/bin/env node
// SOLAR-790 item 2: private.job_runs_read() (0425) reads only the cron runs since its last call and
// must give job_check_inputs the same last start, last and previous finished status, end and message
// as the full scan of cron.job_run_details did (0234/0306). LOCAL database only (STATE_DB_URL).
// Its own jobs (never due, inactive) and run rows; pg_cron is made for the test when the stack has
// none, and dropped again.
//   1. after each of several waves of runs (some still going, finishing later, out of order), the
//      read matches the full scan for every test job
//   2. a run read again because an older one was still going counts once
//   3. after the old rows are purged, a job keeps its last start and finished runs
//   4. a job gone from pg_cron drops out; run ids started again (a restored copy) read all again
// Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const sql = (q) => psql(q, ['-At', '-v', 'ON_ERROR_STOP=1']);
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };

const hadCron = must(sql("select to_regclass('cron.job') is not null"), 'cron?') === 't';
const JOBS = ['jrt-a', 'jrt-b', 'jrt-c'];
const names = JOBS.map((j) => `'${j}'`).join(',');
function clean() {
  const r = sql(hadCron
    ? `delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname in (${names}));
       select cron.unschedule(jobname) from cron.job where jobname in (${names});
       delete from private.job_runs; delete from private.job_runs_mark;`
    : 'drop extension if exists pg_cron; delete from private.job_runs; delete from private.job_runs_mark;');
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
}
if (!hadCron) must(sql('create extension pg_cron'), 'pg_cron');
clean();
if (!hadCron) must(sql('create extension pg_cron'), 'pg_cron');
for (const j of JOBS) must(sql(`select cron.schedule('${j}', '0 0 1 1 *', 'select 1');
  select cron.alter_job(jobid, active := false) from cron.job where jobname = '${j}'`), `schedule ${j}`);

// the full scan, as job_check_inputs read it before 0425
const full = `with starts as (select r.jobid, max(r.start_time) as last_start from cron.job_run_details r group by r.jobid),
  ends as (select r.jobid, r.status, r.end_time, r.return_message,
                  row_number() over (partition by r.jobid order by r.start_time desc) as rn
             from cron.job_run_details r where r.status in ('succeeded', 'failed'))
  select coalesce(jsonb_agg(jsonb_build_object('job', j.jobname, 'last_start', s.last_start, 'last_status', l.status,
           'prev_status', p.status, 'last_end', l.end_time, 'message', left(regexp_replace(coalesce(l.return_message, ''), '[^\\s"''<>@]+@[^\\s"''<>@]+\\.[a-z]{2,}', '[email]', 'gi'), 200)) order by j.jobname), '[]')
    from cron.job j left join starts s on s.jobid = j.jobid
    left join ends l on l.jobid = j.jobid and l.rn = 1 left join ends p on p.jobid = j.jobid and p.rn = 2
   where j.jobname in (${names})`;
const read = `select coalesce(jsonb_agg(jsonb_build_object('job', x->>'job', 'last_start', (x->>'last_start')::timestamptz,
           'last_status', x->>'last_status', 'prev_status', x->>'prev_status', 'last_end', (x->>'last_end')::timestamptz,
           'message', x->>'message') order by x->>'job'), '[]')
    from jsonb_array_elements(private.job_runs_read()) x where x->>'job' in (${names})`;
const same = (what) => {
  const a = must(sql(full), 'full scan'), b = must(sql(read), 'read');
  check(a === b, what + (a === b ? '' : `\n      full: ${a}\n      read: ${b}`));
};
// a run row; start in minutes past 12:00 on a fixed day
const run = (job, min, status, msg = '') => `insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, return_message, start_time, end_time)
  select (select coalesce(max(runid), 0) + 1 from cron.job_run_details), jobid, 1, 'postgres', 'postgres', 'select 1', '${status}', '${msg}',
         timestamptz '2026-12-08 12:00+00' + make_interval(mins => ${min}),
         ${status === 'running' || status === 'starting' ? 'null' : `timestamptz '2026-12-08 12:00+00' + make_interval(mins => ${min}, secs => 5)`}
    from cron.job where jobname = '${job}';`;
const finish = (job, min, status, msg = '') => `update cron.job_run_details set status = '${status}', return_message = '${msg}',
  end_time = start_time + interval '7 seconds' where jobid = (select jobid from cron.job where jobname = '${job}')
  and start_time = timestamptz '2026-12-08 12:00+00' + make_interval(mins => ${min});`;

same('1a. no runs yet: same as the full scan');
must(sql(run('jrt-a', 1, 'succeeded', 'ok 1') + run('jrt-a', 2, 'failed', 'ERROR: a@b.co broke') + run('jrt-b', 1, 'succeeded')
  + run('jrt-a', 3, 'running') + run('jrt-c', 1, 'starting')), 'wave 1');
same('1b. wave 1 (a: ok, failed, one going; b: ok; c: starting)');
must(sql(run('jrt-b', 2, 'failed', 'ERROR: x') + run('jrt-b', 3, 'failed', 'ERROR: y') + run('jrt-a', 4, 'succeeded', 'ok 4')), 'wave 2');
same('1c. wave 2 (b fails twice; a: a later run ends before the one still going)');
must(sql(finish('jrt-a', 3, 'failed', 'ERROR: late') + finish('jrt-c', 1, 'succeeded', 'c done')), 'wave 3');
same('1d. wave 3 (the run still going ends: it is older than a 4, so a 4 stays last)');
const twice = must(sql(`select count(*) from (select r.jobid, r.last_runid from private.job_runs r where r.last_runid = r.prev_runid) x`), 'dupes');
check(twice === '0', '2. a run read again (the mark held back by a run going) is not both last and previous');
must(sql(run('jrt-c', 5, 'succeeded', 'c 5')), 'wave 4');
same('1e. wave 4, after the mark moved past the finished runs');

// 3. purge: rows older than 12:04 go; the read keeps what it knew
const before = must(sql(read), 'read before purge');
must(sql(`delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname in (${names}))
  and start_time < timestamptz '2026-12-08 12:04+00'`), 'purge');
const after = must(sql(read), 'read after purge');
check(before === after, '3. after a purge, each job keeps its last start and its last two finished runs');

// 4a. a job gone from pg_cron drops out of private.job_runs
must(sql(`select cron.unschedule('jrt-b')`), 'unschedule b');
must(sql(read), 'read');
check(must(sql(`select count(*) from private.job_runs r where not exists (select 1 from cron.job j where j.jobid = r.jobid)`), 'gone') === '0',
  '4a. a job gone from pg_cron drops out');
// 4b. run ids start again under the mark: everything is read again
must(sql(`delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname in (${names}));
  update private.job_runs_mark set runid = runid + 1000000;`), 'reset');
must(sql(run('jrt-a', 9, 'failed', 'ERROR: after restore')), 'after restore');
same('4b. run ids started again: read from the start, same as the full scan');

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
