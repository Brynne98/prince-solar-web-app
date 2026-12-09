-- SOLAR-869 (post-0501 item 5): pg_cron called three senders every minute (1,440 calls a day each on
-- prod, 4,320 in all) and they had work in a few dozen minutes. Each job now calls its function only
-- when it has work:
-- notify-push: private.push_due(), msg_push_take's steps as one yes/no.
-- notify-email: the sweeps move into the job (private.email_sweeps, every minute as before), then
--   private.email_due(), the rows msg_email_take would take, over both lanes.
-- error-mail: error_mail_take runs in the job every minute (its windows and summary keep time); the
--   function is called only when it gave an email, and takes the same pending one.
begin;

CREATE OR REPLACE FUNCTION private.push_due()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-869: whether notify-push has anything to do this minute, so its cron job calls it only
  -- then. Each line is a step of public.msg_push_take, which the function runs; keep them in step.
  -- Due within 5 s counts: the call reaches the take a few seconds after this look, as the old
  -- every-minute call did
  -- 1. a lease that ran out
  select exists (select 1 from msg.push_sends s where s.status = 'sending' and s.claimed_until < now() + interval '5 seconds')
  -- 2 and 5. a queued send whose device went, whose event expired, or that is due
      or exists (select 1 from msg.push_sends s join msg.outbox o on o.id = s.outbox_id
                  where s.status = 'queued' and (s.sub_id is null or o.expires_at <= now() + interval '5 seconds'
                                                   or s.not_before <= now() + interval '5 seconds'))
  -- 3. a row with nothing left open, to settle
      or exists (select 1 from msg.outbox o
                  where o.channel = 'push' and o.status = 'queued' and o.claimed_until is not null
                    and not exists (select 1 from msg.push_sends s where s.outbox_id = o.id and s.status in ('queued', 'sending')))
  -- 4. a new row past its not_before that its guard does not hold back
      or exists (select 1 from msg.outbox o
                  where o.channel = 'push' and o.status = 'queued' and o.claimed_until is null and o.not_before <= now() + interval '5 seconds'
                    and msg.push_guard(o) is distinct from 'wait');
$function$;
revoke all on function private.push_due() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.email_due()
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-869: whether notify-email has an email to send this minute (either lane), so its cron job
  -- calls it only then. The rows public.msg_email_take would take or drop; keep them in step. Due
  -- within 5 s counts: the call reaches the take a few seconds after this look. A 429's retry is
  -- the row's not_before (msg_email_done), so it counts from then
  -- The clock, not now(): the sweeps ran first in the same transaction and can take seconds
  select exists (select 1 from msg.outbox o
                  where o.channel = 'email' and o.status = 'queued' and o.not_before <= clock_timestamp() + interval '5 seconds'
                    and (o.claimed_until is null or o.claimed_until < clock_timestamp() + interval '5 seconds')
                    and msg.email_guard(o) is distinct from 'wait');
$function$;
revoke all on function private.email_due() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.email_sweeps()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_lock text := current_setting('lock_timeout');
begin
  -- SOLAR-869: notify-email's sweeps, run by its cron job itself every minute (they were the edge
  -- function's first step): what they queue is seen by private.email_due in the same run. One
  -- failing does not stop the other or the call; each failure is noted, as the function did.
  -- A restored or cloned database runs none (private.jobs_on, as private.call_fn). A lock wait is
  -- cut at 10 s, and a cancel (statement_timeout) is caught too, so a stuck sweep never holds
  -- back the mail already due
  if not private.jobs_on() then return; end if;
  perform set_config('lock_timeout', '10s', true);
  begin
    perform public.billing_jobs('outbox_sweep');
  exception when others or query_canceled then
    begin   -- the note is best effort: its own lock wait must not stop the call
      perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', 'outbox_sweep_failed',
                                                                           'sample', sqlerrm)));
    exception when others or query_canceled then raise warning 'notify-email: outbox_sweep_failed not noted: %', sqlerrm;
    end;
  end;
  begin
    perform public.email_sweep();
  exception when others or query_canceled then
    begin   -- the note is best effort: its own lock wait must not stop the call
      perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', 'email_sweep_failed',
                                                                           'sample', sqlerrm)));
    exception when others or query_canceled then raise warning 'notify-email: email_sweep_failed not noted: %', sqlerrm;
    end;
  end;
  perform set_config('lock_timeout', v_lock, true);
