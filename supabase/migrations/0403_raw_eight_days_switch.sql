-- SOLAR-790 step 4, part 2: minutes and raw readings are kept 8 days (was 31), then only their
-- 5-minute rows. The jobs' first runs after this drop ~23 days of minute rows and raw day partitions:
-- that cannot be undone (their 5-minute rows stay). Part 1 (0400) made every reader past 8 days read
-- the 5-minute rows. Here: the two keep jobs and the inverter-history prune at 8 days; the hour-of-day
-- profile reads at most 7 days; the 14-day history check counts a 5-minute row's minutes past 8 days,
-- and a plant's first minute and "read before" look at its 5-minute rows too.

CREATE OR REPLACE FUNCTION history.floor_ts(p_plant bigint)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the plant's first minute: past the 8 days of minutes, its first 5-minute row's (SOLAR-790 step 4)
  select least((select min(a.ts) from public.agg_minute a where a.plant_id = p_plant),
               (select min(f.ts) from public.agg_5m f where f.plant_id = p_plant),
               (select public.day_start_epoch_tz(min(i.floor_day), plants.tz(p_plant))
                  from history.imports i where i.plant = p_plant and i.status <> 'stopped'))
$function$;

CREATE OR REPLACE FUNCTION history.ready(p_plant bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a plant read before: its minutes, or past their 8 days their 5-minute rows (SOLAR-790 step 4)
  select exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'done')
      or (not exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'open')
          and (exists (select 1 from public.agg_minute a where a.plant_id = p_plant)
               or exists (select 1 from public.agg_5m f where f.plant_id = p_plant)))
$function$;

