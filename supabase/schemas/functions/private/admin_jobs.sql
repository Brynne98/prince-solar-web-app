CREATE OR REPLACE FUNCTION private.admin_jobs(p_prev jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  top bigint;
  seen bigint := coalesce((p_prev->>'top')::bigint, 0);
  open bigint;
  jobs jsonb;
  reader jsonb;
begin
  -- plpgsql: a local stack has no pg_cron
  if to_regclass('cron.job_run_details') is null then return null; end if;
  -- in one look: the newest run, and the first still to end. One cut off never ends, so: a day at most,
  -- and 5,000 runs for one with no start time yet.
  select coalesce(max(x.top), 0), min(r.runid) into top, open
    from (select max(d.runid) as top from cron.job_run_details d) x
    left join cron.job_run_details r on r.runid > case when x.top < seen then 0 else seen end and r.runid > x.top - 5000
     and r.status not in ('succeeded', 'failed') and (r.start_time is null or r.start_time > now() - interval '1 day');
  if top < seen then seen := 0; p_prev := null; end if;   -- a restored copy numbers its runs again
  -- the reader's own time: cron only waits and sends its calls
  select jsonb_build_object('last', r.started, 'seconds', r.s, 'failed', r.failed) into reader
    from (select min(p.started_at) started, round(extract(epoch from max(p.finished_at) - min(p.started_at))::numeric, 1) s,
                 bool_or(p.error is not null) failed
            from private.poll_runs p where p.minute > now() - interval '15 minutes'
           group by p.minute having bool_and(p.finished_at is not null) and count(*) >= max(p.shards) order by p.minute desc limit 1) r;
  -- the runs since the last snapshot, by run number; a job with none keeps what was known of it
  with runs as (
    select distinct on (r.jobid) r.jobid, r.start_time, r.end_time, r.status
      from cron.job_run_details r
     where r.runid > seen and r.status in ('succeeded', 'failed')
     order by r.jobid, r.start_time desc
  )
  select coalesce(jsonb_object_agg(j.jobname, jsonb_build_object(
           'schedule', j.schedule, 'active', j.active,
           'last', case when r.jobid is null then p_prev->'jobs'->j.jobname->'last' else to_jsonb(r.start_time) end,
           'status', case when r.jobid is null then p_prev->'jobs'->j.jobname->'status' else to_jsonb(r.status) end,
           -- a job that waits or only sends a call: its work runs elsewhere and its time is not kept
           'seconds', case when j.command ~ 'call_fn|reader_watch|reader_call|pg_sleep' then null
                           when r.jobid is null then p_prev->'jobs'->j.jobname->'seconds'
                           else to_jsonb(round(extract(epoch from r.end_time - r.start_time)::numeric, 1)) end,
           -- and the answer to its last call
           'call', c.outcome)), '{}')
    into jobs
    from cron.job j
    left join runs r on r.jobid = j.jobid
    left join lateral (
      -- the last calls answered, sent together (one transaction)
      select case when bool_or(x.outcome <> 'ok') then 'failed' when count(*) > 0 then 'ok' end as outcome
        from (select f.outcome, f.at, max(f.at) over () as last from private.fn_calls f
               where f.outcome is not null
                 and f.fn = substring(j.command from 'call_fn\(''([^/'']+)')
                            || coalesce(':' || coalesce(substring(j.command from '"task":"(\w+)"'),
                                                         substring(j.command from '''task'', ''(\w+)''')), '')) x
       where x.at = x.last
    ) c on true
   where j.jobname is not null;
  return jsonb_build_object('top', coalesce(open - 1, top), 'jobs', jobs, 'reader', reader);
end $function$;
