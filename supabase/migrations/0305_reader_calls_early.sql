-- SOLAR-711: the reader's call goes out 10 s before its minute, and our own jobs leave :00 and :30.
--
-- 1 Dec, 24 h of production: a call reached its edge function in about 1 s on most minutes, but in
-- 3.6 s at :00, 3.9 s at :30, 2.6-3 s at :10/:15/:45 and 1.4 s at :05s. error-alert, which answers
-- before it does any work, showed the same curve, and our own calls are the same 8 every minute: the
-- shared edge platform is crowded at round minutes. Every hour's :00 had all 6 logins' commits more
-- than 5 s late.
--
-- 1. The reader job (private.reader_call_minute) waits to 50 s past its minute and calls each group
--    for the next minute, with that minute in the call ('ts'). The function marks its arrival
--    (poll_run_arrived), waits to its group's second, then claims the minute (poll_run_started):
--    the same minute and the same read second as before, without the round-minute crowd.
-- 2. One run per group and minute: poll_run_started lets only the first claim through. An original
--    after a re-call, a second copy of a call, or a re-call after the original all stop.
-- 3. reader_watch: at 56 s it calls again any group whose call for the next minute has not arrived
--    (with its planned delay, still before the minute); from 8 s to 43 s it calls again any group not
--    started, an arrived one included (its run died while waiting).
-- 4. billing-run, billing-delete, rollup-old-days, history-delete-slow and ensure-partitions move off
--    :00 and :30.
-- Release window (db push, then functions deploy): a poll from before 0305 ignores 'ts' outside a
-- re-call and reads the minute it arrives in. Each such call claims a minute already started and
-- stops; the 8 s re-call reads the minute, late but not lost, until the new poll is live.
-- Going back: supabase/rollback/0305_reader_on_the_minute.sql (the reader called at :00 again).

begin;

alter table private.reader_starts add column if not exists arrived_at timestamptz;

