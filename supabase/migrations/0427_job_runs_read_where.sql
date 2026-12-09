-- SOLAR-856 hotfix (v0.78.83): job_runs_read's first-call reset (`delete from private.job_runs;`)
-- had no WHERE. pg-safeupdate, loaded for PostgREST's role on production, refuses that, so every
-- job-check run since v0.78.81 crashed ("job_check_inputs: DELETE requires a WHERE clause").
-- scripts/where-check.mjs (npm test) now refuses any DELETE/UPDATE with no WHERE in a schema file.
begin;

CREATE OR REPLACE FUNCTION private.job_runs_read()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    -- `where true`: PostgREST's role has pg-safeupdate, which refuses a DELETE with no WHERE
    delete from private.job_runs where true;
    delete from private.job_runs_pending where true;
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
end $function$;

commit;
