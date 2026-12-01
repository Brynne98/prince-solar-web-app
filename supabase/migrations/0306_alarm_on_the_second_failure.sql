-- SOLAR-711: an alarm only when the next run fails too. job-check reads a pg_cron job's last two
-- finished runs (prev_status) and a timed call's last two answers per shard, kept on private.fn_calls
-- for 2 days (pg_net keeps answers 6 hours): one failure keeps the
-- check's state, the second in a row fails it, a success clears it. The checks for work pending past
-- a limit (a reader group silent 5 min, a missed cron start, a stuck outbox lane) are as before.
-- Also gone: the 'email' key kept for the job-check from before 0296.

begin;

alter table private.fn_calls add column if not exists outcome text, add column if not exists error text;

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
    ), ends as (                                                         -- 0234; the last two (0306)
      select r.jobid, r.status, r.end_time, r.return_message,
             row_number() over (partition by r.jobid order by r.start_time desc) as rn
        from cron.job_run_details r
       where r.status in ('succeeded', 'failed')
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'job', j.jobname, 'schedule', j.schedule, 'active', j.active,
             'last_start', s.last_start,                                 -- 0234
             'last_status', l.status,
             'prev_status', p.status,                                    -- 0306: a job fails on two runs in a row
             'last_end', l.end_time,
             'message', left(regexp_replace(coalesce(l.return_message, ''), '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), 200))
             order by j.jobname), '[]')
      into jobs
      from cron.job j
      left join starts s on s.jobid = j.jobid                            -- 0234
      left join ends l on l.jobid = j.jobid and l.rn = 1                 -- 0234
      left join ends p on p.jobid = j.jobid and p.rn = 2;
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
    'checks', (select coalesce(jsonb_object_agg(name, jsonb_build_object('failing', failing, 'since', since)), '{}')
                 from private.job_checks));
end $function$;

CREATE OR REPLACE FUNCTION private.fn_call_states()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
begin
  -- plpgsql, not sql: net._http_response is missing on the local stack, and a sql body is
  -- checked when it is created.
  -- 0306: each call's outcome is kept on its row once known. pg_net keeps answers 6 hours, and a
  -- job called a few times a day (history check, trim) needs its call before last too.
  update private.fn_calls f
     set outcome = case when r.timed_out then 'timeout' when r.error_msg is not null then 'error'
                        when r.status_code between 200 and 299 then 'ok' else r.status_code::text end,
         error = nullif(left(coalesce(r.error_msg, ''), 200), '')
    from net._http_response r
   where r.id = f.id and f.outcome is null;
  -- within pg_net's 6 hours only: an older call's answer may simply be gone (the calls from before
  -- 0306), and stays undecided
  update private.fn_calls f set outcome = 'no answer'
   where f.outcome is null and f.at < now() - f.timeout_ms * interval '1 millisecond' - interval '2 minutes'
     and f.at > now() - interval '5 hours'
     and not exists (select 1 from net._http_response r where r.id = f.id);

  return (with decided as (
    select f.fn, f.shard, f.at, nullif(f.outcome, 'ok') as bad, f.error,
           row_number() over (partition by f.fn, f.shard order by f.at desc) as rn
      from private.fn_calls f
     where f.outcome is not null
  ), last as (
    -- a shard counts while its last call is within 5 hours of its function's last call: the group
    -- counts of history's queue and the reader change, and an old shard's last call stays 2 days
    select l.* from (select * from decided where rn = 1) l
     where l.at > (select max(x.at) from decided x where x.fn = l.fn and x.rn = 1) - interval '5 hours'
  ), shard_state as (
    -- a shard fails when its last two calls were both bad; its last good clears it; one bad call
    -- alone keeps the state (null)
    select d.fn, d.shard,
           case when bool_or(d.bad is not null) filter (where d.rn = 1) is not true then false
                when bool_or(d.bad is not null) filter (where d.rn = 2) then true end as failing
      from decided d
     where d.rn <= 2 and exists (select 1 from last l where l.fn = d.fn and l.shard is not distinct from d.shard)
     group by d.fn, d.shard
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'fn', fns.fn,
           'failing', (select case when bool_or(s.failing) then true when bool_and(s.failing is not null) then false end
                         from shard_state s where s.fn = fns.fn),
           'result', (select string_agg(distinct l.bad, ',') from last l where l.fn = fns.fn),
           'error', (select max(l.error) from last l where l.fn = fns.fn and l.bad is not null),
           'last_call', (select max(l.at) from last l where l.fn = fns.fn),
           'failed_1h', (select count(*) from decided d where d.fn = fns.fn and d.bad is not null and d.bad <> 'no answer'
                                                         and d.at > now() - interval '1 hour'))
           order by fns.fn), '[]')
    from (select distinct fn from private.fn_calls where at > now() - interval '2 days') fns);
end $function$;

commit;
