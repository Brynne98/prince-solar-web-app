-- SOLAR-758 (0331) and SOLAR-711 (0306): job-check's inputs for "an alarm only when the next run fails too". LOCAL
-- database only, every migration applied. One transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/alarm-tests.sql
-- A local stack has neither pg_cron nor pg_net: their tables are made here, inside the transaction.

begin;
set client_min_messages = notice;

create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;

create schema if not exists cron;
create table if not exists cron.job (jobid bigint primary key, jobname text, schedule text, active boolean, command text);
create table if not exists cron.job_run_details (runid bigserial primary key, jobid bigint, start_time timestamptz,
                                                 end_time timestamptz, status text, return_message text);
create schema if not exists net;
create table if not exists net._http_response (id bigint primary key, status_code int, timed_out boolean,
                                               error_msg text, created timestamptz default now());
delete from cron.job_run_details;
delete from net._http_response;
delete from private.fn_calls;

do $$
declare
  j jsonb;
  c jsonb;
  st text;
begin
  insert into cron.job values (9001, 't-once', '* * * * *', true, 'select 1'), (9002, 't-twice', '* * * * *', true, 'select 1'),
                              (9003, 't-back', '* * * * *', true, 'select 1');
  insert into cron.job_run_details (jobid, start_time, end_time, status, return_message) values
    (9001, now() - interval '2 minutes', now() - interval '2 minutes', 'succeeded', ''),
    (9001, now() - interval '1 minute', now() - interval '1 minute', 'failed', 'boom'),
    (9002, now() - interval '2 minutes', now() - interval '2 minutes', 'failed', 'boom'),
    (9002, now() - interval '1 minute', now() - interval '1 minute', 'failed', 'boom'),
    (9003, now() - interval '2 minutes', now() - interval '2 minutes', 'failed', 'boom'),
    (9003, now() - interval '1 minute', now() - interval '1 minute', 'succeeded', ''),
    (9003, now() - interval '30 seconds', null, 'running', null);
  j := public.job_check_inputs()->'jobs';
  st := (select string_agg(x->>'job' || ':' || coalesce(x->>'last_status', '-') || '/' || coalesce(x->>'prev_status', '-'), ' ')
           from jsonb_array_elements(j) x);
  perform pg_temp.ok('A1 a job''s last two finished runs are read (a running one is not finished)',
    st = 't-back:succeeded/failed t-once:failed/succeeded t-twice:failed/failed', st);

  -- timed calls: [fn, shard, bad?] newest last
  insert into private.fn_calls (id, fn, shard, timeout_ms, at) values
    (1, 'twice', null, 5000, now() - interval '3 minutes'), (2, 'twice', null, 5000, now() - interval '2 minutes'),
    (3, 'once', null, 5000, now() - interval '3 minutes'),  (4, 'once', null, 5000, now() - interval '2 minutes'),
    (5, 'back', null, 5000, now() - interval '3 minutes'),  (6, 'back', null, 5000, now() - interval '2 minutes'),
    (7, 'single', null, 5000, now() - interval '2 minutes'),
    (8, 'shards', 0, 5000, now() - interval '3 minutes'),   (9, 'shards', 0, 5000, now() - interval '2 minutes'),
    (10, 'shards', 1, 5000, now() - interval '3 minutes'),  (11, 'shards', 1, 5000, now() - interval '2 minutes');
  insert into net._http_response (id, status_code, timed_out, error_msg) values
    (1, null, true, 'Timeout'), (2, 500, false, null),
    (3, 202, false, null), (4, null, true, 'Timeout'),
    (5, null, true, 'Timeout'), (6, 202, false, null),
    (7, null, true, 'Timeout'),
    (8, null, true, 'Timeout'), (9, null, true, 'Timeout'),
    (10, 202, false, null), (11, 202, false, null);
  -- a job called once a day: its call before last is a day old, its answer long gone from pg_net
  insert into private.fn_calls (id, fn, shard, timeout_ms, at, outcome) values (12, 'daily', null, 5000, now() - interval '25 hours', 'timeout');
  insert into private.fn_calls (id, fn, shard, timeout_ms, at) values (13, 'daily', null, 5000, now() - interval '1 hour');
  insert into net._http_response (id, status_code, timed_out, error_msg) values (13, null, true, 'Timeout');
  -- a reader group no longer used: its last call 6 hours before the function's last
  insert into private.fn_calls (id, fn, shard, timeout_ms, at, outcome) values
    (14, 'shards', 2, 5000, now() - interval '7 hours', 'timeout'), (15, 'shards', 2, 5000, now() - interval '8 hours', 'timeout'),
    (16, 'gone', 5, 5000, now() - interval '7 hours', 'timeout'), (17, 'gone', 5, 5000, now() - interval '8 hours', 'timeout'),
    (18, 'gone', 0, 5000, now() - interval '2 minutes', 'ok');
  -- calls from before 0306 whose answers pg_net no longer has: undecided, never 'no answer'
  insert into private.fn_calls (id, fn, shard, timeout_ms, at) values
    (19, 'expired', null, 5000, now() - interval '30 hours'), (20, 'expired', null, 5000, now() - interval '6 hours');
  c := private.fn_call_states();
  perform pg_temp.ok('A8 a call older than pg_net''s answers stays undecided',
    (select count(*) from private.fn_calls where fn = 'expired' and outcome is null) = 2);
  delete from private.fn_calls where fn = 'expired';
  c := private.fn_call_states();
  st := (select string_agg(x->>'fn' || ':' || coalesce(x->>'failing', 'null'), ' ' order by x->>'fn') from jsonb_array_elements(c) x);
  perform pg_temp.ok('A2 a call fails on two bad answers in a row; one bad keeps the state; a good one clears; one shard is enough; a daily job''s call a day ago counts; an unused group does not',
    st = 'back:false daily:true gone:false once:null shards:true single:null twice:true', st);
  perform pg_temp.ok('A7 each answer is kept on its call', (select count(*) from private.fn_calls where outcome is null) = 0);
