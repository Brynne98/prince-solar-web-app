-- SOLAR-790 item 2 (Q2): job_check_inputs read all of cron.job_run_details on every call (139k rows
-- on 8 Dec: 847 ms and 34k blocks a call, 11 calls an hour). cron.job_run_details has only its runid
-- key and belongs to supabase_admin, so no index can be added. Now each call reads only the runs
-- from where the last call stopped, by that key: private.job_runs keeps, per job, its last start and
-- its last two finished runs (by start time, as 0234/0306 read them); private.job_runs_mark keeps the
-- runid to read from: the lowest run still going at the last call (one under a day old), else the
-- highest seen + 1. A job keeps its known last start after purge-cron-log drops its rows.
-- purge-cron-log keeps 3 days, was 7.
begin;

create table if not exists private.job_runs (
  jobid        bigint primary key,
  last_start   timestamptz,          -- the newest start seen, finished or not
  last_runid   bigint,               -- the newest finished run (by start time)
  last_status  text,
  last_started timestamptz,
  last_end     timestamptz,
  last_msg     text,
  prev_runid   bigint,               -- the one before it
  prev_status  text,
  prev_started timestamptz
);
create table if not exists private.job_runs_mark (
  id    boolean primary key default true check (id),
  runid bigint not null
);
revoke all on private.job_runs, private.job_runs_mark from public, anon, authenticated;

create or replace function private.job_runs_read() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  from_id bigint;
  top_id  bigint;
  next_id bigint;