-- the early call has reached its function (the minute is still to come)
CREATE OR REPLACE FUNCTION public.poll_run_arrived(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into private.reader_starts as x (minute, shard, shards, arrived_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set arrived_at = coalesce(x.arrived_at, excluded.arrived_at)
$function$;
revoke all on function public.poll_run_arrived(bigint, integer, integer) from public, anon, authenticated;
grant execute on function public.poll_run_arrived(bigint, integer, integer) to service_role;

CREATE OR REPLACE FUNCTION public.poll_run_started(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer, p_recall boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- true for the first run to claim the group's minute, false for any other: a second copy of a
  -- call, an original after a re-call that started, a re-call after the original (two runs would
  -- both write the minute and the logins' outcomes, SOLAR-690 review). Whichever comes first
  -- reads, so a late original still saves a minute whose re-call was lost (SOLAR-711). p_recall is
  -- kept for the poll from before 0305. A run planned with another group count than the minute's
  -- first started run stops: its groups would overlap (the fleet grew or shrank meanwhile). One
  -- claim of a minute at a time, so two plans can't both pass this check.
  perform pg_advisory_xact_lock(711, (p_ts / 60)::int);
  if exists (select 1 from private.reader_starts y
              where y.minute = to_timestamp(p_ts) and y.started_at is not null and y.shards is distinct from p_shards) then
    return false;
  end if;
  insert into private.reader_starts as x (minute, shard, shards, started_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set started_at = excluded.started_at, shards = coalesce(x.shards, excluded.shards)
   where x.started_at is null and (x.shards is null or x.shards is not distinct from excluded.shards);
  return found;
end $function$;

-- the calls for one minute's groups; the reader job sends them 10 s before the minute
CREATE OR REPLACE FUNCTION private.reader_call(p_minute timestamp with time zone)
 RETURNS integer
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  select count(private.call_fn('poll', jsonb_build_object('shard', s.shard, 'shards', s.shards, 'delay_ms', s.delay_ms,
                                                          'ts', extract(epoch from date_trunc('minute', p_minute))::bigint), 55000))::int
    from private.poll_shards() s
$function$;
revoke all on function private.reader_call(timestamp with time zone) from public, anon, authenticated;

CREATE OR REPLACE PROCEDURE private.reader_call_minute()
 LANGUAGE plpgsql
AS $procedure$
declare m timestamptz := date_trunc('minute', clock_timestamp());
begin
  -- 50 s past the minute, timed on the clock (pg_cron starts this run up to a second late), then
  -- the next minute's calls. The commit before them starts a new transaction, so each call's
  -- fn_calls.at is when it went out. No SET clause: a procedure with one cannot commit.
  perform pg_sleep(greatest(0, extract(epoch from m + interval '50 seconds' - clock_timestamp())));
  commit;
  perform private.reader_call(m + interval '1 minute');
  commit;
end $procedure$;
revoke all on procedure private.reader_call_minute() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.reader_watch(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m timestamptz := date_trunc('minute', p_at);
  target timestamptz;
  early boolean;
  n_shards int;
  g record;
  n int := 0;
begin
  -- From 8 s to 45 s: a group not started for this minute is called again, now (R22), an arrived
  -- one too: its run died while it waited; again 10 s later while none has started. From 56 s: a group whose call for the next minute has
  -- not arrived is called once more, with its planned delay, still ahead of the minute (SOLAR-711).
  -- Whichever run claims the minute first reads it; the other stops (poll_run_started).
  if p_at >= m + interval '8 seconds' and p_at < m + interval '45 seconds' then
    target := m; early := false;
  elsif p_at >= m + interval '56 seconds' then
    target := m + interval '1 minute'; early := true;
  else
    return 0;
  end if;
  -- the groups as this minute's runs numbered them, a started run's first (its plan is the one claims
  -- accept), so a count that changed since names the same groups
  n_shards := coalesce((select max(x.shards) from private.reader_starts x where x.minute = target and x.started_at is not null),
                       (select max(x.shards) from private.reader_starts x where x.minute = target),
                       (select max(ps.shards) from private.poll_shards() ps), 0);
  for g in select s, coalesce((select ps.delay_ms from private.poll_shards() ps where ps.shard = s and ps.shards = n_shards), 0) as delay_ms
             from generate_series(0, n_shards - 1) s loop
    insert into private.reader_starts as r (minute, shard, shards, recalled_at)
    select target, g.s, n_shards, p_at
     where not exists (select 1 from private.reader_starts x where x.minute = target and x.shard = g.s)
    on conflict (minute, shard) do nothing;
    -- not started by 8 s, arrived or not; again each 10 s while not started
    if not found and not early then
      update private.reader_starts x set recalled_at = p_at
       where x.minute = target and x.shard = g.s and x.started_at is null
         and (x.recalled_at is null or x.recalled_at <= p_at - interval '10 seconds');
    end if;
    if found then
      perform private.call_fn('poll', jsonb_build_object('shard', g.s, 'shards', n_shards,
                                                         'delay_ms', case when early then g.delay_ms else 0 end,
                                                         -- 'early', not true: a poll deployed before 0305 reads
                                                         -- it as a plain call for the minute now, which it
                                                         -- may not claim, so it stops (the release window)
                                                         'recall', case when early then to_jsonb('early'::text) else to_jsonb(true) end,
                                                         'ts', extract(epoch from target)::bigint), 55000);
      n := n + 1;
    end if;
  end loop;
  if extract(minute from m) = 0 and not early and p_at < m + interval '13 seconds' then
    delete from private.reader_starts where minute < m - interval '2 days';
  end if;
  return n;
end $function$;

CREATE OR REPLACE PROCEDURE private.reader_watch_minute()
 LANGUAGE plpgsql
AS $procedure$
declare m timestamptz := date_trunc('minute', clock_timestamp()); s int;
begin
  -- one pg_cron run a minute: a look every 5 s from 8 s to 43 s, and one at 56 s for the next
  -- minute's calls (SOLAR-711). Each look commits, so a re-call's request goes out at once (pg_net
  -- sends committed rows). A '5 seconds' job would write 17,280 cron log rows a day into the table
  -- job-check reads (SOLAR-690 review). No SET clause: a procedure with one cannot commit; every
  -- name here is schema-qualified.
  for s in select unnest(array[8, 13, 18, 23, 28, 33, 38, 43, 56]) loop
    perform pg_sleep(greatest(0, extract(epoch from m + make_interval(secs => s) - clock_timestamp())));
    perform private.reader_watch(clock_timestamp());
    commit;
  end loop;
end $procedure$;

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
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '4-59/5 * * * *',     $c$select billing.delete_due()$c$),
    ('billing-run',          '3-59/5 4-5 * * *',   $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
    ('ensure-partitions',    '7 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '6 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
    ('history-totals',       '15 2 * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('grid-off',             '10 4 * * *',         $c$select private.grid_off_update_all()$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '7-59/15 * * * *',    $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(31)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy');
end $function$;

-- the job: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
