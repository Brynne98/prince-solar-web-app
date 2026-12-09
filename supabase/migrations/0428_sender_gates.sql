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
                  where s.status = 'queued' and (s.sub_id is null or o.expires_at <= now() - interval '55 seconds'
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
    perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', 'outbox_sweep_failed',
                                                                         'sample', sqlerrm)));
  end;
  begin
    perform public.email_sweep();
  exception when others or query_canceled then
    perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', 'email_sweep_failed',
                                                                         'sample', sqlerrm)));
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

-- Pop-ups: the "too old" cut gets one run (a minute) of slack. With the gate a retry due a few
-- seconds after a look waits for the next run; one due within a minute of its event's expiry
-- would have failed "too old" there instead of going out.
CREATE OR REPLACE FUNCTION msg.push_guard(p_o msg.outbox)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case
           when p_o.expires_at <= now() - interval '1 minute' then 'too old'   -- a run of slack, as msg_push_take
           when q.id is null then 'event gone'
           when msg.folded(q, 'push') is not null then msg.folded(q, 'push')
           -- A6: the reason may have turned since it was queued (plants.now)
           when q.kind = 'logger_stale' and private.readings_said_elsewhere(q.plant_id) then 'said by another message'
           when q.plant_id is not null
                and not exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id and pu.plant_id = q.plant_id)
             then 'plant removed'
           when q.plant_id is not null and not exists (
                  select 1 from billing.seats se join billing.accounts ba on ba.id = se.account
                   where ba.user_id = q.user_id and se.plant = q.plant_id and se.closed_at is null)
             then 'plant not chosen'
           -- needs_relink is queued just before the login is marked broken (trigger order on
           -- sunsynk_accounts), so its plant is never read at send time: no live test for the login kinds
           when q.plant_id is not null and q.kind not in ('needs_relink', 'relinked')
                and not private.plant_live(q.user_id, q.plant_id) then 'plant not live'
           when not private.push_wanted(q.user_id, private.email_switch(q.kind)) then 'switched off'
           when q.pair_key is not null then
             case msg.push_down_state(q.user_id, q.pair_key)
               when 'wait' then 'wait' when 'dropped' then 'down had no pop-up' end
         end
    from (select 1) one
    left join public.email_queue q on q.id = p_o.event_id
$function$;

CREATE OR REPLACE FUNCTION public.msg_push_take(p_limit integer DEFAULT 200)
 RETURNS TABLE(id bigint, claim uuid, event_id bigint, kind text, plant_id bigint, data jsonb, created numeric, tz text, plant_name text, plants integer, endpoint text, p256dh text, auth text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_claim uuid := gen_random_uuid();
  r msg.outbox;
  v_why text;
  v_n int;
begin
  -- 1. a lease that ran out: the reply was lost or the worker died. It goes again.
  update msg.push_sends s set status = 'queued', claim = null, claimed_until = null, updated_at = now()
   where s.status = 'sending' and s.claimed_until < now();

  -- 2. sends whose device was removed, then sends past their event's expiry. The cut has one run
  -- (a minute) of slack: the job calls only when work is due, so a retry due just after a look
  -- waits for the next run (SOLAR-869)
  update msg.push_sends s set status = 'gone', last_error = 'device removed', updated_at = now()
   where s.status = 'queued' and s.sub_id is null;
  update msg.push_sends s set status = 'failed', last_error = 'too old', updated_at = now()
    from msg.outbox o
   where o.id = s.outbox_id and s.status = 'queued' and o.expires_at <= now() - interval '1 minute';

  -- 3. settle rows with nothing left open
  perform msg.push_settle(array(
    select o.id from msg.outbox o
     where o.channel = 'push' and o.status = 'queued' and o.claimed_until is not null
       and not exists (select 1 from msg.push_sends s where s.outbox_id = o.id and s.status in ('queued', 'sending'))));

  -- 4. new rows: guard, then one send per device
  for r in
    select o.* from msg.outbox o
     where o.channel = 'push' and o.status = 'queued' and o.claimed_until is null and o.not_before <= now()
       and msg.push_guard(o) is distinct from 'wait'           -- waiting rows never fill the take
     order by o.lane = 'urgent' desc, o.not_before, o.id
     limit p_limit
     for update skip locked
  loop
    v_why := msg.push_guard(r);
    if v_why = 'wait' then continue; end if;                  -- its "down" moved on since the select
    if v_why is not null then
      update msg.outbox o set status = 'dropped', drop_reason = v_why, done_at = now() where o.id = r.id;
      continue;
    end if;
    insert into msg.push_sends (outbox_id, sub_id)
    select r.id, ps.id
      from public.push_subs ps
      join public.email_queue q on q.id = r.event_id
     where ps.user_id = r.user_id and ps.platform = 'web'
       -- a "back" goes only to the devices that took its "down" through the outbox
       and (q.pair_key is null
            or not exists (select 1 from public.email_queue d
                            where d.user_id = q.user_id and d.key = q.pair_key and d.push_skip = 'outbox')
            or ps.id in (select s.sub_id from public.email_queue d
                           join msg.outbox od on od.dedupe_key = d.id || ':push'
                           join msg.push_sends s on s.outbox_id = od.id and s.status = 'sent'
                          where d.user_id = q.user_id and d.key = q.pair_key));
    get diagnostics v_n = row_count;
    if v_n = 0 then
      update msg.outbox o set status = 'dropped', drop_reason = 'no device', done_at = now() where o.id = r.id;
    else
      update msg.outbox o set claimed_until = o.expires_at, tries = o.tries + 1 where o.id = r.id;
    end if;
  end loop;

  -- 5. lease due sends under one claim
  return query
  with leased as (
    update msg.push_sends s
       set status = 'sending', claim = v_claim, claimed_until = now() + interval '2 minutes',
           tries = s.tries + 1, updated_at = now()
     where s.id in (select s2.id from msg.push_sends s2
                      join msg.outbox o2 on o2.id = s2.outbox_id
                     where s2.status = 'queued' and s2.not_before <= now() and o2.expires_at > now() - interval '1 minute'
                       and s2.sub_id is not null
                     order by o2.lane = 'urgent' desc, s2.not_before, s2.id
                     limit p_limit
                     for update of s2 skip locked)
    returning s.id, s.outbox_id, s.sub_id)
  select l.id, v_claim, q.id, q.kind, q.plant_id,
         coalesce(q.data, '{}'::jsonb) || jsonb_build_object('brandName', plants.brand_name(q.plant_id, q.data->>'account', q.user_id)), extract(epoch from q.created_at),   -- SOLAR-731
         public.plant_tz(q.plant_id), pu.plant_name,     -- 0264
         (select count(*)::int from plants.user_plants n where n.user_id = q.user_id),
         ps.endpoint, ps.p256dh, ps.auth
    from leased l
    join msg.outbox o on o.id = l.outbox_id
    join public.email_queue q on q.id = o.event_id
    join public.push_subs ps on ps.id = l.sub_id
    left join plants.user_plants pu on pu.user_id = q.user_id and pu.plant_id = q.plant_id
   order by l.id;
end $function$;

commit;
