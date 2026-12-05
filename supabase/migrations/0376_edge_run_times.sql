-- SOLAR-794 C follow-up: the run time of background edge runs. pg_cron sees a job that calls an edge
-- function end within 5 s (call_fn), while the function works on in the background; one that overlaps
-- its next run, or never ends, was invisible.
--   private.fn_runs        one row per background run (serve, _shared/errors.ts; not poll, which has its
--                          own timing): its id (made by the run), function, task, shard, start and end. Kept 2 days (trimmed by
--                          job_check_costs every 5 minutes, off the runs' own path).
--   public.fn_run_start / fn_run_end   the run's marks, service_role only
--   public.job_check_costs 'edge': per function and task, longest run, overlaps and hung runs (24 h)
--                          and its inverters read: only those with a live block that day (live_s > 0),
--                          so a history backfill's blocks don't spread the day's calls thinner
-- job-check judges them (judgeCosts edge-run:<fn>).
-- Migration number is a placeholder until control gives the pair.
-- Going back: job_check_costs as 0375 left it; drop the two functions and the table.

begin;
set local lock_timeout = '5s';

create table if not exists private.fn_runs (
  id uuid primary key,
  fn text not null,
  task text,
  shard int,
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  status int
);
create index if not exists fn_runs_started on private.fn_runs (started_at);
create index if not exists fn_runs_key on private.fn_runs (fn, task, shard, started_at, id) include (ended_at);
alter table private.fn_runs enable row level security;
revoke all on private.fn_runs from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.fn_run_start(p_id uuid, p_fn text, p_task text, p_shard integer, p_started timestamp with time zone)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- after its end (the marks race): the row is whole already
  insert into private.fn_runs (id, fn, task, shard, started_at) values (p_id, left(p_fn, 60), left(p_task, 60), p_shard, p_started)
  on conflict (id) do nothing
$function$;

CREATE OR REPLACE FUNCTION public.fn_run_end(p_id uuid, p_fn text, p_task text, p_shard integer, p_started timestamp with time zone, p_status integer)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the whole run, whether its start landed or not
  insert into private.fn_runs as r (id, fn, task, shard, started_at, ended_at, status)
  values (p_id, left(p_fn, 60), left(p_task, 60), p_shard, p_started, now(), p_status)
  on conflict (id) do update set ended_at = now(), status = excluded.status where r.ended_at is null
$function$;

CREATE OR REPLACE FUNCTION public.job_check_costs()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  tz text := plants.market_tz();
  y date := (now() at time zone tz)::date - 1;
  lo bigint := public.day_start_epoch_tz(y, tz);
  hi bigint := public.day_start_epoch_tz(y + 1, tz);
  midnight timestamptz := (now() at time zone tz)::date::timestamp at time zone tz;
  jobs jsonb;
  mid jsonb;
begin
  -- the background runs' log over 2 days (here, not on the runs' own path: SOLAR-794)
  delete from private.fn_runs where started_at < now() - interval '2 days';
  -- pg_cron's log is on the live project only
  if to_regclass('cron.job_run_details') is not null then
    select coalesce(jsonb_agg(jsonb_build_object('job', j.jobname, 'schedule', j.schedule, 'runs', x.n, 'max_s', x.mx)
                              order by j.jobname), '[]')
      into jobs
      from cron.job j
      join (select r.jobid, count(*) as n, round(max(extract(epoch from coalesce(r.end_time, now()) - r.start_time))::numeric, 1) as mx
              from cron.job_run_details r
             where r.start_time > now() - interval '24 hours'
             group by r.jobid) x on x.jobid = j.jobid
     where j.active;
    select jsonb_build_object('at', r.start_time, 's', round(extract(epoch from r.end_time - r.start_time)::numeric, 1))
      into mid
      from cron.job_run_details r join cron.job j on j.jobid = r.jobid
     where j.jobname = 'plant-now' and r.start_time >= midnight and r.start_time < midnight + interval '1 minute'
       and r.end_time is not null
     order by r.start_time limit 1;
  end if;
  return jsonb_build_object(
    'calls', (select jsonb_build_object('day', y, 'calls', c.calls, 'inverters',
                -- an inverter read that day has a block in it: found at its first block, not counted over all
                coalesce(nullif((select count(*) from plants.inverter_info v join plants.plant_info p on p.id = v.plant_id
                  where p.brand <> 'mock'
                    and exists (select 1 from plants.inverter_5m i where i.plant_id = v.plant_id and i.sn = v.sn and i.ts >= lo and i.ts < hi
                                and i.live_s > 0)), 0),
                  (select count(*) from plants.inverter_info v join plants.plant_info p on p.id = v.plant_id
                    where p.brand <> 'mock' and exists (select 1 from plants.now n where n.plant = v.plant_id))))
                from plants.calls_on(y) c),
    'jobs', jobs,
    'trend_lag_s', (select max(extract(epoch from now() - n.trends_at))::int from plants.now n),
    'midnight', coalesce(mid, '{}'::jsonb) || jsonb_build_object('behind',
                  (select count(*) from plants.now n cross join lateral (select now() at time zone plants.tz(n.plant) as t) l
                    where l.t::time >= time '00:10' and n.answer->>'day' is distinct from l.t::date::text)),
    -- each background edge run (serve, errors.ts): per function and task, in the last 24 hours, the
    -- longest finished run, the runs that started while the one before on the same shard was still going,
    -- and the runs started over 10 minutes ago that never ended (a killed or hung worker)
    'edge', (select coalesce(jsonb_agg(jsonb_build_object('fn', e.k, 'runs', e.n, 'max_s', e.mx, 'overlaps', e.ov, 'hung', e.hung)
                                       order by e.k), '[]')
               from (select r.fn || coalesce(':' || r.task, '') as k, count(*) as n,
                            round(max(extract(epoch from r.ended_at - r.started_at))::numeric, 1) as mx,
                            count(*) filter (where r.prev_end > r.started_at) as ov,
                            -- by the minute they started in: a deploy cuts every run of one minute at once
                            count(distinct date_trunc('minute', r.started_at)) filter (where r.ended_at is null and r.started_at < now() - interval '10 minutes') as hung
                       from (select f.fn, f.task, f.started_at, f.ended_at,
                                    lag(coalesce(f.ended_at, 'infinity')) over (partition by f.fn, f.task, f.shard order by f.started_at, f.id) as prev_end
                               from private.fn_runs f where f.started_at > now() - interval '24 hours') r
                      group by 1) e),
    'growth', (select jsonb_build_object(
                 'at', a.at, 'db', a.db_bytes, 'tables', a.data->'tables',
                 'day_at', b.at, 'day_db', b.db_bytes, 'day_tables', b.data->'tables',
                 'week_at', w.at, 'week_db', w.db_bytes, 'week_tables', w.data->'tables')
                 from (select * from private.admin_snapshot s order by s.at desc limit 1) a
                 left join lateral (select * from private.admin_snapshot s where s.at <= a.at - interval '20 hours'
                                     order by s.at desc limit 1) b on true
                 left join lateral (select * from private.admin_snapshot s where s.at <= a.at - interval '6 days'
                                     order by s.at desc limit 1) w on true));
end $function$;


revoke all on function public.fn_run_start(uuid, text, text, integer, timestamptz) from public, anon, authenticated;
grant execute on function public.fn_run_start(uuid, text, text, integer, timestamptz) to service_role;
revoke all on function public.fn_run_end(uuid, text, text, integer, timestamptz, integer) from public, anon, authenticated;
grant execute on function public.fn_run_end(uuid, text, text, integer, timestamptz, integer) to service_role;

commit;