end $function$;
revoke all on function private.email_sweeps() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.schedule_jobs()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare j record;
begin
  -- pg_cron keys a job by name and user: run as anyone else, every job would be made twice
  if current_user <> 'postgres' then
    raise exception 'run private.schedule_jobs() as postgres, not %', current_user using errcode = '42501';
  end if;
  -- Off :00 and :30 (SOLAR-711): the edge platform is crowded at round minutes, and the reader's
  -- minute starts there. Every-minute jobs stay; jobs every 5 or 15 minutes, hourly or daily, don't
  -- start on a multiple of 5.
  for j in select * from (values
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '4-59/5 * * * *',     $c$select billing.delete_due()$c$),
    -- every 3 minutes, 04:01-05:58 UTC (40 calls; was 24 every 5): at 5-10 s a charge one call starts
    -- about 175, so 5,000 due renewals fit one window. 3 minutes, not 2: a call ends inside 150 s, so
    -- two never overlap (SOLAR-719). Its last start is billing.next_run_at's 05:58.
    ('billing-run',          '1-58/3 4-5 * * *',   $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    -- SOLAR-869: the take runs here every minute (its windows and summary keep time); the function is
    -- called only when it gave an email, and takes the same pending one. A restored database takes nothing
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000) where case when private.jobs_on() then public.error_mail_take() is not null end$c$),
    ('ensure-partitions',    '7 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    -- :36, off the local day turn (22:00 UTC = 00:00 SAST) the :06 run met (SOLAR-843)
    ('history-check',        '36 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
    -- hourly; each plant queued once a local day after 00:10 (history.totals_queue)
    ('history-totals',       '11 * * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '7-59/15 * * * *',    $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    -- SOLAR-869: the sweeps run here every minute; the function is called only when an email is due
    ('notify-email',         '* * * * *',          $c$select private.email_sweeps(); select private.call_fn('notify-email', '{}', 55000) where private.email_due()$c$),
    -- SOLAR-869: called only when it has work (private.push_due)
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000) where private.push_due()$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 3)$c$),
    -- SOLAR-757: error reports over 364 days
    ('client-errors-trim', '48 4 * * *',         $c$call private.client_errors_trim()$c$),
    -- SOLAR-794: old rows past their keep
    ('retention-trim',       '53 4 * * *',         $c$call private.retention_trim()$c$),
    -- SOLAR-712: the admin page's numbers; off the other five-minute jobs' minutes
    ('admin-snapshot',       '3-58/5 * * * *',     $c$select private.admin_snapshot_take()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    -- SOLAR-790: each plant's inverter caps and its last two days of blocks, rebuilt from raw
    ('blocks-nightly',       '23-59 3 * * *',      $c$call plants.blocks_nightly(true)$c$),
    -- each inverter's hold, worked out once an hour for every reader (SOLAR-790)
    ('holds-hourly',         '47 * * * *',         $c$call private.holds_refresh_all()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(8)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy',
    -- SOLAR-794: its tables went in SOLAR-790
    'grid-off',
    -- SOLAR-790 plan 3b: public.agg_minute is no longer written
    'agg-minute-rollup');
end $function$;

-- the jobs (three senders gated): run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

-- Pop-ups: an answer that races the take's recovery of its lease (step 1) no longer overwrites
-- the recovered send.
CREATE OR REPLACE FUNCTION public.msg_push_done(p_claim uuid, p_results jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_ids bigint[]; v_ok bigint[]; v_gone bigint[];
begin
  with res as (
    select (e->>'id')::bigint id, coalesce((e->>'code')::int, 0) code, (e->>'retry_s')::int retry_s, e->>'error' err
      from jsonb_array_elements(coalesce(p_results, '[]')) e),
  plan as (
    select s.id, r.code, r.err,
           r.code = 0 or r.code = 429 or r.code >= 500 as again,
           -- Retry-After 0 or past: still 5 s, or one pass would call the device in a loop
           now() + make_interval(secs => greatest(coalesce(r.retry_s, least(30 * 2 ^ greatest(s.tries - 1, 0), 600)), 5)) as next_at,
           o.expires_at
      from res r
      join msg.push_sends s on s.id = r.id and s.claim = p_claim and s.status = 'sending'
      join msg.outbox o on o.id = s.outbox_id),
  upd as (
    update msg.push_sends s
       set status = case when p.code between 200 and 299 then 'sent'
                         when p.code in (404, 410) then 'gone'
                         when p.again and p.next_at < p.expires_at then 'queued'
                         else 'failed' end,
           not_before = case when p.again then p.next_at else s.not_before end,
           sent_at = case when p.code between 200 and 299 then now() end,
           n429 = s.n429 + (p.code = 429)::int,
           last_code = p.code,
           last_error = case when p.code between 200 and 299 then null
                             when p.again and p.next_at >= p.expires_at then 'too old'
                             else left(coalesce(p.err, 'push service ' || p.code), 200) end,
           claim = null, claimed_until = null, updated_at = now()
      from plan p
     where s.id = p.id and s.claim = p_claim and s.status = 'sending'   -- not a send the take recovered meanwhile (SOLAR-869)
    returning s.outbox_id, s.sub_id, s.status)
  select array_agg(distinct u.outbox_id),
         array_agg(u.sub_id) filter (where u.status = 'sent'),
         array_agg(u.sub_id) filter (where u.status = 'gone')
    into v_ids, v_ok, v_gone
    from upd u;

  update public.push_subs ps set last_ok_at = now() where ps.id = any (v_ok);
  delete from public.push_subs ps where ps.id = any (v_gone);
  perform msg.push_settle(v_ids);
end $function$;

commit;
