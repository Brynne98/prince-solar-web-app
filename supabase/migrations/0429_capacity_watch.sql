-- SOLAR-870: the capacity watch (SOLAR-857: the 1 GB plan holds about 800-900 inverters with 0426).
-- job_check_costs gives job-check the inverters polled now and the last 24 h's statement timeouts,
-- poll runs over 50 s and poll runs that never logged their end; job-check judges two checks from it,
-- capacity:inverters (>= 640, 80%) and capacity:slow (any of the others), and error-alert mails each
-- by name as it starts failing (private.checks_due), as every other check. The functions note each
-- database call the statement timeout cut as kind statement_timeout (db.ts, pgdb.ts).
begin;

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
  cron_timeouts int := 0;
begin
  -- the background runs' log over 2 days (here, not on the runs' own path: SOLAR-794)
  delete from private.fn_runs where started_at < now() - interval '2 days';
  -- pg_cron's log is on the live project only
  if to_regclass('cron.job_run_details') is not null then
    select coalesce(jsonb_agg(jsonb_build_object('job', j.jobname, 'schedule', j.schedule, 'runs', x.n, 'max_s', x.mx, 'timeouts', x.tmo)
                              order by j.jobname), '[]')
      into jobs
      from cron.job j
      join (select r.jobid, count(*) as n, round(max(extract(epoch from coalesce(r.end_time, now()) - r.start_time))::numeric, 1) as mx,
                   count(*) filter (where r.return_message ilike '%statement timeout%') as tmo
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
    -- SOLAR-870: cron runs the statement timeout cut, from the same day's log
    select coalesce(sum((x->>'timeouts')::int), 0) into cron_timeouts from jsonb_array_elements(jobs) x;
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
    -- SOLAR-870, the capacity watch: inverters polled now (plants on, not mock), and over the last
    -- 24 h the statement timeouts (cron runs, and every database call the functions saw cut:
    -- errors.ts kind statement_timeout, a retried one too), the poll runs over 50 s and the runs that
    -- started over 2 minutes ago and never logged their end (killed or hung)
    'capacity', (select jsonb_build_object(
               'inverters', (select count(*) from plants.inverter_info v join plants.plant_info p on p.id = v.plant_id
                              where p.brand <> 'mock' and exists (select 1 from plants.now n where n.plant = v.plant_id)),
               'timeouts', cron_timeouts + coalesce((select sum(e.n) from private.error_notes e
                                                      where e.at > now() - interval '24 hours' and e.kind = 'statement_timeout'), 0),
               'poll_over_50', count(*) filter (where r.finished_at - r.started_at > interval '50 seconds'),
               'poll_unlogged', (select count(*) from private.reader_starts x
                                  where x.started_at > now() - interval '24 hours' and x.started_at < now() - interval '2 minutes'
                                    and not exists (select 1 from private.poll_runs y where y.minute = x.minute and y.shard = x.shard)),
               'poll_max_s', round(max(extract(epoch from r.finished_at - r.started_at))::numeric, 1))
               from private.poll_runs r where r.started_at > now() - interval '24 hours'),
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

commit;