begin
  select k.runid into from_id from private.job_runs_mark k for update;
  select max(r.runid) into top_id from cron.job_run_details r;           -- the key's last entry
  -- first call, or pg_cron's run ids started again (a restored copy): read everything once
  if from_id is null or top_id < from_id - 1 then
    from_id := 0;
    delete from private.job_runs;
  end if;

  create temp table if not exists job_runs_new (runid bigint, jobid bigint, status text, start_time timestamptz,
                                                end_time timestamptz, return_message text) on commit drop;
  truncate job_runs_new;
  insert into job_runs_new
  select r.runid, r.jobid, r.status, r.start_time, r.end_time, r.return_message
    from cron.job_run_details r
   where r.runid >= from_id;                                             -- by the key: only new runs

  with fin0 as (                                                         -- new finished runs, and the two kept
    select n.jobid, n.runid, n.status, n.start_time, n.end_time, n.return_message, 0 as k
      from job_runs_new n where n.status in ('succeeded', 'failed')
    union all
    select j.jobid, j.last_runid, j.last_status, j.last_started, j.last_end, j.last_msg, 1
      from private.job_runs j where j.last_runid is not null
    union all
    select j.jobid, j.prev_runid, j.prev_status, j.prev_started, null, null, 2
      from private.job_runs j where j.prev_runid is not null
  ), fin as (                                                            -- a run read again (the mark held back) counts once
    select distinct on (f.jobid, f.runid) f.jobid, f.runid, f.status, f.start_time, f.end_time, f.return_message
      from fin0 f order by f.jobid, f.runid, f.k
  ), ranked as (
    select f.*, row_number() over (partition by f.jobid order by f.start_time desc nulls last, f.runid desc) as rn
      from fin f
  ), jobs as (
    select n.jobid from job_runs_new n union select f.jobid from fin f
  )
  insert into private.job_runs as t (jobid, last_start, last_runid, last_status, last_started, last_end, last_msg,
                                      prev_runid, prev_status, prev_started)
  select j.jobid,
         (select max(n.start_time) from job_runs_new n where n.jobid = j.jobid),
         l.runid, l.status, l.start_time, l.end_time, l.return_message,
         p.runid, p.status, p.start_time
    from jobs j
    left join ranked l on l.jobid = j.jobid and l.rn = 1
    left join ranked p on p.jobid = j.jobid and p.rn = 2
  on conflict (jobid) do update set
    last_start = greatest(t.last_start, excluded.last_start),
    last_runid = excluded.last_runid, last_status = excluded.last_status, last_started = excluded.last_started,
    last_end = excluded.last_end, last_msg = excluded.last_msg,
    prev_runid = excluded.prev_runid, prev_status = excluded.prev_status, prev_started = excluded.prev_started;

  -- next call starts at the oldest run still going (under a day old: one left 'running' by a crash
  -- must not hold the mark back for ever), else after the newest seen
  select coalesce(min(n.runid) filter (where n.status not in ('succeeded', 'failed')
                                         and coalesce(n.start_time, now()) > now() - interval '1 day'),
                  max(n.runid) + 1, from_id)
    into next_id from job_runs_new n;
  insert into private.job_runs_mark (id, runid) values (true, next_id)
    on conflict (id) do update set runid = excluded.runid;
  -- jobs gone from pg_cron (index-fix is made and removed, 0424)
  delete from private.job_runs r where not exists (select 1 from cron.job j where j.jobid = r.jobid);

  return (select coalesce(jsonb_agg(jsonb_build_object(
             'job', j.jobname, 'schedule', j.schedule, 'active', j.active,
             'last_start', r.last_start,
             'last_status', r.last_status,
             'prev_status', r.prev_status,
             'last_end', r.last_end,
             'message', left(regexp_replace(coalesce(r.last_msg, ''), '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), 200))
             order by j.jobname), '[]')
            from cron.job j left join private.job_runs r on r.jobid = j.jobid);
end $$;
revoke all on function private.job_runs_read() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.job_check_inputs()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  d    date := (now() at time zone plants.market_tz())::date;
  m    private.job_check_mark;
  c    bigint; f bigint;
  jobs jsonb := '[]';
  fn_calls_state jsonb := '[]';
begin
  select x.calls, x.failed into c, f from plants.calls_on(d) x;
  select * into m from private.job_check_mark for update;
  insert into private.job_check_mark as t values (true, now(), d, c, f)
    on conflict (id) do update set at = excluded.at, day = excluded.day, calls = excluded.calls, failed = excluded.failed;

  if to_regclass('cron.job') is not null then
    jobs := private.job_runs_read();                                    -- 0425: only the runs since the last call
  end if;

  delete from private.fn_calls where at < now() - interval '2 days';
  if to_regclass('net._http_response') is not null then
    fn_calls_state := private.fn_call_states();
  end if;

  -- a function reached this database: its jobs may run (0339). Last, so the row is not held through the scans
  perform public.jobs_renew();
  return jsonb_build_object(
    'now', now(),
    'shards', (select coalesce(jsonb_agg(jsonb_build_object('shard', s.shard,
                 'last_at', plants.run_last_at(s.shard, d - 1))
                 order by s.shard), '[]')
                 from private.poll_shards() s),
    'jobs', jobs,
    'calls', fn_calls_state,
    'vendor', jsonb_build_object(
      'calls', case when m.day = d then c - m.calls else c end,
      'failed', case when m.day = d then f - m.failed else f end,
      'since', m.at),
    -- kinds with no msg.kinds row for a channel (SOLAR-672): msg.route_event leaves their email
    -- 'queued' and an alert's pop-up unhandled (pushed_at null), and nothing sends them. Rows
    -- over a day (email) or an hour (pop-up) old drop out, so a kind set up again clears.
    'unset_kinds', (select coalesce(jsonb_agg(jsonb_build_object('channel', u.channel, 'kind', u.kind,
                      'waiting', u.waiting, 'oldest', u.oldest) order by u.channel, u.kind), '[]')
                      from (select 'email' as channel, q.kind, count(*) as waiting, min(q.due_at) as oldest
                              from public.email_queue q
                             where q.status = 'queued' and q.due_at <= now() - interval '10 minutes'
                               and q.due_at > now() - interval '1 day'
                             group by q.kind
                            union all
                            select 'push', q.kind, count(*), min(q.created_at)
                              from public.email_queue q
                             where q.pushed_at is null and q.user_id is not null and private.is_alert(q.kind)
                               and q.created_at > now() - interval '1 hour' and q.created_at <= now() - interval '5 minutes'
                             group by q.kind) u),
    -- reader groups called again by reader_watch in the last hour (SOLAR-690)
    'reader_recalls', (select count(*) from private.reader_starts r where r.recalled_at > now() - interval '1 hour'),
    -- the check longest due for its email and not sent (SOLAR-758); error-alert mails every minute
    'mail_due', (select min(due_at) from private.checks_due(now())),
    'checks', (select coalesce(jsonb_object_agg(name, jsonb_build_object('failing', failing, 'since', since)), '{}')
                 from private.job_checks));
end $function$;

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
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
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
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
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

-- the jobs (purge-cron-log to 3 days): run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