CREATE OR REPLACE FUNCTION history.missing(p_id bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(ts bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with d as (select x.plant, x.day, x.import, plants.tz(x.plant) tz from history.days x where x.id = p_id),
  b as (
    select d.plant,
           case when d.import is null then greatest(public.day_start_epoch_tz(d.day, d.tz), (ceil(history.floor_ts(d.plant) / 60.0) * 60)::bigint)
                else public.day_start_epoch_tz(d.day, d.tz) end as lo,
           least(public.day_start_epoch_tz(d.day + 1, d.tz), extract(epoch from p_at)::bigint - 600) as hi
      from d)
  select g from b, generate_series(b.lo, b.hi - 60, 60) g
   where b.hi > b.lo and b.lo is not null
     and not exists (select 1 from public.agg_minute a where a.plant_id = b.plant and a.ts = g and a.source <> 'poller_partial')
     -- past 8 days a minute lives in its five-minute row (agg_minute_rollup): held, not missing
     and not exists (select 1 from public.agg_5m f where f.plant_id = b.plant and f.ts = g - g % 300)
   order by g
$function$;

CREATE OR REPLACE FUNCTION history.check_queue(p_at timestamp with time zone DEFAULT now(), p_budget interval DEFAULT '00:00:04'::interval)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- Every read plant's last 14 days: a day with a hole in its minutes or in its blocks (SOLAR-790,
-- history.block_gap) is queued for the day step, which fills both; so is yesterday when its
-- temperatures are missing (one call per inverter). Up to 10 minutes ago, from the plant's first
-- minute (history.floor_ts), which bounds the window: no minute is older, so a quarter hour cut by it counts whole.
-- A whole past day over 7 days old found with every minute and no block gap is remembered
-- (history.minute_days, by its exact bounds, so a changed time zone counts again) and not checked again:
-- its minutes (8 days, then their 5-minute rows) go only by a history delete (which clears it too); its blocks
-- only gain once the raw readings' 7 days are past.
-- SOLAR-813 (2): the days are checked one at a time, newest first per plant, each remembered as found
-- (a day to queue is queued after the loop, SOLAR-815 below), and the check stops after p_budget: the caller's 8 s statement limit cancelled the whole
-- pass (and so every remembered day with it) while the first run had all 14 days of every plant to
-- check. What is left is checked by the next run. left: the days not reached (or whose row was locked).
-- A day already queued is not checked: the day step fills it. Plants come in an order that changes every
-- hour, so with many plants a cut run doesn't leave the same ones out every time.
declare
  t0 timestamptz := clock_timestamp();
  now_ts bigint := extract(epoch from p_at)::bigint;
  hi_all bigint := ((extract(epoch from p_at)::bigint - 600) / 60) * 60;
  lt text := current_setting('lock_timeout'); queued int := 0; given_up int := 0; cur bigint; can_keep boolean; n_left int := 0; n_done int := 0; dd record; gap boolean; have bigint;
  gp bigint[] := '{}'; gd date[] := '{}'; qr record; tried boolean := false;
begin
  -- a lock held by a day step or history.start is waited on 0.5 s at most, then that day is left for
  -- the next run: a wait must not run the pass into the caller's 8 s limit (which loses all of it)
  perform set_config('lock_timeout', '500ms', true);
  for dd in
    with pz as materialized (
      select r.p, plants.tz(r.p) as tz, (p_at at time zone plants.tz(r.p))::date as today, history.floor_ts(r.p) as fl,
             coalesce((select i.brand = 'mock' from plants.plant_info i where i.id = r.p), false) as mock
        from (select distinct x.plant as p from billing.reading_routes(p_at) x) r),
    pd as materialized (
      select pz.p, pz.tz, pz.mock, g.d, pz.today,
             greatest(public.day_start_epoch_tz(g.d, pz.tz), (ceil(pz.fl / 60.0) * 60)::bigint) as lo,
             least(public.day_start_epoch_tz(g.d + 1, pz.tz), hi_all) as hi
        from pz cross join lateral (select pz.today - x as d from generate_series(0, 13) x) g
       where pz.fl is not null),
    todo as materialized (
      select pd.* from pd
       where pd.hi > pd.lo and not exists (select 1 from history.minute_days m where m.plant_id = pd.p and m.day_start = pd.lo and m.day_end = pd.hi)
         -- a day already queued is not checked again: the day step fills it
         and not exists (select 1 from history.days q where q.plant = pd.p and q.day = pd.d and q.kind = 'minutes' and q.status = 'queued'))
    select todo.p, todo.d, todo.lo, todo.hi,
           -- a whole past day (not cut by the first minute or by now)
           todo.lo = public.day_start_epoch_tz(todo.d, todo.tz) and todo.hi = public.day_start_epoch_tz(todo.d + 1, todo.tz)
           -- and out of the raw readings' 7 days, where a rebuild may only add to its blocks (plants.blocks_build):
           -- inside them a rebuild can shorten them (a changed hold), so the day is checked again each run
           and todo.hi <= now_ts - 7 * 86400 as whole,
           todo.d = todo.today - 1 as yday
      from todo
     -- real plants before test (mock) plants (SOLAR-832: at 04:06 on 6 Dec the four test plants came first
     -- and no real plant was reached); then plants in an order that changes every hour, so with many plants
     -- a cut run never leaves the same ones out each time; newest day first per plant
     order by todo.mock, md5(todo.p::text || ':' || (now_ts / 3600)::text), todo.p, todo.d desc
  loop
    -- at least one day a run, so a slow start never stops all progress
    if n_done > 0 and clock_timestamp() - t0 > p_budget then n_left := n_left + 1; continue; end if;
    n_done := n_done + 1;
    -- a day step building this plant's blocks (history.build_day) clears its marks when done: a mark
    -- judged on the old blocks must not land after that, so a plant being built is not marked this run
    if cur is distinct from dd.p then
      cur := dd.p;
      can_keep := pg_try_advisory_xact_lock(hashtext('history.minute_days'), hashtext(dd.p::text));
    end if;
    -- the day's minutes (every zone's day starts on a quarter hour; a quarter hour cut by the first
    -- minute or by 10 minutes ago counts whole): one index range a day, inside the budget (a plant's
    -- 14 days read at once took ~0.5 s a plant on production, before any day was kept)
    if dd.lo >= now_ts - 7 * 86400 then
      select count(*) into have from public.agg_minute a
       where a.plant_id = dd.p and a.ts >= dd.lo - dd.lo % 900 and a.ts < (dd.hi + 899) / 900 * 900
         and a.source <> 'poller_partial' and a.ts % 60 = 0;
    else
      -- past the 8 days of minutes (SOLAR-790 step 4) a 5-minute row holds its five minutes, as
      -- history.missing counts them; a minute the day step brought since counts where no row holds it
      select count(*) into have from (
        select a.ts from public.agg_minute a
         where a.plant_id = dd.p and a.ts >= dd.lo - dd.lo % 900 and a.ts < (dd.hi + 899) / 900 * 900
           and a.source <> 'poller_partial' and a.ts % 60 = 0
           and not exists (select 1 from public.agg_5m f where f.plant_id = dd.p and f.ts = a.ts - a.ts % 300)
        union all
        select f.ts from public.agg_5m f cross join generate_series(1, 5)
         where f.plant_id = dd.p and f.ts >= dd.lo - dd.lo % 900 and f.ts < (dd.hi + 899) / 900 * 900) x;
    end if;
    gap := have < (dd.hi - dd.lo) / 60 or history.block_gap(dd.p, dd.d, p_at)
           -- yesterday's temperatures: the same day step brings them (one call per inverter, SOLAR-790)
           or (dd.yday and not history.has_extras(dd.p, dd.d));
    if gap then
      -- queued after the loop, in the one lock order (below)
      gp := gp || dd.p; gd := gd || dd.d;
    elsif dd.whole and can_keep then
      insert into history.minute_days (plant_id, day_start, day_end) values (dd.p, dd.lo, dd.hi) on conflict do nothing;
    end if;
  end loop;
  -- SOLAR-815: the queue's rows are locked in one order by every writer: plant id up, then newest day
  -- first (history.start, history.gap_queue, billing.request_history), so two writers never each hold
  -- a row the other waits on. The days found above (in the hourly plant order) are queued here, and the
  -- days that left the 14-day window are given up, in that order. A row still locked after 0.5 s
  -- (queueing) or 0.1 s (giving up) is left for the next run, as is all of it past the budget + 2 s.
  for qr in
    select u.p, u.d, null::bigint as id from unnest(gp, gd) u(p, d)
    union all
    select x.plant, x.day, x.id from history.days x
     where clock_timestamp() - t0 < p_budget + interval '1 s'
       and x.status = 'queued' and x.why in ('gap', 'check')
       and x.day < (p_at at time zone plants.tz(x.plant))::date - 13
       and (x.claimed_until is null or x.claimed_until <= p_at)
     order by 1, 2 desc
  loop
    -- the first day found is always tried, so a slow check never stops all progress
    if clock_timestamp() - t0 > p_budget + interval '2 s' and not (qr.id is null and not tried) then
      if qr.id is null then n_left := n_left + 1; end if;
      continue;
    end if;
    begin
      if qr.id is null then
        tried := true;
        perform set_config('lock_timeout', '500ms', true);
        insert into history.days (plant, day, kind, why, due_at) values (qr.p, qr.d, 'minutes', 'check', p_at)
        on conflict (plant, day, kind) where status = 'queued' do nothing;
        queued := queued + 1;
      else
        perform set_config('lock_timeout', '100ms', true);
        update history.days x set status = 'given_up', note = 'left the 14-day window', closed_at = p_at,
                                  claim = null, claimed_until = null
         where x.id = qr.id and x.status = 'queued' and x.why in ('gap', 'check') and (x.claimed_until is null or x.claimed_until <= p_at);
        if found then given_up := given_up + 1; end if;
      end if;
    exception when lock_not_available then
      if qr.id is null then n_left := n_left + 1; end if;
    end;
  end loop;
  -- house-keeping only while time is left (a run cut by its budget leaves it to the next), each lock
  -- waited on 0.1 s at most: past the 8 s limit the whole run is lost
  perform set_config('lock_timeout', '100ms', true);
  if clock_timestamp() - t0 < p_budget + interval '1 s' then
  begin
    -- out of the 14 days
    delete from history.minute_days m where m.day_end < now_ts - 15 * 86400;
    perform history.clean(p_at);
  exception when lock_not_available then null;
  end;
  end if;
  perform set_config('lock_timeout', lt, true);
  return jsonb_build_object('minute_days', queued, 'given_up', given_up, 'left', n_left);
