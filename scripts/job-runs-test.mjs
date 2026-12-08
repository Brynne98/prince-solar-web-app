#!/usr/bin/env node
// SOLAR-790 item 2: private.job_runs_read() (0425) reads only the cron runs since its last call and
// must give job_check_inputs the same last start, last and previous finished status, end and message
// as the full scan of cron.job_run_details did (0234/0306). LOCAL database only (STATE_DB_URL).
// Its own jobs (never due, inactive) and run rows; pg_cron is made for the test when the stack has
// none, and dropped again.
//   1. after each of several waves of runs (some going, finishing later or out of order, no start
//      time, a run going 30 hours, a finished run rewritten), the read matches the full scan
//   2. a run read again counts once
//   3. after old rows are purged (also a job's cached last run), statuses match the full scan, and a job keeps its last start, also
//      after the newest run, read while starting, gets its start time
//   4. a job gone from pg_cron drops out; run ids started again (past or under the highest seen, or past
//      a newest run read while starting) read all again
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
       delete from private.job_runs; delete from private.job_runs_pending; delete from private.job_runs_mark;`
    : 'drop extension if exists pg_cron; delete from private.job_runs; delete from private.job_runs_pending; delete from private.job_runs_mark;');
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
// a run row; start in minutes past a base 2 hours ago (the database's clock); start 'null' = no start time
const BASE = `'${must(sql(`select date_trunc('minute', now()) - interval '2 hours'`), 'base')}'::timestamptz`;   // one base for the whole run
const at = (min) => min === null ? 'null' : `${BASE} + make_interval(mins => ${min})`;
const run = (job, min, status, msg = '') => `insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, return_message, start_time, end_time)
  select (select coalesce(max(runid), 0) + 1 from cron.job_run_details), jobid, 1, 'postgres', 'postgres', 'select 1', '${status}', '${msg}',
         ${at(min)}, ${status === 'running' || status === 'starting' || min === null ? 'null' : `${at(min)} + interval '5 seconds'`}
    from cron.job where jobname = '${job}';`;
const where = (job, min) => `jobid = (select jobid from cron.job where jobname = '${job}') and ${min === null ? 'start_time is null' : `start_time = ${at(min)}`}`;
const finish = (job, min, status, msg = '') => `update cron.job_run_details set status = '${status}', return_message = '${msg}',
  end_time = coalesce(start_time, now()) + interval '7 seconds' where ${where(job, min)};`;

same('1a. no runs yet: same as the full scan');
must(sql(run('jrt-a', 1, 'succeeded', 'ok 1') + run('jrt-a', 2, 'failed', 'ERROR: a@b.co broke') + run('jrt-b', 1, 'succeeded')
  + run('jrt-a', 3, 'running') + run('jrt-c', null, 'starting')), 'wave 1');
same('1b. wave 1 (a: ok, failed, one going; b: ok; c: starting, no start time)');
must(sql(run('jrt-b', 2, 'failed', 'ERROR: x') + run('jrt-b', 3, 'failed', 'ERROR: y') + run('jrt-a', 4, 'succeeded', 'ok 4')), 'wave 2');
same('1c. wave 2 (b fails twice; a: a later run ends before the one still going)');
must(sql(finish('jrt-a', 3, 'failed', 'ERROR: late')), 'wave 3');
same('1d. wave 3 (the run still going ends: it is older than a 4, so a 4 stays last)');
must(sql(finish('jrt-c', null, 'failed', 'server restarted')), 'restart');
same('1e. a restart marks the no-start run failed: it counts first, as in the full scan');
const twice = must(sql(`select count(*) from private.job_runs r where r.last_runid = r.prev_runid`), 'dupes');
check(twice === '0', '2. a run read again counts once (not both last and previous)');
must(sql(run('jrt-c', 5, 'succeeded', 'c 5') + run('jrt-c', -1800, 'running')), 'wave 4');
same('1f. wave 4 (c: a run that started 30 hours ago, still going)');
must(sql(finish('jrt-c', -1800, 'failed', 'ERROR: old')), 'old run ends');
same('1g. the 30-hour run fails: still read (it was seen going)');
must(sql(finish('jrt-c', 5, 'failed', 'ERROR: second statement')), 'rewrite');
same('1h. a finished run rewritten (success, then failed by a later statement): read again');

// 3. purge: runs starting before minute 4 go; statuses as the full scan; a job keeps its last start
const noStart = (j) => j.replace(/"last_start": "[^"]*", |"last_start": null, /g, '');
const beforeB = must(sql(`select last_start from private.job_runs where jobid = (select jobid from cron.job where jobname = 'jrt-b')`), 'b start');
must(sql(`delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname in (${names}))
  and start_time < ${at(4)} and runid < (select max(runid) from cron.job_run_details)`), 'purge');   // live, the newest run is minutes old
const a3 = must(sql(full), 'full'), b3 = must(sql(read), 'read');
check(noStart(a3) === noStart(b3), '3a. after a purge, statuses, ends and messages as the full scan' + (noStart(a3) === noStart(b3) ? '' : `\n      full: ${a3}\n      read: ${b3}`));
check(must(sql(`select last_start from private.job_runs where jobid = (select jobid from cron.job where jobname = 'jrt-b')`), 'b start') === beforeB && beforeB !== '',
  '3b. a job whose runs were all purged keeps its last start');
// 3e. a purged first-ranked run (a restart's failure, no start): the next two are found again
must(sql(`delete from cron.job_run_details where ${where('jrt-c', null)}`), 'purge no-start');
{ const a = must(sql(full), 'full'), b = must(sql(read), 'read');
  check(noStart(a) === noStart(b), '3e. a cached last run purged: last and previous found again, as the full scan' + (noStart(a) === noStart(b) ? '' : `\n      full: ${a}\n      read: ${b}`)); }
// 3c. the newest run is 'starting' (no start time) when read, and gets one later: not a restart
must(sql(run('jrt-a', null, 'starting')), 'starting');
must(sql(read), 'read');
must(sql(`update cron.job_run_details set status = 'running', start_time = ${at(8)} where runid = (select max(runid) from cron.job_run_details)`), 'started');
{ const a = must(sql(full), 'full'), b = must(sql(read), 'read');   // b's kept start aside, as 3a
  check(noStart(a) === noStart(b), '3c. the newest run gets its start time after a read: same as the full scan' + (noStart(a) === noStart(b) ? '' : `\n      full: ${a}\n      read: ${b}`)); }
check(must(sql(`select last_start from private.job_runs where jobid = (select jobid from cron.job where jobname = 'jrt-b')`), 'b start') === beforeB,
  '3d. ... and is not taken for run ids started again (b keeps its last start)');
// 3f. b: an old restart failure (no end, so never purged) and a newer run; the newer one purged:
// its start goes with it, as in the full scan
must(sql(`insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, return_message, start_time, end_time)
  select (select max(runid) + 1 from cron.job_run_details), jobid, 1, 'postgres', 'postgres', 'select 1', 'failed', 'server restarted', ${at(1)}, null
    from cron.job where jobname = 'jrt-b';`
  + run('jrt-b', 7, 'succeeded', 'b 7') + run('jrt-a', 7, 'succeeded', 'a 7')), 'b runs');   // a 7 newest: b 7 goes as a purge, not a restore
must(sql(read), 'read');
must(sql(`delete from cron.job_run_details where ${where('jrt-b', 7)}`), 'purge b 7');
same('3f. a newer run purged, an older one left: last start from what is left, as the full scan');

// 4a. a job gone from pg_cron drops out of private.job_runs
must(sql(`delete from cron.job_run_details where jobid = (select jobid from cron.job where jobname = 'jrt-b'); select cron.unschedule('jrt-b')`), 'unschedule b');   // its rows go first: the resets below find runs by job
must(sql(read), 'read');
check(must(sql(`select count(*) from private.job_runs r where not exists (select 1 from cron.job j where j.jobid = r.jobid)`), 'gone') === '0',
  '4a. a job gone from pg_cron drops out');
// 4b. run ids start again and reach past the highest seen: the run at that id is another run
must(sql(`delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname in (${names}));`), 'reset');
const hi = Number(must(sql('select hi from private.job_runs_mark'), 'hi'));
must(sql(`insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, return_message, start_time, end_time)
  select g, (select jobid from cron.job where jobname = 'jrt-a'), 1, 'postgres', 'postgres', 'select 1',
         case when g = ${hi} then 'failed' else 'succeeded' end, '', ${at(60)} + make_interval(secs => g - ${hi}), ${at(61)}
    from generate_series(greatest(1, ${hi} - 3), ${hi}) g
   where not exists (select 1 from cron.job_run_details x where x.runid = g)`), 'restored ids');
same('4b. run ids started again up to the highest seen: read from the start, same as the full scan');
must(sql(`delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname in (${names}));`), 'reset 2');
must(sql(run('jrt-a', 9, 'failed', 'ERROR: after restore')), 'after restore');
same('4c. run ids started again under the highest seen: same as the full scan');
// 4d. read while the newest run is starting (no start time), then ids started again past it
must(sql(run('jrt-a', null, 'starting')), 'starting newest');
must(sql(read), 'read');
const hi2 = Number(must(sql('select hi from private.job_runs_mark'), 'hi'));
must(sql(`delete from cron.job_run_details where jobid in (select jobid from cron.job where jobname in (${names}));
  insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, return_message, start_time, end_time)
  select g, (select jobid from cron.job where jobname = 'jrt-c'), 1, 'postgres', 'postgres', 'select 1',
         case when g >= ${hi2} - 1 then 'failed' else 'succeeded' end, 'r' || g, ${at(80)} + make_interval(secs => g), ${at(81)} + make_interval(secs => g)
    from generate_series(greatest(1, ${hi2} - 3), ${hi2} + 1) g
   where not exists (select 1 from cron.job_run_details x where x.runid = g)`), 'restored past a starting checkpoint');
same('4d. checkpoint taken while the newest run was starting, ids then started again past it: same as the full scan');

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