end $$;

-- 0307: an error from a cached older copy of the app is counted, never mailed on its own
do $$
declare t timestamptz := now();
begin
  delete from private.error_notes; delete from private.error_mailed; delete from private.error_mail_state;
  -- today's summary already sent, so after 07:00 it doesn't take the email this test reads
  insert into private.error_mail_state (id, summary_day) values (true, (t at time zone plants.market_tz())::date);
  perform public.error_notes_add(jsonb_build_array(
    jsonb_build_object('fn', 'web', 'kind', 'OldErr', 'n', 1, 'crashed', true, 'old_app', true, 'sample', 'x'),
    jsonb_build_object('fn', 'link', 'kind', 'crash:TypeError', 'n', 3, 'crashed', false, 'old_app', true, 'sample', 'y')));
  perform pg_temp.ok('A3 an old app''s crash is stored as not crashed, marked old',
    (select bool_and(not crashed and old_app) from private.error_notes) and (select count(*) from private.error_notes) = 2);
  perform public.error_mail_take(t);
  perform pg_temp.ok('A4 neither an old app''s crash nor its repeats open an error email',
    (select window_start from private.error_mail_state) is null);
  perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'web', 'kind', 'NewErr', 'n', 1, 'crashed', true, 'sample', 'z')));
  perform public.error_mail_take(t + interval '1 second');
  perform pg_temp.ok('A5 a new error of this release opens one',
    (select window_start from private.error_mail_state) is not null);
  perform pg_temp.ok('A6 the email names the new error only',
    (select string_agg(i->>'kind', ',') from jsonb_array_elements(public.error_mail_take(t + interval '11 minutes')->'items') i) = 'NewErr');
end $$;

