#!/usr/bin/env node
// SOLAR-855: public.job_check_index_fix() rebuilds an oversized index of public.inverter_history through pg_cron.
// LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs). pg_cron's runs are played here
// (the job's command run as it would, and its run row written), so the clock is the test's own (p_at):
//   1. an import wave pruned to a day leaves the indexes oversized; at 22:00 UTC nothing starts
//   2. at 12:00 the biggest starts: the 'index-fix' job is on, once, the next minute, with its REINDEX
//   3. its run succeeded: the rebuild is closed with the sizes, the job removed, the next index started
//   4. a failed run is logged as failed, and that index waits a week; a rebuild with no run in 30 min fails
// pg_cron is made for the test when the stack has none, and dropped again. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P0 = 855000000, MIN_BYTES = 1024 * 1024;
const sql = (q) => psql(q, ['-At', '-v', 'ON_ERROR_STOP=1']);
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };

const hadCron = must(sql("select to_regclass('cron.job') is not null"), 'cron?') === 't';
function clean() {
  const r = sql(`set session_replication_role = replica;
    delete from public.inverter_history where plant_id between ${P0} and ${P0 + 20};
    delete from private.index_fixes;
    ${hadCron ? `delete from cron.job_run_details where job_pid = 1 and command like 'reindex index concurrently %';
    select cron.unschedule('index-fix') from cron.job where jobname = 'index-fix';` : 'drop extension if exists pg_cron;'}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
}
if (!hadCron) must(sql('create extension pg_cron'), 'pg_cron');
clean();
if (!hadCron) must(sql('create extension pg_cron'), 'pg_cron');

// 1. the wave: 10 inverters x 20 days of 5-min rows, then the prune to a day
const day = Math.floor(Date.now() / 86400000) * 86400;
must(sql(`set session_replication_role = replica;
  insert into public.inverter_history (plant_id, sn, ts, ac_c, pv_w)
  select ${P0} + i, 'ixf' || i, g, 40, 1000 from generate_series(1, 10) i, generate_series(${day - 20 * 86400}, ${day}, 300) g;
  delete from public.inverter_history where plant_id between ${P0} and ${P0 + 20} and ts < ${day - 86400};
  vacuum analyze public.inverter_history;`), 'wave');
const at = (s) => `timestamptz '${new Date(day * 1000).toISOString().slice(0, 10)} ${s}+00'`;
const fix = (t) => JSON.parse(must(sql(`select public.job_check_index_fix(${MIN_BYTES}, ${t})`), 'fix'));
const fixes = () => JSON.parse(must(sql(`select coalesce(json_agg(f order by id), '[]') from private.index_fixes f`), 'fixes'));
const job = () => must(sql(`select coalesce((select schedule || '|' || active || '|' || command from cron.job where jobname = 'index-fix'), '')`), 'job');
// pg_cron's run of the job: its command run as it would, its row as it writes it
const play = (start, ok = true) => {
  const cmd = job().split('|')[2];
  if (ok) must(sql(cmd), cmd);
  must(sql(`insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, return_message, start_time, end_time)
    select (select coalesce(max(runid), 0) + 1 from cron.job_run_details), jobid, 1, 'postgres', 'postgres', command, '${ok ? 'succeeded' : 'failed'}', '${ok ? 'REINDEX' : 'ERROR: test'}', ${start}, ${start} + interval '2 seconds'
      from cron.job where jobname = 'index-fix'`), 'run row');
};

const first = fix(at('22:00'));
fix(at('21:44'));
fix(at('03:09'));
check(first.filter((x) => x.oversized).length === 3 && fixes().length === 0, `oversized after the wave (${first.map((x) => (x.bytes / 1048576).toFixed(1) + ' MB').join(', ')}); none starts at 22:00 UTC, nor at 21:44 or 03:09 (its run would be 21:45 / 03:10)`);

// 2. at 12:00 the biggest
const big = [...first].sort((a, b) => b.bytes - a.bytes)[0];
const s2 = fix(at('12:00')), f2 = fixes();
const m = new Date(day * 1000);
check(f2.length === 1 && f2[0].idx === big.idx && s2.find((x) => x.idx === big.idx).open,
  `12:00: ${big.idx} starts (open), the biggest`);
check(job() === `1 12 ${m.getUTCDate()} ${m.getUTCMonth() + 1} *|true|reindex index concurrently ${big.idx}`, `the job: on, 12:01 once, its REINDEX (${job()})`);

// 3. the run succeeded
play(at('12:01'));
const s3 = fix(at('12:05')), f3 = fixes(), done = f3[0];
check(done.ok === true && done.after_bytes < done.before_bytes / 3 && done.message === 'REINDEX' && !s3.find((x) => x.idx === big.idx).oversized,
  `closed ok: ${big.idx} ${(done.before_bytes / 1048576).toFixed(1)} -> ${(done.after_bytes / 1048576).toFixed(1)} MB`);
check(f3.length === 2 && f3[1].ended_at == null && job().split('|')[1] === 'true', `the next index started in the same call (${f3[1]?.idx})`);

// 4. a failed run; then the third; the failed one waits a week; no run in 30 min fails
play(at('12:06'), false);
fix(at('12:10'));
const failedFix = fixes()[1];
check(failedFix.ok === false && failedFix.message === 'ERROR: test', `a failed run is logged failed (${failedFix.idx})`);
play(at('12:11'));
fix(at('12:15'));
const s4 = fix(at('12:20'));
check(fixes().length === 3 && s4.find((x) => x.idx === failedFix.idx).oversized && job() === '',
  'the failed index stays oversized and waits; nothing else to do: the job is removed');
const later = new Date((day + 8 * 86400) * 1000).toISOString().slice(0, 10);
fix(`timestamptz '${later} 12:00+00'`);
const again = fixes()[3];
check(again?.idx === failedFix.idx && again.ended_at == null, 'a week on, the failed index starts again');
// a run that started and is still going is waited for, past 30 minutes
must(sql(`insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, start_time)
  select (select coalesce(max(runid), 0) + 1 from cron.job_run_details), jobid, 1, 'postgres', 'postgres', command, 'running', timestamptz '${later} 12:01+00'
    from cron.job where jobname = 'index-fix'`), 'running row');
fix(`timestamptz '${later} 12:40+00'`);
check(fixes()[3].ended_at == null && job().split('|')[1] === 'true', 'a run still going at 40 minutes is waited for');
// cut off by a restart: pg_cron marks it failed and leaves end_time null; the fix closes failed
must(sql(`update cron.job_run_details set status = 'failed', return_message = 'server restarted' where status = 'running'
  and jobid in (select jobid from cron.job where jobname = 'index-fix')`), 'cut-off row');
fix(`timestamptz '${later} 12:41+00'`);
const cut = fixes()[3];
check(cut.ok === false && cut.message === 'server restarted' && job() === '', 'a run cut off by a restart: failed, the job removed');
// no run in 30 minutes fails (the restarted index waits its week: go two weeks on)
must(sql(`delete from cron.job_run_details where job_pid = 1 and command like 'reindex index concurrently %'`), 'drop runs');
const later2 = new Date((day + 16 * 86400) * 1000).toISOString().slice(0, 10);
fix(`timestamptz '${later2} 12:00+00'`);
fix(`timestamptz '${later2} 12:31+00'`);
const lost = fixes().at(-1);
check(lost.ok === false && lost.message === 'no run in 30 minutes' && job() === '', 'no run in 30 minutes: failed, the job removed');
// due at 21:41 / 03:06 but held by pg_cron: not started when the busy hours begin (21:45 / 03:10), it is called
// off (marked, the job removed); a call a minute on keeps it (a run may still be committing its start); a call
// 5 minutes on finds no run and drops it
const heldOff = (date, start, check_at, soon, next, when) => {
  fix(`timestamptz '${date} ${start}+00'`);
  const n = fixes().length, held = fixes().at(-1);
  const opened = held.ended_at == null && job() !== '';
  fix(`timestamptz '${date} ${check_at}+00'`);
  const marked = fixes().at(-1);
  const ok1 = fixes().length === n && marked.ended_at == null && marked.message === 'called off' && job() === '';
  fix(`timestamptz '${date} ${soon}+00'`);
  const ok2 = fixes().length === n && fixes().at(-1).ended_at == null;
  fix(`timestamptz '${date} ${next}+00'`);
  check(opened && ok1 && ok2 && fixes().length === n - 1 && job() === '', `a run not started by ${when} is called off, the job removed, then dropped`);
  return held;
};
heldOff(new Date((day + 24 * 86400) * 1000).toISOString().slice(0, 10), '21:40', '21:45', '21:46', '21:50', '21:45');
heldOff(new Date((day + 25 * 86400) * 1000).toISOString().slice(0, 10), '03:05', '03:10', '03:11', '03:15', '03:10');
// a run pg_cron started just before the call-off took hold (and cut off): the next call finds it and logs it failed
const d26 = new Date((day + 26 * 86400) * 1000).toISOString().slice(0, 10);
fix(`timestamptz '${d26} 21:40+00'`);
const jid = must(sql(`select jobid from cron.job where jobname = 'index-fix'`), 'jobid'), racedIdx = fixes().at(-1).idx;
fix(`timestamptz '${d26} 21:45+00'`);
must(sql(`insert into cron.job_run_details (runid, jobid, job_pid, database, username, command, status, return_message, start_time, end_time)
  values ((select coalesce(max(runid), 0) + 1 from cron.job_run_details), ${jid}, 1, 'postgres', 'postgres', 'reindex index concurrently ${racedIdx}',
          'failed', 'job canceled', timestamptz '${d26} 21:45:01+00', timestamptz '${d26} 21:45:02+00')`), 'raced row');
// the removed job's run is found by the job id the fix saved
fix(`timestamptz '${d26} 21:50+00'`);
const raced = fixes().at(-1);
check(raced.ended_at != null && raced.ok === false && raced.message === 'job canceled', `a run that started as it was called off is logged failed (${raced.message})`);
clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
