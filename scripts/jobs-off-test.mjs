#!/usr/bin/env node
// SOLAR-760 with 749, 757, 758: a restored copy (private.jobs_lease in the past) deletes nothing and
// calls only job-check, also the settings of a plant nobody keeps with LET_GO_ON = 1; a renewal turns
// all of it on. LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
// Refuses a database with jobs or plants waiting to be deleted, or with a lease. Its rows are removed;
// the job-check mark and the delete job's heartbeat move on. Exit 0: all held.
import { psql } from './local-db.mjs';

const P = 'jobsoff-760';
const sql = (q) => psql(q, ['-At']);
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
let id = null;
const clean = () => sql(`delete from private.jobs_lease; update public.app_config set value = 0 where key = 'LET_GO_ON';
  ${id ? `delete from private.history_delete_queue where plant_id = ${id}; delete from private.history_delete_log where plant_id = ${id};
  delete from public.agg_minute where plant_id = ${id}; delete from public.plant_config where plant_id = ${id};
  delete from public.config_changes where plant_id = ${id}; delete from plants.now where plant = ${id};
  delete from billing.plant_facts where plant = ${id}; delete from plants.plants where id = ${id};` : ''}
  delete from public.client_errors where app_version = 't760'; drop table if exists public.${DAY};`);
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const one = (q, what = q) => must(sql(q), what);

if (one(`select (select count(*) from private.jobs_lease) + (select count(*) from private.history_delete_queue) + (select count(*) from private.rollup_progress)
  + (select count(*) from plants.unkept()) + (select value from public.app_config where key = 'LET_GO_ON')`) !== '0') {
  console.error('not a fresh database: a lease, a queued delete, a roll-up under way, an unkept plant or LET_GO_ON'); process.exit(1);
}
const DAY = one(`select 'readings_d' || to_char((now() at time zone 'UTC')::date - 40, 'YYYYMMDD') from private.ensure_day_partition('readings', (now() at time zone 'UTC')::date - 40)`);
const rawDay = () => one(`select to_regclass('public.${DAY}') is not null`) === 't';

// a plant nobody keeps, its readings gone before: the next delete_due lists it, with LET_GO_ON
id = one(`select plants.plant_for('sunsynk', '${P}')`);
one(`insert into billing.plant_facts (plant, history_purged_at) values (${id}, now()) on conflict (plant) do update set history_purged_at = now();
  select public.plant_config_seed('[{"plant_id": ${id}, "timezone": "Africa/Johannesburg"}]') \\g /dev/null
  update public.app_config set value = 1 where key = 'LET_GO_ON';
  set session_replication_role = replica;   -- plant_row_guard drops a minute of a plant nobody links
  insert into public.agg_minute (plant_id, ts, pv_w) values (${id}, extract(epoch from now())::bigint - 100 * 86400, 1);
  set session_replication_role = origin;
  insert into public.client_errors (at, app_version, page, message) values (now() - interval '2 years', 't760', 'x', 'x');`, 'setup');
const listed = () => one(`select count(*) from private.history_delete_queue where plant_id = ${id}`) === '1';
const kept = () => one(`select (select count(*) from public.plant_config where plant_id = ${id}), (select count(*) from public.agg_minute where plant_id = ${id}),
  (select count(*) from public.client_errors where app_version = 't760')`);

one(`insert into private.jobs_lease (until) values (now() - interval '1 hour') on conflict (id) do update set until = excluded.until`);
check(one('select private.jobs_on()') === 'f', 'the lease is over');
check(one('select billing.delete_due()') === '{"off": true}' && !listed(), 'off: delete_due lists nothing');
one(`insert into private.history_delete_queue (plant_id, queued_at) values (${id}, now())`);
one('call private.history_delete_run()');
check(listed(), 'off: history_delete_run leaves its queue');
check(one('select private.agg_minute_rollup(31)') === '{"off": true}', 'off: agg_minute_rollup');
one('call private.rollup_old_days(31)');
check(rawDay() && one('select count(*) from private.rollup_progress') === '0', 'off: rollup_old_days leaves a raw day of 40 days ago');
one('call private.client_errors_trim()');
check(kept() === '1|1|1', `off: settings, minutes and error reports kept (${kept()})`);
check(one(`select private.call_fn('notify-email') is null`) === 't', 'off: no call out');
// what is asked of job-check (758's email time with it) turns the jobs on
check(one(`select public.job_check_inputs() ? 'mail_due'`) === 't', 'job_check_inputs still names the check due for its email');
check(one('select private.jobs_on()') === 't', 'its call turns the jobs on');
one(`delete from private.history_delete_queue where plant_id = ${id}`);
check(one(`select billing.delete_due()->'let_go' = jsonb_build_array(${id}::bigint)`) === 't' && listed(), 'on: delete_due lists the plant nobody keeps');
one('call private.history_delete_run()');
check(!listed() && kept() === '0|0|1', `on: the queue runs and the settings nobody keeps go (${kept()})`);
one('call private.client_errors_trim()');
check(kept() === '0|0|0', 'on: error reports over 364 days go');
one('call private.rollup_old_days(31)');
check(!rawDay(), 'on: rollup_old_days takes the raw day');
must(clean(), 'clean-up');
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