-- 0331 (SOLAR-758): a new failing check is mailed by name while another is failing
do $$
declare t timestamptz := now(); m jsonb; k text;
begin
  delete from private.error_notes; delete from private.error_mailed; delete from private.error_mail_state;
  delete from private.job_checks;
  insert into private.error_mail_state (id, summary_day) values (true, (t at time zone plants.market_tz())::date);
  -- the long warning, mailed once
  perform public.job_check_save('[{"name":"billing:many_switches","failing":true,"detail":{"count":1,"first":[{"ref":"acc-1"}]}}]');
  m := public.error_mail_take(t);
  perform pg_temp.ok('C1 a failing check is mailed at once, by name', m->>'what' = 'alert'
    and m->'items'->0->>'fn' = 'check' and m->'items'->0->>'kind' = 'billing:many_switches' and m->'items'->0->>'sample' = 'count: 1', m::text);
  -- the email can't go: the same one again, the check stays due
  perform pg_temp.ok('C2 a failed send: the same email again', public.error_mail_take(t + interval '1 minute') = m);
  update private.job_checks set since = t - interval '20 minutes';
  perform pg_temp.ok('C3 unsent for 20 minutes: job-check reads it as waiting since then',
    (public.job_check_inputs()->>'mail_due')::timestamptz = t - interval '20 minutes');
  perform public.error_mail_done('err-check-0');
  perform pg_temp.ok('C4 another key marks nothing', (select count(*) from private.error_mailed) = 0);
  perform public.error_mail_done(m->>'key');
  perform pg_temp.ok('C5 sent: nothing waits', public.job_check_inputs()->'mail_due' = 'null');
  perform pg_temp.ok('C6 a warning a week old: no second email', public.error_mail_take(t + interval '7 days') is null or
    public.error_mail_take(t + interval '7 days')->>'key' not like 'err-check-%');
  update private.error_mail_state set pending = null, pending_key = null, summary = null, summary_day = (t at time zone plants.market_tz())::date;
  -- a fault, and two more in one run, while the warning is still open
  perform public.job_check_save('[{"name":"cron:trim","failing":true,"detail":{"message":"to a@b.co.za"}},{"name":"call:poll","failing":true,"detail":null},
                                  {"name":"vendor","failing":false,"detail":{}}]');
  m := public.error_mail_take(t);
  select string_agg(i->>'kind', ',' order by i->>'kind') into k from jsonb_array_elements(m->'items') i;
  perform pg_temp.ok('C7 new faults in one run while the warning is open: one email, the new ones only', k = 'call:poll,cron:trim', k);
  perform pg_temp.ok('C8 an address in a detail is masked', m::text like '%to [email]%' and m::text not like '%a@b.co.za%', m::text);
  perform public.error_mail_done(m->>'key');
  -- recovery
  update private.error_mailed set mailed_at = t - interval '10 minutes' where kind = 'call:poll';
  perform public.job_check_save('[{"name":"call:poll","failing":false,"detail":{}}]');
  perform pg_temp.ok('C9 recovered: no email', public.error_mail_take(t) is null);
  -- flap: failing again 10 minutes after its email waits out the hour, then is mailed if it still fails
  perform public.job_check_save('[{"name":"call:poll","failing":true,"detail":{}}]');
  perform pg_temp.ok('C10 failing again within the hour: not yet', public.error_mail_take(t + interval '40 minutes') is null);
  perform pg_temp.ok('C11 ... and not read as a stuck email', public.job_check_inputs()->'mail_due' = 'null');
  m := public.error_mail_take(t + interval '50 minutes');
  perform pg_temp.ok('C12 ... still failing an hour after its email: mailed again', m->'items'->0->>'kind' = 'call:poll'
    and jsonb_array_length(m->'items') = 1, m::text);
  perform pg_temp.ok('C13 ... due an hour after the last email, so the stuck check counts from there',
    (select due_at from private.checks_due(t + interval '50 minutes')) = t + interval '50 minutes');
  perform public.error_mail_done(m->>'key');
  -- cleared and failed again while its email waited: the new failure is mailed too, an hour on
  delete from private.error_mailed where kind = 'call:poll';
  update private.job_checks set since = t - interval '30 minutes' where name = 'call:poll';
  m := public.error_mail_take(t);
  update private.job_checks set since = t where name = 'call:poll';
  perform public.error_mail_done(m->>'key');
  perform pg_temp.ok('C18 failed anew while its email waited: that failure is due too',
    (select string_agg(name, ',') from private.checks_due(t + interval '31 minutes')) = 'call:poll');
  perform public.error_mail_done(public.error_mail_take(t + interval '31 minutes')->>'key');
  -- two runs at once: the second save of the same flip is not a new failure
  update private.job_checks set since = t - interval '5 minutes' where name = 'call:poll';
  perform public.job_check_save('[{"name":"call:poll","failing":true,"detail":{}}]');
  perform pg_temp.ok('C19 the same flip saved twice keeps its start', (select since from private.job_checks where name = 'call:poll') = t - interval '5 minutes');
  -- the email path's own check is the heartbeat's
  perform public.job_check_save('[{"name":"error-mail","failing":true,"detail":{}}]');
  perform pg_temp.ok('C14 the email path''s own check is not mailed', public.error_mail_take(t + interval '3 hours') is null
    or public.error_mail_take(t + interval '3 hours')->>'key' not like 'err-check-%');
  update private.error_mail_state set pending = null, pending_key = null;
  -- an open burst of server errors neither holds a check's email nor is lost to it
  perform public.error_notes_add('[{"fn":"poll","kind":"crash:TypeError","n":1,"crashed":true}]');
  perform public.error_mail_take(t);
  perform public.job_check_save('[{"name":"history-queue","failing":true,"detail":{}}]');
  m := public.error_mail_take(t + interval '1 minute');
  perform pg_temp.ok('C15 a check during a burst of errors: mailed at once, on its own', m->'items'->0->>'kind' = 'history-queue'
    and jsonb_array_length(m->'items') = 1, m::text);
  perform public.error_mail_done(m->>'key');
  m := public.error_mail_take(t + interval '11 minutes');
  perform pg_temp.ok('C16 ... the errors follow', m->'items'->0->>'kind' = 'crash:TypeError', m::text);
  perform public.error_mail_done(m->>'key');
  -- SOLAR-759: a second failed refund while the first is open, each item a check of its own
  perform public.job_check_save('[{"name":"billing:refund_failed#aaa","failing":true,"detail":{"open":1,"first":[{"ref":"psh_secret"}]}}]');
  m := public.error_mail_take(t + interval '12 minutes');
  perform pg_temp.ok('C20 a failed refund: mailed, no reference in it', m->'items'->0->>'kind' = 'billing:refund_failed#aaa' and m::text not like '%psh_secret%', m::text);
  perform public.error_mail_done(m->>'key');
  perform public.job_check_save('[{"name":"billing:refund_failed#bbb","failing":true,"detail":{"open":2}}]');
  m := public.error_mail_take(t + interval '13 minutes');
  select string_agg(i->>'kind', ',') into k from jsonb_array_elements(m->'items') i;
  perform pg_temp.ok('C21 a second one while the first is open: mailed at once, the new one only', k = 'billing:refund_failed#bbb', k);
  perform public.error_mail_done(m->>'key');
  perform pg_temp.ok('C22 both still open: no repeat', not exists (select 1 from private.checks_due(t + interval '3 days') where name like 'billing:%#%'));
  update private.job_checks set failing = false, since = t - interval '31 days' where name = 'billing:refund_failed#aaa';
  perform public.job_check_save('[]');
  perform pg_temp.ok('C23 a month after it cleared it goes', (select string_agg(name, ',') from private.job_checks where name like '%#%') = 'billing:refund_failed#bbb');
  perform pg_temp.ok('C17 service role only', not has_function_privilege('authenticated', 'private.checks_due(timestamptz)', 'execute')
    and not has_function_privilege('anon', 'public.error_mail_done(text)', 'execute'));
