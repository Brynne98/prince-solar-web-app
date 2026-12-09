-- SOLAR-870: the capacity watch (SOLAR-857: the 1 GB plan holds about 800-900 inverters with 0426).
-- job_check_costs gives job-check the inverters polled now and the last 24 h's statement timeouts,
-- poll runs over 50 s and poll runs that never logged their end; job-check judges two checks from it,
-- capacity:inverters (>= 640, 80%) and capacity:slow (any of the others), and error-alert mails each
-- by name as it starts failing (private.checks_due), as every other check. The functions note each
-- database call the statement timeout cut as kind statement_timeout (db.ts, pgdb.ts); E1 in
-- error_mail_take leaves that kind out, so one timeout is mailed once, by capacity:slow.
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
    -- one pass over the log: the active jobs' runs, and (SOLAR-870) the runs the statement timeout
    -- cut over every job, a job disabled or removed since too
    select coalesce(jsonb_agg(jsonb_build_object('job', j.jobname, 'schedule', j.schedule, 'runs', x.n, 'max_s', x.mx, 'timeouts', x.tmo)
                              order by j.jobname) filter (where j.active), '[]'),
           coalesce(sum(x.tmo), 0)
      into jobs, cron_timeouts
      from (select r.jobid, count(*) as n, round(max(extract(epoch from coalesce(r.end_time, now()) - r.start_time))::numeric, 1) as mx,
                   count(*) filter (where r.status = 'failed'
                                      and r.return_message ilike '%canceling statement due to statement timeout%') as tmo
              from cron.job_run_details r
             where r.start_time > now() - interval '24 hours'
             group by r.jobid) x
      left join cron.job j on j.jobid = x.jobid;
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
    -- SOLAR-870, the capacity watch: inverters on the poll's job list now (a shared plant once, a
    -- plant with no inverter known yet as one; mock plants not), and over the last
    -- 24 h the statement timeouts (cron runs, and every database call the functions saw cut:
    -- errors.ts kind statement_timeout, a retried one too), the poll runs over 50 s and the runs that
    -- started over 2 minutes ago and never logged their end (killed or hung)
    'capacity', (select jsonb_build_object(
               'inverters', (select coalesce(sum(greatest(1, (select count(*) from plants.inverter_info v where v.plant_id = j.plant_id))), 0)
                              from public.poll_jobs_v2(0, 1) j where j.brand <> 'mock'),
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

-- statement timeouts are mailed by capacity:slow; E1 leaves them out (the daily summary keeps them)
CREATE OR REPLACE FUNCTION public.error_mail_take(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s private.error_mail_state;
  due jsonb;
  k uuid := gen_random_uuid();            -- a check email's own send key
  tz text := plants.market_tz();          -- the company's own clock (SAST today)
  day date := (p_at at time zone plants.market_tz())::date;
begin
  -- The error email due now, if any (SOLAR-682 E1-E6). It stays pending under its key until
  -- error_mail_done, so a failed send goes again next minute under the same key.
  insert into private.error_mail_state (id) values (true) on conflict do nothing;
  select * into s from private.error_mail_state where id for update;
  if s.pending is not null then return s.pending; end if;
  delete from private.error_notes where at < p_at - interval '8 days';

  -- job checks (SOLAR-758): each failing check is mailed by name at once, not after E4's wait: job-check
  -- saves every flip of a run together, so they share one email
  select jsonb_agg(jsonb_build_object('fn', 'check', 'kind', c.name, 'n', 1, 'first', c.since, 'last', c.since,
                                      'sample', c.sample) order by c.due_at, c.name)
    into due from private.checks_due(p_at) c;
  if due is not null then
    update private.error_mail_state
       set pending_key = 'err-check-' || k,
           pending = jsonb_build_object('key', 'err-check-' || k, 'what', 'alert', 'tz', tz, 'items', due)
     where id returning pending into s.pending;
    return s.pending;
  end if;

  -- E1: our own fault, 3 times in an hour or a failed job, not mailed in the last 24 h
  select jsonb_agg(jsonb_build_object('fn', x.fn, 'kind', x.kind, 'n', x.n, 'crashed', x.crashed,
                                      'first', x.first, 'last', x.last, 'sample', x.sample) order by x.first)
    into due
    from (select e.fn, e.kind, sum(e.n)::int n, bool_or(e.crashed) crashed, min(e.at) first, max(e.at) last, max(e.sample) sample
            from private.error_notes e
           -- an open burst keeps the hour before it opened, so what opened it stays due
           -- a cached older copy of the app's errors: in the summary only (SOLAR-711)
           where e.at > coalesce(s.window_start, p_at) - interval '1 hour' and e.at <= p_at and not private.error_outside(e.kind)
             and not e.old_app
             -- statement timeouts: mailed by the capacity:slow check (SOLAR-870), in the summary too (what
             -- failed because of one is not noted again: errors.ts isStatementTimeout)
             and e.kind <> 'statement_timeout'
             and not exists (select 1 from private.error_mailed m where m.fn = e.fn and m.kind = e.kind
                               and m.mailed_at > p_at - interval '24 hours')
           group by e.fn, e.kind
          having sum(e.n) >= 3 or bool_or(e.crashed)) x;

  if due is null and s.window_start is not null then
    update private.error_mail_state set window_start = null where id;
  elsif due is not null then
    -- E4: the first due error opens a 10-minute window; one email for all of it at its end
    if s.window_start is null then
      update private.error_mail_state set window_start = p_at where id;
    elsif p_at >= s.window_start + interval '10 minutes' then
      insert into private.error_mailed (fn, kind, mailed_at)
      select d->>'fn', d->>'kind', p_at from jsonb_array_elements(due) d
      on conflict (fn, kind) do update set mailed_at = excluded.mailed_at;
      update private.error_mail_state
         set window_start = null, pending_key = 'err-alert-' || extract(epoch from s.window_start)::bigint,
             pending = jsonb_build_object('key', 'err-alert-' || extract(epoch from s.window_start)::bigint,
                                          'what', 'alert', 'from', s.window_start, 'tz', tz, 'items', due)
       where id returning pending into s.pending;
      return s.pending;
    end if;
  end if;

  -- E6: the daily summary from 07:00 on the company's clock, only when there is something in it
  if (p_at at time zone tz)::time >= time '07:00' and s.summary_day is distinct from day then
    select jsonb_agg(jsonb_build_object('fn', x.fn, 'kind', x.kind, 'n', x.n, 'outside', private.error_outside(x.kind),
                                        'first', x.first, 'last', x.last) order by private.error_outside(x.kind), x.n desc)
      into due
      from (select e.fn, e.kind, sum(e.n)::int n, min(e.at) first, max(e.at) last
              from private.error_notes e where e.at > p_at - interval '24 hours' and e.at <= p_at
             group by e.fn, e.kind) x;
    update private.error_mail_state
       set summary_day = day,
           pending_key = case when due is not null then 'err-day-' || day end,
           pending = case when due is not null then jsonb_build_object('key', 'err-day-' || day, 'what', 'summary', 'tz', tz,
                                                                         'day', day, 'items', due) end
     where id returning pending into s.pending;
    return s.pending;
  end if;
  return null;
end $function$;

-- a sweep the statement timeout cut is noted as statement_timeout (capacity:slow), not as the sweep's failure (E1)
CREATE OR REPLACE FUNCTION private.email_sweeps()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_lock text := current_setting('lock_timeout');
begin
  -- SOLAR-869: notify-email's sweeps, run by its cron job itself every minute (they were the edge
  -- function's first step): what they queue is seen by private.email_due in the same run. One
  -- failing does not stop the other or the call; each failure is noted, as the function did.
  -- A restored or cloned database runs none (private.jobs_on, as private.call_fn). A lock wait is
  -- cut at 10 s, and a cancel (statement_timeout) is caught too, so a stuck sweep never holds
  -- back the mail already due. A statement timeout is noted as statement_timeout, for the capacity
  -- watch (SOLAR-870), not as the sweep's failure
  if not private.jobs_on() then return; end if;
  perform set_config('lock_timeout', '10s', true);
  begin
    perform public.billing_jobs('outbox_sweep');
  exception when others or query_canceled then
    begin   -- the note is best effort: its own lock wait must not stop the call
      perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', case when sqlstate = '57014' and sqlerrm like '%statement timeout%' then 'statement_timeout' else 'outbox_sweep_failed' end,
                                                                           'sample', sqlerrm)));
    exception when others or query_canceled then raise warning 'notify-email: outbox_sweep_failed not noted: %', sqlerrm;
    end;
  end;
  begin
    perform public.email_sweep();
  exception when others or query_canceled then
    begin   -- the note is best effort: its own lock wait must not stop the call
      perform public.error_notes_add(jsonb_build_array(jsonb_build_object('fn', 'notify-email', 'kind', case when sqlstate = '57014' and sqlerrm like '%statement timeout%' then 'statement_timeout' else 'email_sweep_failed' end,
                                                                           'sample', sqlerrm)));
    exception when others or query_canceled then raise warning 'notify-email: email_sweep_failed not noted: %', sqlerrm;
    end;
  end;
  perform set_config('lock_timeout', v_lock, true);
end $function$;

commit;
