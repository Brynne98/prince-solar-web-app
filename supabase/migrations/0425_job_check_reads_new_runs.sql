-- SOLAR-856 (SOLAR-790 item 2): job_check_inputs read all of cron.job_run_details on every call
-- (139k rows on 8 Dec: 847 ms and 34k blocks a call, 11 calls an hour). cron.job_run_details has
-- only its runid key and belongs to supabase_admin, so no index can be added. Now each call reads,
-- all by that key: the runs added since the last call (runid > the highest seen), the runs it saw
-- unfinished (private.job_runs_pending, until they finish or are purged), and each job's last two
-- finished runs (private.job_runs). So a status pg_cron writes later (a restart's 'failed', a
-- multi-statement job's success turned failure) is read again, and a purged run drops out, as the
-- full scan saw them. Order as 0234/0306: start time newest first, a run with no start first.
-- Run ids that start again (a restored copy) are seen by the newest started run's start time, and
-- everything is read once more; so too after purge-cron-log drops a cached run (once a day). A job
-- keeps its newest start after its rows are purged.
-- purge-cron-log keeps 3 days, was 7.
begin;

create table if not exists private.job_runs (
  jobid      bigint primary key,
  last_start timestamptz,             -- the newest start seen, finished or not
  last_runid bigint,                  -- the newest finished run (start time desc, no start first)
  prev_runid bigint                   -- the one before it
);
create table if not exists private.job_runs_pending (
  runid bigint primary key,           -- a run seen not finished: read again on each call
  jobid bigint not null
);
create table if not exists private.job_runs_mark (
  id       boolean primary key default true check (id),
  hi       bigint not null,           -- the highest run id seen
  anchor   bigint,                    -- the highest run id seen with a start time, and that start:
  anchor_start timestamptz,           -- another start there, or the run gone while under 3 days old,
                                      -- = run ids started again (a restored copy)
  reread   boolean not null default false  -- a run looked up last call was gone (purged meanwhile)
);
revoke all on private.job_runs, private.job_runs_pending, private.job_runs_mark from public, anon, authenticated;

create or replace function private.job_runs_read() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  k    private.job_runs_mark;
  hi   bigint;
  top  bigint;
  a_id bigint;
  a_at timestamptz;
  a_now timestamptz;
  a_found boolean := false;
  known bigint[];
  gone  boolean;
begin
  select * into k from private.job_runs_mark for update;
  select max(r.runid) into top from cron.job_run_details r;             -- the key's last entry
  hi := k.hi;
  if k.anchor is not null then
    select true, r.start_time into a_found, a_now from cron.job_run_details r where r.runid = k.anchor;
    a_found := coalesce(a_found, false);
  end if;
  -- first call, or run ids started again (a restored copy): forget everything, read everything once.
  -- The anchor has a start time, so a 'starting' run that gets one later is not taken for a restart;
  -- purge-cron-log drops only runs ended 3 days ago, so a younger anchor gone is a restart too.
  -- No anchor while runs exist (all still starting): no way to tell, so read everything too.
  if hi is null or top < hi
     or (k.anchor is null and top is not null)
     or (k.anchor is not null and ((a_found and a_now is distinct from k.anchor_start)
         or (not a_found and k.anchor_start > now() - interval '3 days'))) then
    delete from private.job_runs;
    delete from private.job_runs_pending;
    hi := 0;
  -- a cached finished run was purged: read everything once, so each job's last two are found
  -- again among what is left, as the full scan would (last starts are kept)
  -- (a count per id: a plain not-exists became a hash anti join over the whole log)
  -- (also when last call's lookups missed one: a purge between its statements)
  elsif k.reread or exists (select 1 from private.job_runs j, unnest(array[j.last_runid, j.prev_runid]) u(id),
                lateral (select count(*) as n from cron.job_run_details r where r.runid = u.id) f
                 where u.id is not null and f.n = 0) then
    hi := 0;
  end if;

  -- runs to look at, all by the key: new ones as a key range, the rest (seen going, each job's last
  -- two finished) as single lookups, so no plan can turn them into a scan of the whole log
  select coalesce(array_agg(distinct u.id), '{}') into known
    from (select p.runid as id from private.job_runs_pending p
          union all select j.last_runid from private.job_runs j
          union all select j.prev_runid from private.job_runs j) u
   where u.id is not null and u.id <= hi;
  with runs as materialized (
    select r.runid, r.jobid, r.status, r.start_time from cron.job_run_details r where r.runid > hi
    union all
    select r.runid, r.jobid, r.status, r.start_time
      from unnest(known) u(id)
      cross join lateral (select r.runid, r.jobid, r.status, r.start_time        -- limit 1: kept a
                            from cron.job_run_details r where r.runid = u.id limit 1) r  -- lookup, never a join
  ), fin as (
    select x.jobid, x.runid,
           row_number() over (partition by x.jobid order by x.start_time desc nulls first, x.runid desc) as rn
      from runs x where x.status in ('succeeded', 'failed')
  ), starts as (
    select x.jobid, max(x.start_time) as s from runs x group by x.jobid
  ), jobs as (
    select x.jobid from runs x union select j.jobid from private.job_runs j
  ), upd as (
    insert into private.job_runs as t (jobid, last_start, last_runid, prev_runid)
    select j.jobid, s.s, l.runid, p.runid
      from jobs j
      left join starts s on s.jobid = j.jobid
      left join fin l on l.jobid = j.jobid and l.rn = 1
      left join fin p on p.jobid = j.jobid and p.rn = 2
    on conflict (jobid) do update set
      -- a full read gives each job's true newest start; a job with no rows left keeps its last
      last_start = case when hi = 0 then coalesce(excluded.last_start, t.last_start)
                        else greatest(t.last_start, excluded.last_start) end,
      last_runid = excluded.last_runid, prev_runid = excluded.prev_runid
    returning 1
  ), pend_del as (
    delete from private.job_runs_pending p
     where not exists (select 1 from runs x where x.runid = p.runid and x.status not in ('succeeded', 'failed'))
    returning 1
  )
  insert into private.job_runs_pending (runid, jobid)
  select x.runid, x.jobid from runs x where x.status not in ('succeeded', 'failed')   -- upd and pend_del run too (WITH)
  on conflict (runid) do nothing;

  -- a run looked up above may have been purged after this call's check: read everything next call
  select exists (select 1 from unnest(known) u(id),
                 lateral (select count(*) as n from cron.job_run_details r where r.runid = u.id) f
                  where f.n = 0) into gone;
  -- the anchor: the newest run with a start time (walked back by the key from the top)
  select r.runid, r.start_time into a_id, a_at
    from cron.job_run_details r where r.start_time is not null order by r.runid desc limit 1;
  insert into private.job_runs_mark (id, hi, anchor, anchor_start, reread)
  values (true, coalesce(top, hi), a_id, a_at, gone)
  on conflict (id) do update set hi = excluded.hi, anchor = excluded.anchor, anchor_start = excluded.anchor_start,
    reread = excluded.reread;
  -- jobs gone from pg_cron (index-fix is made and removed, 0424)
  delete from private.job_runs j where not exists (select 1 from cron.job c where c.jobid = j.jobid);
  delete from private.job_runs_pending p where not exists (select 1 from cron.job c where c.jobid = p.jobid);

  return (select coalesce(jsonb_agg(jsonb_build_object(
             'job', c.jobname, 'schedule', c.schedule, 'active', c.active,
             'last_start', j.last_start,
             'last_status', l.status,
             'prev_status', p.status,
             'last_end', l.end_time,
             'message', left(regexp_replace(coalesce(l.return_message, ''), '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), 200))
             order by c.jobname), '[]')
            from cron.job c
            left join private.job_runs j on j.jobid = c.jobid
            left join lateral (select r.status, r.end_time, r.return_message from cron.job_run_details r
                                where r.runid = j.last_runid limit 1) l on true
            left join lateral (select r.status from cron.job_run_details r
                                where r.runid = j.prev_runid limit 1) p on true);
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