end $$;

-- 0445 (SOLAR-711): a network blip is mailed only when it repeats
do $$
declare t timestamptz := date_trunc('minute', now()); m jsonb; i int;
begin
  delete from private.error_notes; delete from private.error_mailed; delete from private.error_mail_state; delete from private.fn_runs;
  delete from private.job_checks;
  insert into private.error_mail_state (id, summary_day) values (true, (t at time zone plants.market_tz())::date);
  -- a background job: one reset, then a good run (the note lands as its run ends)
  insert into private.fn_runs (id, fn, task, started_at, ended_at, status) values
    (gen_random_uuid(), 'history', 'queue', t, t + interval '2 seconds', 500),
    (gen_random_uuid(), 'history', 'queue', t + interval '1 minute', t + interval '62 seconds', 200);
  perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'history', 'kind', 'crash:Error', 'n', 1,
    'crashed', true, 'blip', true, 'in_run', true, 'sample', 'connection reset')));
  perform pg_temp.ok('B1 a blip is stored as not crashed, from a run', (select bool_and(blip and in_run and not crashed) from private.error_notes));
  update private.error_notes set at = t + interval '2 seconds';
  m := public.error_mail_take(t + interval '1 minute');
  perform pg_temp.ok('B2 one reset, then a good run: no email opens', m is null and (select window_start from private.error_mail_state) is null, m::text);
  perform pg_temp.ok('B3 ... nor later', public.error_mail_take(t + interval '15 minutes') is null);
  -- two in a row, then good (10 Dec 03:23-03:25): still none
  insert into private.fn_runs (id, fn, task, started_at, ended_at, status) values
    (gen_random_uuid(), 'history', 'queue', t + interval '2 minutes', t + interval '122 seconds', 500),
    (gen_random_uuid(), 'history', 'queue', t + interval '3 minutes', t + interval '182 seconds', 500),
    (gen_random_uuid(), 'history', 'queue', t + interval '4 minutes', t + interval '242 seconds', 200);
  insert into private.error_notes (fn, kind, n, blip, in_run, sample, at) values
    ('history', 'crash:Error', 1, true, true, 'connection reset', t + interval '122 seconds'),
    ('history', 'crash:Error', 1, true, true, 'connection reset', t + interval '182 seconds');
  perform pg_temp.ok('B4 two failed runs in a row, then good: no email', public.error_mail_take(t + interval '4 minutes') is null
    and (select window_start from private.error_mail_state) is null);
  -- three in a row, each caught and answered 200: one email
  for i in 5..7 loop
    insert into private.fn_runs (id, fn, task, started_at, ended_at, status) values
      (gen_random_uuid(), 'history', 'queue', t + make_interval(mins => i), t + make_interval(mins => i, secs => 2), 200);
    insert into private.error_notes (fn, kind, n, blip, in_run, sample, at) values
      ('history', 'crash:Error', 1, true, true, 'connection reset', t + make_interval(mins => i, secs => 2));
  end loop;
  perform public.error_mail_take(t + interval '7 minutes');
  perform pg_temp.ok('B5 three runs in a row with a blip, though each answered 200: an email opens', (select window_start from private.error_mail_state) is not null);
  m := public.error_mail_take(t + interval '18 minutes');
  perform pg_temp.ok('B6 one email, the blip in it', m->>'what' = 'alert' and jsonb_array_length(m->'items') = 1
    and m->'items'->0->>'kind' = 'crash:Error', m::text);
  perform public.error_mail_done(m->>'key');
  perform pg_temp.ok('B7 no second email for it', public.error_mail_take(t + interval '30 minutes') is null);
  -- a function called by requests (no runs): 2 minutes none, a 3rd within 10 minutes one
  delete from private.error_notes; delete from private.error_mailed; delete from private.fn_runs;
  update private.error_mail_state set window_start = null, pending = null, pending_key = null;
  insert into private.error_notes (fn, kind, n, blip, sample, at) values
    ('plant-now', 'crash:Error', 1, true, 'connection reset', t),
    ('plant-now', 'crash:Error', 1, true, 'connection reset', t + interval '1 minute');
  perform pg_temp.ok('B8 a request blip in 2 minutes: no email', public.error_mail_take(t + interval '2 minutes') is null
    and (select window_start from private.error_mail_state) is null);
  insert into private.error_notes (fn, kind, n, blip, sample, at) values ('plant-now', 'crash:Error', 1, true, 'connection reset', t + interval '11 minutes');
  perform pg_temp.ok('B9 ... a 3rd 10 minutes after the 2nd: still none', public.error_mail_take(t + interval '11 minutes') is null
    and (select window_start from private.error_mail_state) is null);
  insert into private.error_notes (fn, kind, n, blip, sample, at) values ('plant-now', 'crash:Error', 1, true, 'connection reset', t + interval '5 minutes');
  perform public.error_mail_take(t + interval '11 minutes');
  perform pg_temp.ok('B10 ... 3 minutes within 10: an email opens', (select window_start from private.error_mail_state) is not null);
  -- a crash that is not a blip still mails at once, as before
  delete from private.error_notes; update private.error_mail_state set window_start = null;
  perform public.error_notes_add('[{"fn":"history","kind":"crash:TypeError","n":1,"crashed":true,"sample":"x is null"}]');
  perform public.error_mail_take(t + interval '20 minutes');
  perform pg_temp.ok('B11 a real crash still opens an email on its first sighting', (select window_start from private.error_mail_state) is not null);
  -- a request blip in a function that also has healthy cron runs (billing): the minute rule still
  delete from private.error_notes; delete from private.error_mailed; update private.error_mail_state set window_start = null;
  insert into private.fn_runs (id, fn, task, started_at, ended_at, status)
  select gen_random_uuid(), 'billing', 'run', t + make_interval(mins => g), t + make_interval(mins => g, secs => 1), 200 from generate_series(30, 45) g;
  insert into private.error_notes (fn, kind, n, blip, sample, at) values
    ('billing', 'crash:Error', 1, true, 'connection reset', t + interval '30 minutes 59 seconds'),
    ('billing', 'crash:Error', 1, true, 'connection reset', t + interval '35 minutes'),
    ('billing', 'crash:Error', 1, true, 'connection reset', t + interval '40 minutes 1 second');
  perform public.error_mail_take(t + interval '41 minutes');
  perform pg_temp.ok('B13 request blips 9 min apart in all, with healthy cron runs beside: an email opens',
    (select window_start from private.error_mail_state) is not null);
  -- a thrown run's blip and a real failure of the same kind in one batch: the real one mails at once
  delete from private.error_notes; delete from private.error_mailed; update private.error_mail_state set window_start = null;
  perform public.error_notes_add('[{"fn":"plant-jobs","kind":"sync_failed","n":2,"sample":"x"},{"fn":"plant-jobs","kind":"sync_failed","n":1,"blip":true,"in_run":true,"sample":"connection reset"}]');
  perform pg_temp.ok('B14 a blip and others of one kind are stored apart', (select count(*) from private.error_notes) = 2);
  perform public.error_mail_take(t + interval '50 minutes');
  m := public.error_mail_take(t + interval '61 minutes');
  perform pg_temp.ok('B15 ... and only the others count: 2 is not a burst', m is null, m::text);
  -- a task every 6 hours: its 3rd blip in a row, 12 hours after the 1st, mails
  delete from private.error_notes; delete from private.error_mailed; delete from private.fn_runs;
  update private.error_mail_state set window_start = null;
  for i in 0..2 loop
    insert into private.fn_runs (id, fn, task, started_at, ended_at, status) values
      (gen_random_uuid(), 'history', 'check', t + make_interval(hours => 6 * i), t + make_interval(hours => 6 * i, secs => 5), 200);
    insert into private.error_notes (fn, kind, n, blip, in_run, sample, at) values
      ('history', 'history_step_failed', 1, true, true, 'connection reset', t + make_interval(hours => 6 * i, secs => 5));
  end loop;
  perform public.error_mail_take(t + interval '12 hours 1 minute');
  perform pg_temp.ok('B16 a 6-hourly task, 3 runs in a row: an email opens', (select window_start from private.error_mail_state) is not null);
  -- 3 failed runs for another reason, and one blip beside them: no email for the blip
  -- B16's take at t + 12 h is on the next day past 07:00 when t is 18:59-23:59 SAST: it left the daily
  -- summary waiting and summary_day on the next day; both back to t's, or the take below returns it
  delete from private.error_notes; delete from private.error_mailed; delete from private.fn_runs;
  update private.error_mail_state set window_start = null, pending = null, pending_key = null, summary = null,
    summary_day = (t at time zone plants.market_tz())::date;
  insert into private.fn_runs (id, fn, task, started_at, ended_at, status)
  select gen_random_uuid(), 'history', 'temps', t + make_interval(mins => g), t + make_interval(mins => g, secs => 1), 500 from generate_series(0, 2) g;
  insert into private.error_notes (fn, kind, n, blip, in_run, sample, at) values
    ('history', 'crash:Error', 1, true, true, 'connection reset', t + interval '1 minute 1 second');
  perform pg_temp.ok('B17 3 runs failed for another reason, one blip: no email', public.error_mail_take(t + interval '3 minutes') is null
    and (select window_start from private.error_mail_state) is null);
  -- SOLAR-942: a daily summary that fails to send for 2 h 40 holds no alert back, and goes once, after
  delete from private.error_notes; delete from private.error_mailed; delete from private.fn_runs;
  update private.error_mail_state set window_start = null, pending = null, pending_key = null, summary = null,
    summary_day = (t at time zone plants.market_tz())::date - 1;
  insert into private.error_notes (fn, kind, n, sample, at) values ('history', 'old_thing', 1, 'x', t - interval '5 hours');
  m := public.error_mail_take(greatest(t, ((t at time zone plants.market_tz())::date + time '07:05') at time zone plants.market_tz()));
  perform pg_temp.ok('B18 the daily summary is taken', m->>'what' = 'summary', m::text);
  -- its send fails every minute from here; a real crash 30 minutes in
  declare
    t7 timestamptz := greatest(t, ((t at time zone plants.market_tz())::date + time '07:05') at time zone plants.market_tz());
    alert_at int; sent_summary int := 0;
  begin
    insert into private.error_notes (fn, kind, n, crashed, sample, at) values ('history', 'crash:TypeError', 1, true, 'x is null', t7 + interval '30 minutes');
    for i in 1..160 loop
      m := public.error_mail_take(t7 + make_interval(mins => i));
      if m->>'what' = 'alert' and alert_at is null then alert_at := i; perform public.error_mail_done(m->>'key'); end if;
    end loop;
    perform pg_temp.ok('B19 the summary stuck: the crash still mails at its window''s end', alert_at = 40, coalesce(alert_at::text, 'never'));
    perform pg_temp.ok('B20 ... and the summary still waits, under its own key',
      m->>'what' = 'summary' and m->>'key' = 'err-day-' || (t7 at time zone plants.market_tz())::date, m::text);
    perform public.error_mail_done(m->>'key');
    for i in 161..200 loop
      if public.error_mail_take(t7 + make_interval(mins => i))->>'what' = 'summary' then sent_summary := sent_summary + 1; end if;
    end loop;
    perform pg_temp.ok('B21 sent at last: never handed out again that day', sent_summary = 0 and (select summary from private.error_mail_state) is null);
  end;
  perform pg_temp.ok('B12 service role only', not has_function_privilege('authenticated', 'private.error_blip_repeats(text, text, boolean, timestamptz, timestamptz)', 'execute'));
end $$;

-- ---------------------------------------------------------------------------
do $$
declare r record; bad int := 0;
begin
  for r in select * from t_results order by n loop
    if r.pass then raise notice 'ok    %', r.label;
    else raise notice 'FAIL  %  (%)', r.label, r.detail; bad := bad + 1; end if;
  end loop;
  if bad > 0 then raise exception '% of % checks failed', bad, (select count(*) from t_results); end if;
  raise notice 'all % checks passed', (select count(*) from t_results);
end $$;
rollback;