end $function$;

CREATE OR REPLACE FUNCTION public.q_by_hour(p_plant bigint, p_days integer DEFAULT 14)
 RETURNS TABLE(hour integer, pv_w numeric, load_w numeric, baseline_load_w numeric, grid_w numeric, soc numeric, samples bigint, surplus_w numeric, spare_w numeric, solar_w numeric, batt_load_w numeric, grid_load_w numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with pz as (select public.plant_tz(p_plant) as tz),
  -- at most 7 days: minutes are kept 8 days (SOLAR-790 step 4), and only whole days count
  since as (select (extract(epoch from now())::bigint - least(p_days, 7) * 86400) as t),
  day_stats as (
    select public.local_day_tz(ts, (select tz from pz)) as d, count(distinct public.local_hour_tz(ts, (select tz from pz))) as hours
      from public.agg_minute, since where plant_id = p_plant and ts >= since.t group by 1
  ),
  d as (
    select public.local_hour_tz(ts, (select tz from pz)) as hour,
           coalesce(pv_w, 0) as pv, coalesce(load_w, 0) as load, coalesce(batt_w, 0) as batt, coalesce(grid_w, 0) as grid, soc,
           least(coalesce(pv_w, 0), coalesce(load_w, 0)) as s2l
      from public.agg_minute, since
     where plant_id = p_plant and ts >= since.t
       and public.local_day_tz(ts, (select tz from pz)) in (select d from day_stats where hours >= 24)
  ),
  e as (select hour, pv, load, batt, grid, soc, s2l, (load - s2l) as rem,
               case when batt < 0 then least(-batt, load - s2l) else 0 end as b2l from d),
  base as (
    select hour, round(avg(pv)::numeric) as pv_w, round(avg(load)::numeric) as load_w,
           round(avg(case when load < 1500 then load end)::numeric) as baseline_load_w,
           round(avg(grid)::numeric) as grid_w, round(avg(soc)::numeric) as soc, count(*) as samples,
           round(avg(s2l)::numeric) as solar_w, round(avg(b2l)::numeric) as batt_load_w, round(avg(rem - b2l)::numeric) as grid_load_w
      from e group by 1
  )
  select hour, pv_w, load_w, coalesce(baseline_load_w, load_w) as baseline_load_w, grid_w, soc, samples,
         round(coalesce(pv_w,0) - coalesce(load_w,0)) as surplus_w,
         round(coalesce(pv_w,0) - coalesce(coalesce(baseline_load_w, load_w),0)) as spare_w,
         solar_w, batt_load_w, grid_load_w
    from base order by hour
$function$;

CREATE OR REPLACE FUNCTION public.api_trends_by_hour(p_days integer DEFAULT 14, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object('days', least(p_days, 7),   -- what q_by_hour reads (SOLAR-790 step 4)
    'hours', coalesce((select jsonb_agg(to_jsonb(h) order by h.hour)
                         from public.q_by_hour(public.my_plant(p_plant), p_days) h), '[]'::jsonb))
$function$;

CREATE OR REPLACE FUNCTION public.q_prune_inverter_history(p_plant bigint, p_days integer DEFAULT 8)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  cutoff bigint := ((extract(epoch from now())::bigint - p_days * 86400) / 300) * 300;
  n integer;
begin
  perform private.history_fence();                                         -- 0277
  if private.history_deleting(p_plant) then return 0; end if;
  insert into public.inverter_history_5m
    (plant_id, sn, ts, n, ac_max, dc_max, dc_min, vac_min, vac_max, vac_last, fac_min, fac_max, gfac_min, gfac_max)
  select plant_id, sn, (ts / 300) * 300, count(*),
         max(ac_c), max(dc_c), min(dc_c), min(vac_v), max(vac_v),
         (array_agg(vac_v order by ts desc) filter (where vac_v is not null))[1],
         min(fac_hz), max(fac_hz), min(grid_fac_hz), max(grid_fac_hz)
    from public.inverter_history
   where plant_id = p_plant and ts < cutoff
   group by plant_id, sn, (ts / 300) * 300
  on conflict do nothing;

  with del as (
    delete from public.inverter_history
     where plant_id = p_plant and ts < cutoff
    returning 1)
  select count(*) into n from del;
  return n;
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
    -- SOLAR-790 step 4: minutes and raw readings kept 8 days, then only their 5-minute rows (the same
    -- number keeps the readings a day past the minutes: the minute rollup joins them)
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(8)$c$),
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
    ('history-check',        '6 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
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
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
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
    'grid-off');
end $function$;

-- the jobs: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;
