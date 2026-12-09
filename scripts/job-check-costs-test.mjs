#!/usr/bin/env node
// SOLAR-794: job_check_costs' inverters read yesterday, the calls-per-inverter alarm's divisor. A
// history backfill writes blocks with no live seconds for an inverter that had no live read: it must
// not raise the count, or a backfill spreads the day's calls thinner and hides a real alarm (7,200 a
// day: 8,000 calls on the one inverter read must still fail it). LOCAL database only, rolled back.
//   STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres node scripts/job-check-costs-test.mjs
// Exit 0: the count moves only for live blocks. Exit 1: it does not, or the run failed.
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const helpers = fs.readFileSync(path.join(REPO, 'scripts/sql/plant-state-journey-tests.sql'), 'utf8')
  .split('-- G1: grid now')[0].replace(/^begin;$/m, '');
const sql = `
create temp table t_n (step text, n bigint, calls bigint);
select 'cap0 ' || (public.job_check_costs()->'capacity'->>'inverters');
do $$ declare p bigint := pg_temp.plant('costs1', 'Costs'); tz text; y date; lo bigint; begin
  tz := plants.tz(p); y := (now() at time zone plants.market_tz())::date - 1; lo := public.day_start_epoch_tz(y, plants.market_tz());
  perform pg_temp.inv(p, 'C-live'); perform pg_temp.inv(p, 'C-backfill');
  insert into t_n select 'before', (public.job_check_costs()->'calls'->>'inverters')::bigint, (public.job_check_costs()->'calls'->>'calls')::bigint;
  -- the backfill: a day of blocks for an inverter no live read reached
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) select p, lo + m * 300, 'C-backfill', 300, 0 from generate_series(0, 287) m;
  insert into t_n select 'backfill', (public.job_check_costs()->'calls'->>'inverters')::bigint, null;
  -- the inverter read live
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) select p, lo + m * 300, 'C-live', 300, 300 from generate_series(0, 287) m;
  insert into plants.brand_calls (day, brand, kind, result, calls) values (y, 'sunsynk', 'test:costs', 'ok', 8000);
  insert into t_n select 'live', (public.job_check_costs()->'calls'->>'inverters')::bigint, (public.job_check_costs()->'calls'->>'calls')::bigint;
end $$;
select step || ' ' || n || ' ' || coalesce(calls::text, '') from t_n order by step;
-- SOLAR-870: the test plant is on the poll's job list with two inverters and no plants.now row yet
select 'cap1 ' || (public.job_check_costs()->'capacity'->>'inverters') || ' ' || (select count(*) from public.poll_jobs_v2(0, 1) j join plants.plant_info p on p.id = j.plant_id where p.vendor_id = 'costs1');
-- SOLAR-870: the capacity watch's daily figures, and its checks mailed as any other
delete from private.poll_runs; delete from private.reader_starts; delete from private.error_notes; delete from private.job_checks; delete from private.error_mailed;
update private.error_mail_state set pending = null, pending_key = null, window_start = null;
insert into private.poll_runs (minute, shard, shards, scheduled_at, started_at, finished_at)
values (date_trunc('minute', now()) - interval '10 minutes', 0, 1, now() - interval '10 minutes', now() - interval '10 minutes', now() - interval '10 minutes' + interval '50 seconds');
select 'slow50 ' || (public.job_check_costs()->'capacity')::text;
insert into private.poll_runs (minute, shard, shards, scheduled_at, started_at, finished_at)
values (date_trunc('minute', now()) - interval '20 minutes', 0, 1, now() - interval '20 minutes', now() - interval '20 minutes', now() - interval '20 minutes' + interval '51 seconds');
insert into private.error_notes (fn, kind, n, sample) values ('poll', 'statement_timeout', 2, 'poll_commit_v2: canceling statement due to statement timeout'),
  ('poll', 'account_failed_ours', 1, 'canceling statement due to statement timeout');
-- a run that started 5 minutes ago and never logged its end, and one still going
insert into private.reader_starts (minute, shard, shards, started_at) values
  (date_trunc('minute', now()) - interval '5 minutes', 0, 1, now() - interval '5 minutes'),
  (date_trunc('minute', now()), 0, 1, now() - interval '10 seconds');
select 'slow51 ' || (public.job_check_costs()->'capacity')::text;
select public.job_check_save('[{"name": "capacity:inverters", "failing": true, "detail": {"inverters": 640, "limit": 640}}, {"name": "capacity:slow", "failing": true, "detail": {"statement_timeouts": 2}}]');
select 'mail ' || (select string_agg(i->>'kind', ',' order by i->>'kind') from jsonb_array_elements(public.error_mail_take()->'items') i);
-- a burst of statement timeouts opens no E1 window (capacity:slow mails it); another kind's burst does
delete from private.job_checks; delete from private.error_notes; update private.error_mail_state set pending = null, pending_key = null, window_start = null;
insert into private.error_notes (fn, kind, n, sample) values ('poll', 'statement_timeout', 5, 'canceling statement due to statement timeout'),
  ('poll', 'account_failed_ours', 3, 'poll_commit_v2: canceling statement due to statement timeout');
-- and what the timeout made fail on the way: a crash (r4)
insert into private.error_notes (fn, kind, n, crashed, sample) values ('poll', 'crash:Error', 1, true, 'poll_jobs_v2: canceling statement due to statement timeout');
select public.error_mail_take() is null;
select 'e1st ' || (select window_start is null from private.error_mail_state);
-- (the first take may have left the daily summary pending)
update private.error_mail_state set pending = null, pending_key = null;
insert into private.error_notes (fn, kind, n, sample) values ('poll', 'account_failed_ours', 3, 'x');
select public.error_mail_take() is null;
select 'e1other ' || (select window_start is not null from private.error_mail_state);`;
const r = psql(`begin;\n${helpers}\n${sql}\nrollback;`, ['-At']);
if (r.status !== 0) { console.error(r.stderr.split('\n').filter((l) => /ERROR|CONTEXT|LINE/.test(l)).join('\n') || r.stderr); process.exit(1); }
const lines = r.stdout.trim().split('\n').filter((l) => l && !/^(DELETE|UPDATE|INSERT)/.test(l));
const extra = Object.fromEntries(lines.filter((l) => /^(slow50|slow51|mail|cap0|cap1|e1st|e1other) /.test(l)).map((l) => [l.split(' ')[0], l.slice(l.indexOf(' ') + 1)]));
const got = Object.fromEntries(lines.filter((l) => /^(before|backfill|live) /.test(l)).map((l) => { const [k, n, c] = l.split(' '); return [k, { n: Number(n), calls: c ? Number(c) : null }]; }));
let bad = 0;
const ok = (what, cond) => { console.log(`${cond ? 'ok  ' : 'FAIL'}  ${what}`); if (!cond) bad++; };
ok(`a backfill's blocks add no inverter read (${got.before.n} then ${got.backfill.n})`, got.backfill.n === got.before.n);
ok(`a live inverter's blocks add one (${got.backfill.n} then ${got.live.n})`, got.live.n === got.before.n + 1);
// the alarm as judged (job-check CALLS_PER_INVERTER_DAY): the test's 8,000 calls on its one live inverter
const added = (got.live.calls - got.before.calls) / (got.live.n - got.before.n);
ok(`8,000 calls on the one inverter read stay over 7,200 a day: ${added}`, added > 7200);
const s50 = JSON.parse(extra.slow50 ?? 'null'), s51 = JSON.parse(extra.slow51 ?? 'null');
ok(`SOLAR-870: a 50 s poll run, no timeout: nothing counted (${extra.slow50})`, s50?.poll_over_50 === 0 && s50?.timeouts === 0 && s50?.poll_unlogged === 0 && s50?.poll_max_s === 50);
ok(`SOLAR-870: a 51 s poll run, two statement_timeout notes (not other errors' text) and one run that never ended counted; one still going not (${extra.slow51})`,
  s51?.poll_over_50 === 1 && s51?.timeouts === 2 && s51?.poll_unlogged === 1);
ok(`SOLAR-870: both failing capacity checks go in the admin@ check email (${extra.mail})`, extra.mail === 'capacity:inverters,capacity:slow');
const [cap1, onList] = (extra.cap1 ?? '').split(' ').map(Number);
ok(`SOLAR-870: a plant on the poll's job list with no now row counts its two inverters (${extra.cap0} then ${cap1}, on list ${onList})`,
  onList === 1 && cap1 - Number(extra.cap0) === 2);
ok(`SOLAR-870: statement timeouts, and the login failures and crash they caused, open no E1 burst email (${extra.e1st}); another error's burst still does (${extra.e1other})`,
  extra.e1st === 'true' && extra.e1other === 'true');
process.exit(bad ? 1 : 0);
