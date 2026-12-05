-- SOLAR-794 C: job-check's cost and timing checks read public.job_check_costs():
--   calls        yesterday's SunSynk calls (plants.calls_on) and the inverters read that day (blocks);
--                fake plants' calls are not counted, so neither are their inverters; with none read
--                (SunSynk down all day), the inverters of the plants being read
--   jobs         each active cron job's longest run in the last 24 hours, with its schedule; a run
--                still going counts to now, so a hung one is seen. A job that calls an edge function
--                runs as long as the call (call_fn waits at most 5 s), not the function
--   trend_lag_s  the oldest trends of any plant's answer (plants.now.trends_at), in seconds
--   midnight     the plant builds' run at the market's last midnight, and the plants still on
--                yesterday 10 minutes after their own midnight
--   growth       the database and the biggest tables now, about a day back and about a week back
--                (private.admin_snapshot keeps the first of each of 8 days)
-- job-check judges them (judge, job-check/index.ts).
-- Going back: drop function public.job_check_costs().

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.job_check_costs()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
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
                    and exists (select 1 from plants.inverter_5m i where i.plant_id = v.plant_id and i.sn = v.sn and i.ts >= lo and i.ts < hi)), 0),
                  (select count(*) from plants.inverter_info v join plants.plant_info p on p.id = v.plant_id
                    where p.brand <> 'mock' and exists (select 1 from plants.now n where n.plant = v.plant_id))))
                from plants.calls_on(y) c),
    'jobs', jobs,
    'trend_lag_s', (select max(extract(epoch from now() - n.trends_at))::int from plants.now n),
    'midnight', coalesce(mid, '{}'::jsonb) || jsonb_build_object('behind',
                  (select count(*) from plants.now n cross join lateral (select now() at time zone plants.tz(n.plant) as t) l
                    where l.t::time >= time '00:10' and n.answer->>'day' is distinct from l.t::date::text)),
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

revoke all on function public.job_check_costs() from public, anon, authenticated;
grant execute on function public.job_check_costs() to service_role;

commit;
