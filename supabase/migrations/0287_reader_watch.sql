-- SOLAR-690 (step 2, R22): the reader's watchdog.
-- A day of production showed 4 reader groups starting 62-160 s late and most :x2/:x7 minutes
-- starting about 10 s late, beside job-check's call.
-- 1. The reader marks each group's start (poll_run_started, private.reader_starts).
-- 2. private.reader_watch(), every 5 s from 8 s past the minute (reader_watch_minute, one cron run a
--    minute): a group not started by 8 s is called once more; each re-call is kept, and job-check
--    fails at more than 5 an hour.
-- 3. job-check's call moves to 30 s past its minute.

create table private.reader_starts (
  minute      timestamptz not null,
  shard       int not null,
  shards      int,
  started_at  timestamptz,
  recalled_at timestamptz,
  primary key (minute, shard)
);
alter table private.reader_starts enable row level security;
create index reader_starts_recalled on private.reader_starts (recalled_at) where recalled_at is not null;

CREATE OR REPLACE FUNCTION public.poll_run_started(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer, p_recall boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r private.reader_starts;
begin
  -- false: reader_watch has called this group again for the minute, so the late original stops
  -- (two runs would both write the logins' outcomes, SOLAR-690 review)
  insert into private.reader_starts as x (minute, shard, shards, started_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set started_at = coalesce(x.started_at, excluded.started_at)
  returning * into r;
  return p_recall or r.recalled_at is null;
end $function$;
revoke all on function public.poll_run_started(bigint, integer, integer, boolean) from public, anon, authenticated;
grant execute on function public.poll_run_started(bigint, integer, integer, boolean) to service_role;

CREATE OR REPLACE FUNCTION private.reader_watch(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m timestamptz := date_trunc('minute', p_at);
  n_shards int;
  s int;
  n int := 0;
begin
  -- a group the reader has not started by 8 s past the minute is called once more, so its plants
  -- are saved by about 15 s, before any page's second ask (12-42 s, again 5 s later; R22). The
  -- late original, if it comes, stops (poll_run_started); the re-call carries its minute.
  if p_at < m + interval '8 seconds' or p_at >= m + interval '45 seconds' then return 0; end if;
  -- the groups as this minute's runs numbered them, so a count that changed since names the same groups
  n_shards := coalesce((select max(x.shards) from private.reader_starts x where x.minute = m),
                       (select max(ps.shards) from private.poll_shards() ps), 0);
  for s in select generate_series(0, n_shards - 1) loop
    insert into private.reader_starts as r (minute, shard, shards, recalled_at)
    select m, s, n_shards, p_at
     where not exists (select 1 from private.reader_starts x where x.minute = m and x.shard = s)
    on conflict (minute, shard) do nothing;
    if found then
      perform private.call_fn('poll', jsonb_build_object('shard', s, 'shards', n_shards, 'delay_ms', 0,
                                                         'recall', true, 'ts', extract(epoch from m)::bigint), 55000);
      n := n + 1;
    end if;
  end loop;
  if extract(minute from m) = 0 and p_at < m + interval '13 seconds' then
    delete from private.reader_starts where minute < m - interval '2 days';
  end if;
  return n;
end $function$;
revoke all on function private.reader_watch(timestamptz) from public, anon, authenticated;

CREATE OR REPLACE PROCEDURE private.reader_watch_minute()
 LANGUAGE plpgsql
AS $procedure$
declare m timestamptz := date_trunc('minute', clock_timestamp()); s int;
begin
  -- one pg_cron run a minute, a look every 5 s from 8 s to 43 s; each look commits, so a re-call's
  -- request goes out at once (pg_net sends committed rows). A '5 seconds' job would write 17,280
  -- cron log rows a day into the table job-check reads (SOLAR-690 review). No SET clause: a procedure
  -- with one cannot commit; every name here is schema-qualified.
  for s in select generate_series(8, 43, 5) loop
    perform pg_sleep(greatest(0, extract(epoch from m + make_interval(secs => s) - clock_timestamp())));
    perform private.reader_watch(clock_timestamp());
    commit;
  end loop;
end $procedure$;
revoke all on procedure private.reader_watch_minute() from public, anon, authenticated;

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
    with starts as (                                                     -- 0234
      select r.jobid, max(r.start_time) as last_start from cron.job_run_details r group by r.jobid
    ), ends as (                                                         -- 0234
      select distinct on (r.jobid) r.jobid, r.status, r.end_time, r.return_message
        from cron.job_run_details r
       where r.status in ('succeeded', 'failed')
       order by r.jobid, r.start_time desc
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'job', j.jobname, 'schedule', j.schedule, 'active', j.active,
             'last_start', s.last_start,                                 -- 0234
             'last_status', l.status,
             'last_end', l.end_time,
             'message', left(regexp_replace(coalesce(l.return_message, ''), '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), 200))
             order by j.jobname), '[]')
      into jobs
      from cron.job j
      left join starts s on s.jobid = j.jobid                            -- 0234
      left join ends l on l.jobid = j.jobid;                             -- 0234
  end if;

  delete from private.fn_calls where at < now() - interval '2 days';
  if to_regclass('net._http_response') is not null then
    fn_calls_state := private.fn_call_states();
  end if;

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
    'email', (select jsonb_build_object('waiting', count(*), 'oldest_due', min(due_at))
                from public.email_queue where status = 'queued' and due_at <= now() - interval '10 minutes'),
    -- reader groups called again by reader_watch in the last hour (SOLAR-690)
    'reader_recalls', (select count(*) from private.reader_starts r where r.recalled_at > now() - interval '1 hour'),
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
  for j in select * from (values
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '*/5 * * * *',        $c$select billing.delete_due()$c$),
    ('billing-run',          '*/5 4-5 * * *',      $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    ('ensure-partitions',    '0 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '5 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    ('history-totals',       '15 2 * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('grid-off',             '10 4 * * *',         $c$select private.grid_off_update_all()$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '*/15 * * * *',       $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    ('rollup-old-days',      '*/5 5-7 * * *',      $c$call private.rollup_old_days(31)$c$),
    ('reader',               '* * * * *',          $c$select private.call_fn('poll', jsonb_build_object('shard', s.shard, 'shards', s.shards, 'delay_ms', s.delay_ms), 55000) from private.poll_shards() s$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy');
  -- the two old history engines (SOLAR-686 H1, H23): by name
  perform cron.unschedule(jobname) from cron.job
   where jobname in ('recover', 'billing-history', 'first-load-continue', 'plant-energy');
end $function$;

-- job-check at 30 s, reader-watch on: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;
