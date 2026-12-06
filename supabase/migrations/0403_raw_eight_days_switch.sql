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
  -- a slot rolled up before, from a partial fetch: a retry's samples are merged in, no value lost
  -- (greatest/least skip nulls) (SOLAR-790 step 4)
  on conflict (plant_id, sn, ts) do update
    set n = greatest(inverter_history_5m.n, excluded.n),
        ac_max = greatest(inverter_history_5m.ac_max, excluded.ac_max),
        dc_max = greatest(inverter_history_5m.dc_max, excluded.dc_max),
        dc_min = least(inverter_history_5m.dc_min, excluded.dc_min),
        vac_min = least(inverter_history_5m.vac_min, excluded.vac_min),
        vac_max = greatest(inverter_history_5m.vac_max, excluded.vac_max),
        -- the retry with more samples holds the later volt reading
        vac_last = coalesce(case when excluded.n >= inverter_history_5m.n then excluded.vac_last end,
                            inverter_history_5m.vac_last, excluded.vac_last),
        fac_min = least(inverter_history_5m.fac_min, excluded.fac_min),
        fac_max = greatest(inverter_history_5m.fac_max, excluded.fac_max),
        gfac_min = least(inverter_history_5m.gfac_min, excluded.gfac_min),
        gfac_max = greatest(inverter_history_5m.gfac_max, excluded.gfac_max);

  with del as (
    delete from public.inverter_history
     where plant_id = p_plant and ts < cutoff
    returning 1)
  select count(*) into n from del;
  return n;
end $function$;

-- a plant back after 8+ days: its last minute from its newest 5-minute row, so the gap is refilled
-- at once as when the minutes were kept 31 days
CREATE OR REPLACE FUNCTION public.poll_commit(p_account uuid, p_ts bigint, p_readings jsonb, p_strings jsonb, p_agg jsonb, p_meta jsonb, p_inverters jsonb, p_access text, p_expires bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_temp'
AS $function$
declare
  n_readings int := 0;
  n_strings  int := 0;
  gaps       bigint[] := '{}';
  plant_list     bigint[] := '{}';
  a          record;
  prev_ts    bigint;
begin
  if to_regclass('pg_temp._rd') is not null then drop table _rd; end if;
  if to_regclass('pg_temp._st') is not null then drop table _st; end if;

  create temp table _rd on commit drop as
    select * from jsonb_populate_recordset(null::public.readings, coalesce(p_readings, '[]'::jsonb))
     where plant_id is not null;
  delete from public.readings r using _rd where r.ts = p_ts and r.ts = _rd.ts and r.sn = _rd.sn;
  insert into public.readings select * from _rd on conflict do nothing;
  select count(*) into n_readings from _rd;

  create temp table _st on commit drop as
    select * from jsonb_populate_recordset(null::public.strings, coalesce(p_strings, '[]'::jsonb))
     where plant_id is not null;
  -- Remember every input that has ever produced, and how many inputs each inverter
  -- reports (0061). An input that has never produced is not wired to anything: its
  -- all-zero row is dropped rather than stored every minute. An input that has
  -- produced keeps every row, zeros included, so a string that dies still shows.
  update private.meta m
     set used_strings = (select array_agg(distinct x order by x)
                           from unnest(m.used_strings || array(
                             select t.no from _st t
                              where t.sn = m.sn and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh))) x)
   where exists (select 1 from _st t
                  where t.sn = m.sn and not (t.no = any(m.used_strings))
                    and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh));
  update private.meta m set string_slots = c.n
    from (select sn, count(*)::int as n from _st group by sn) c
   where m.sn = c.sn and m.string_slots is distinct from c.n;
  delete from _st t
   where not private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh)
     and not exists (select 1 from plants.meta_info m where m.sn = t.sn and t.no = any(m.used_strings));
  delete from public.strings s using _st where s.ts = p_ts and s.ts = _st.ts and s.sn = _st.sn and s.no = _st.no;
  insert into public.strings select * from _st on conflict do nothing;
  select count(*) into n_strings from _st;


  for a in
    select (r->>'plant_id')::bigint as plant_id,
           nullif(r->>'pv_w',   '')::int as pv_w,
           nullif(r->>'load_w', '')::int as load_w,
           nullif(r->>'batt_w', '')::int as batt_w,
           nullif(r->>'grid_w', '')::int as grid_w,
           nullif(r->>'soc',    '')::int as soc,
           coalesce((r->>'partial')::boolean, false) as partial
      from jsonb_array_elements(coalesce(p_agg, '[]'::jsonb)) r
     where r->>'plant_id' is not null
     -- plant id up: History's queue's one lock order (SOLAR-815, history.gap_queue below)
     order by (r->>'plant_id')::bigint
  loop
    plant_list := plant_list || a.plant_id;

    select max(ts) into prev_ts from public.agg_minute where plant_id = a.plant_id;
    if prev_ts is null or prev_ts < p_ts - 7 * 86400 then
      -- past the 8 days of minutes (or only an old import's): the last minute of its newest
      -- 5-minute row if newer, as far back as the minutes were once kept (31 days) (SOLAR-790 step 4)
      select greatest(prev_ts, max(ts) + 240) into prev_ts from public.agg_5m
       where plant_id = a.plant_id and ts >= p_ts - 31 * 86400;
    end if;
    if prev_ts is not null and p_ts - prev_ts > 90 then
      insert into private.gaps (plant_id, from_ts, to_ts) values (a.plant_id, prev_ts, p_ts)
      on conflict (plant_id, from_ts) do nothing;
      gaps := gaps || a.plant_id;
      -- SOLAR-378: a hole over 10 minutes is refilled by History (SOLAR-686 H11).
      if p_ts - prev_ts > 600 then
        perform history.gap_queue(a.plant_id, prev_ts, p_ts);
      end if;
    end if;

    insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
    values (a.plant_id, p_ts, a.pv_w, a.load_w, a.batt_w, a.grid_w, a.soc,
            case when a.partial then 'poller_partial' else 'poller' end)
    on conflict (plant_id, ts) do nothing;
  end loop;

  perform public.meta_upsert(coalesce(p_meta, '[]'::jsonb));
  perform public.inverters_seed(coalesce(p_inverters, '[]'::jsonb));
  -- the newer token wins: a shard that started on an older token (it slept up to 20 s)
  -- must not overwrite one renewed since (SOLAR-649)
  perform plants.tokens_saved(jsonb_build_array(jsonb_build_object('account', p_account, 'access', p_access, 'expires', p_expires)));
  -- The other logins that can see these plant_list were served this minute too.
  perform plants.logins_served(plant_list, array[p_account]);

  -- SOLAR-790: the 5-minute blocks these readings touch, from each inverter's reading before; after
  -- the inverter list is saved, so a new plant's first minute counts all its inverters. A failed
  -- build must not lose the minute: the nightly rebuild (plants.blocks_nightly) redoes it.
  begin
    -- an inverter whose hold is not learned yet (no row, or under 50 gaps and 10 minutes old), or
    -- whose row is over 2 hours old (back after a silence the hourly job skipped), has it worked out
    -- again first (SOLAR-790; the rest by the hourly job)
    perform private.holds_refresh(x.plant_id)
       from (select distinct r.plant_id from _rd r order by 1) x
      -- the inverters in this save only: a replaced one that never reports again refreshes nothing
      where exists (select 1 from _rd i
                     where i.plant_id = x.plant_id
                       and not exists (select 1 from plants.inverter_holds h
                                        where h.plant_id = x.plant_id and h.sn = i.sn
                                          and h.at > now() - case when h.live_n >= 50 then interval '2 hours' else interval '10 minutes' end));
  exception when others then
    raise warning 'holds_refresh failed: %', sqlerrm;
  end;
  -- each plant's blocks on their own. A plant another build holds is skipped, not waited for (the
  -- next minute's save builds from 30 min back), so the save never runs out of time on it
  for a in select r.plant_id, min(r.ts - 1800) as lo, max(r.ts) + 1 as hi
             -- from 30 min back: an upload is timed by its device time up to 30 min before the read
             -- (blocks_build), so a late one lands in a block that far back
             from _rd r group by r.plant_id order by r.plant_id loop
    if not pg_try_advisory_xact_lock(hashtext('plants.blocks'), hashtext(a.plant_id::text)) then
      raise warning 'blocks_build % skipped: another build holds it', a.plant_id;
      continue;
    end if;
    begin
      perform plants.blocks_build(a.plant_id, a.lo, a.hi);
    exception when others then
      raise warning 'blocks_build % failed: %', a.plant_id, sqlerrm;
    end;
  end loop;

  return jsonb_build_object(
    'readings', n_readings,
    'strings',  n_strings,
    'plants',   to_jsonb(plant_list),
    'gaps',     to_jsonb(gaps));
end;
$function$;

-- "Reconnected" ends at the first good reading, also once that minute is only in its 5-minute row
CREATE OR REPLACE FUNCTION plants.login_word(p_login uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- R4: ok | needs_reconnect | not_answering (10 min, as the brand-down alert) | couldnt_refresh
  -- (our side) | reconnected (until the first good reading); null for a removed login
  select case
    when l.status = 'disabled' then null
    when l.status = 'needs_reconnect' then 'needs_reconnect'
    when l.last_try = 'vendor' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '10 minutes' then 'not_answering'
    when l.last_try = 'ours' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '3 minutes' then 'couldnt_refresh'
    when l.reconnected_at is not null
     and not exists (select 1 from plants.login_plants lp join public.agg_minute a
                        on a.plant_id = lp.plant and a.ts >= extract(epoch from l.reconnected_at)::bigint
                       and coalesce(a.source, 'poller') in ('poller', 'poller_partial')
                      where lp.login = l.id)
     -- past the 8 days of minutes: a 5-minute row with a poller minute, wholly after the reconnect
     -- (SOLAR-790 step 4)
     and not exists (select 1 from plants.login_plants lp join public.agg_5m f
                        on f.plant_id = lp.plant and f.ts >= (extract(epoch from l.reconnected_at)::bigint + 299) / 300 * 300
                       and f.n_poller > 0
                      where lp.login = l.id) then 'reconnected'
    else 'ok' end
    from plants.logins l where l.id = p_login
$function$;

-- Equipment of a plant silent past 8 days: each inverter and its battery from its newest 5-minute rows
CREATE OR REPLACE FUNCTION public.api_equipment(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
-- Equipment's inverter list (SOLAR-716): each inverter's newest row with its strings. Only the
-- Equipment tab shows it, so the overview no longer sends it every minute. SOLAR-802: the figures
-- Equipment shows, worked out here: { inverters, battery }. A string's today is its 5-minute blocks'
-- kWh (plants.string_5m, the string check's source); temperatures whole degrees; battery: modules,
-- packs (packSns: the inverters whose pack rows are shown), Ah, the hottest pack read now and
-- whether a temperature sensor is not reading (sensorOff), from the same rows. api_inverters is its
-- inverters, for an older app.
declare
  v_plant bigint := public.my_plant(p_plant);
  -- a variable, not now() in the query, so the planner cuts to the last 2 days
  v_floor bigint := extract(epoch from now())::bigint - 2 * 86400;
  v_ts    bigint;
  v_lo    bigint;  -- start of v_ts's local day: day counters count from here
  v_from  bigint;  -- the inverter list's window: the 2-day floor, or v_ts's day if older
  v_glo   bigint;  -- start of the plant's local today: a counter from before it is not today's (D1)
  v_out   jsonb;
  v_5m    boolean := false;  -- no raw minute left (silent past 8 days): the newest 5-minute rows (SOLAR-790 step 4)
begin
  select max(ts) into v_ts from public.readings where plant_id = v_plant and ts > v_floor;
  if v_ts is null then
    -- nothing in 2 days (outage, or a plant that stopped): look further back
    select max(ts) into v_ts from public.readings where plant_id = v_plant;
  end if;
  if v_ts is null then
    -- past the 8 days of raw minutes: each inverter's newest 5-minute row and its strings, the slot's time
    select max(f.ts) into v_ts from public.readings_5m f where f.plant_id = v_plant;
    v_5m := v_ts is not null;
  end if;
  v_lo := public.day_start_epoch_tz((to_timestamp(v_ts) at time zone public.plant_tz(v_plant))::date, public.plant_tz(v_plant));
  v_from := least(v_floor, v_lo);
  -- a variable, not a CTE join: joined, the bound is unknown at plan time and the
  -- scan ran 18 ms instead of 2 (measured 2026-11-24)
  v_glo := public.day_start_epoch_tz(public.today_tz(public.plant_tz(v_plant)), public.plant_tz(v_plant));

  -- each known inverter's own last row in the window (SOLAR-555). An inverter the poller
  -- left out of the newest minute (SOLAR-296) keeps its day totals and its readAt. A row from
  -- before the plant's today (silent since yesterday) lists the inverter with no today counters
  -- (D1). Bounds are variables, not a join to a CTE, so each probe opens only the window's
  -- partitions (sn_ts index).
  with r as (
    select x.*, x.ts >= v_glo as is_today from plants.inverter_info i
      cross join lateral ((select rd.sn, rd.ts, rd.status, rd.pv_w, rd.pv_today_kwh, rd.pv_total_kwh, rd.batt_w, rd.batt_soc, rd.batt_voltage_v, rd.batt_current_a, rd.batt_temp_c,
                                  rd.batt_chg_today_kwh, rd.batt_dischg_today_kwh, rd.batt_chg_total_kwh, rd.batt_dischg_total_kwh,
                                  rd.batt2_soc, rd.batt2_voltage_v, rd.batt2_current_a, rd.batt2_power_w, rd.batt2_temp_c,
                                  rd.grid_w, rd.grid_import_today_kwh, rd.grid_export_today_kwh, rd.grid_import_total_kwh, rd.grid_export_total_kwh,
                                  rd.grid_freq_hz, rd.grid_pf, rd.grid_volt_v, rd.grid_volt_l2_v, rd.grid_volt_l3_v, rd.grid_relay_status,
                                  rd.load_w, rd.load_today_kwh, rd.load_total_kwh, rd.load_freq_hz,
                                  rd.output_w, rd.output_volt_v, rd.output_volt_l2_v, rd.output_volt_l3_v, rd.output_freq_hz, rd.device_time, false as from5
                             from public.readings rd
                            where not v_5m and rd.sn = i.sn and rd.plant_id = v_plant and rd.ts >= v_from and rd.ts <= v_ts
                            order by rd.ts desc limit 1)
                          union all
                          -- the same figures from the 5-minute row: averages, the last status and relay, the day and
                          -- lifetime counters as rolled up (newest row wins)
                          (select f.sn, f.ts, f.status_last, f.pv_w_avg, f.pv_today_kwh, f.pv_total_kwh, f.batt_w_avg, f.batt_soc_avg,
                                  f.batt_voltage_v_avg, f.batt_current_a_avg, f.batt_temp_c_avg,
                                  f.batt_chg_today_kwh, f.batt_dischg_today_kwh, f.batt_chg_total_kwh, f.batt_dischg_total_kwh,
                                  f.batt2_soc_avg, f.batt2_voltage_v_avg, f.batt2_current_a_avg, f.batt2_power_w_avg, f.batt2_temp_c_avg,
                                  f.grid_w_avg, f.grid_import_today_kwh, f.grid_export_today_kwh, f.grid_import_total_kwh, f.grid_export_total_kwh,
                                  (f.grid_freq_hz_min + f.grid_freq_hz_max) / 2, f.grid_pf_avg, f.grid_volt_v_avg, f.grid_volt_l2_v_avg,
                                  f.grid_volt_l3_v_avg, f.relay_last,
                                  f.load_w_avg, f.load_today_kwh, f.load_total_kwh, (f.load_freq_hz_min + f.load_freq_hz_max) / 2,
                                  f.output_w_avg, f.output_volt_v_avg, f.output_volt_l2_v_avg, f.output_volt_l3_v_avg,
                                  (f.output_freq_hz_min + f.output_freq_hz_max) / 2, null::text, true
                             from public.readings_5m f
                            -- any age, so an inverter silent a day before the rest is still listed; a row of
                            -- carried minutes only is no new reading
                            where v_5m and f.sn = i.sn and f.plant_id = v_plant and f.ts <= v_ts
                              and f.n > coalesce(f.n_carried, 0)
                            order by f.ts desc limit 1)) x
     where i.plant_id = v_plant
  ),
  -- the hold as stored (the pace it last had), even when the newest reading is old: a page view never
  -- works it out (SOLAR-790)
  hold as materialized (select h.sn, h.hold_s from private.hold_s(v_plant, extract(epoch from now())::bigint, 'live') h),   -- once, not per inverter
  st as (
    select s.sn, jsonb_agg(jsonb_build_object('id', null, 'no', s.no, 'power', s.power_w, 'voltage', s.volt_v, 'current', s.current_a,
             'today', case when r.is_today and s.ts >= v_glo then
                        (select coalesce(sum(b.wh), 0)::numeric / 1000 from plants.string_5m b
                          where b.plant_id = v_plant and b.sn = s.sn and b.no = s.no and b.ts >= v_glo) end) order by s.no) as strings
      -- the inverter's newest strings at or before its row, at most its usual upload gap older
      -- (upload_hold): a slow logger's skipped minutes have a reading but no strings row (SOLAR-785)
      from r cross join lateral (select max(x.ts) as ts from public.strings x
                                  where x.plant_id = v_plant and x.sn = r.sn and x.ts >= v_from and x.ts <= v_ts
                                    and x.ts <= r.ts
                                    and x.ts >= r.ts - coalesce((select h.hold_s from hold h where h.sn = r.sn), 360)) l
      join public.strings s on s.plant_id = v_plant and s.sn = r.sn and s.ts = l.ts
     where s.ts >= v_from and s.ts <= v_ts
     group by s.sn
  ),
  -- a 5-minute row's strings: the inverter's newest strings slot at or before it, at most 15 min
  -- older (the longest upload hold), their averages. One probe per string number: the key is
  -- (plant_id, sn, no, ts), so a lookup without the number would read the inverter's whole history
  st5 as (
    select y.sn, jsonb_agg(jsonb_build_object('id', null, 'no', y.no, 'power', y.power_w_avg, 'voltage', y.volt_v_avg,
             'current', y.current_a_avg, 'today', null) order by y.no) as strings
      from (select r.sn, g.no, x.ts, x.power_w_avg, x.volt_v_avg, x.current_a_avg, max(x.ts) over (partition by r.sn) as top
              from r left join plants.meta_info m on m.sn = r.sn
              cross join lateral generate_series(1, greatest(coalesce(m.string_slots, 0), 32)) g(no)
              cross join lateral (select f.ts, f.power_w_avg, f.volt_v_avg, f.current_a_avg from public.strings_5m f
                                   where f.plant_id = v_plant and f.sn = r.sn and f.no = g.no
                                     and f.ts <= r.ts and f.ts >= r.ts - 900
                                   order by f.ts desc limit 1) x
             where r.from5) y
     where y.ts = y.top
     group by y.sn
  ),
  inv as (
    select r.sn,
           jsonb_build_object(
             'sn', r.sn, 'alias', coalesce(m.alias, r.sn), 'model', m.model, 'status', r.status, 'gsn', m.gsn,
             -- on_time, late or not_reporting, from the plant's answer the battery checks below read (SOLAR-802)
             'state', coalesce((select x.answer->'inverters'->r.sn->>'state' from plants.now x where x.plant = v_plant), 'not_reporting'),
             'soft', m.soft_ver, 'hmi', m.hmi_ver, 'commType', m.comm_type,
             -- when the inverter took this reading, epoch seconds; a 5-minute logger can be minutes behind (0075)
             -- guarded: one malformed device_time must not take the whole snapshot down with a cast error
             -- from a 5-minute row: its slot's start
             'readAt', case when r.from5 then r.ts
                            else extract(epoch from (private.device_ts(r.device_time) at time zone public.plant_tz(v_plant)))::bigint end,
             'pv', jsonb_build_object('power', round(r.pv_w), 'today', case when r.is_today then r.pv_today_kwh end, 'total', r.pv_total_kwh, 'strings', coalesce(st.strings, st5.strings, '[]'::jsonb),
                     -- inputs the inverter reports, wired or not (0061); the page shows the rest as unused
                     'stringSlots', m.string_slots),
             'battery', jsonb_build_object(
               'power', round(abs(r.batt_w)), 'signedPower', round(r.batt_w),
               'soc', r.batt_soc, 'voltage', r.batt_voltage_v, 'current', r.batt_current_a, 'temperature', round(plants.batt_temp(r.batt_temp_c)::numeric), 'tempWord', plants.batt_temp_word(r.batt_temp_c),
               'capacity', m.capacity_ah, 'numberOfBatteries', m.number_of_batteries,
               'todayCharged', case when r.is_today then r.batt_chg_today_kwh end,
               'todayDischarged', case when r.is_today then r.batt_dischg_today_kwh end,
               'totalCharged', r.batt_chg_total_kwh, 'totalDischarged', r.batt_dischg_total_kwh,
               -- second bank (the API's *2 fields), only when the firmware reports one (0042)
               'bank2', case when r.batt2_soc is not null then jsonb_build_object(
                 'soc', r.batt2_soc, 'voltage', r.batt2_voltage_v, 'current', r.batt2_current_a,
                 'power', r.batt2_power_w, 'temperature', round(plants.batt_temp(r.batt2_temp_c)::numeric)) end),
             'grid', jsonb_build_object(
               'power', round(r.grid_w), 'direction', case when r.grid_w >= 0 then 'importing' else 'exporting' end,
               'todayImport', case when r.is_today then r.grid_import_today_kwh end,
               'todayExport', case when r.is_today then r.grid_export_today_kwh end,
               'totalImport', r.grid_import_total_kwh, 'totalExport', r.grid_export_total_kwh,
               'frequency', r.grid_freq_hz, 'powerFactor', r.grid_pf,
               'voltage', r.grid_volt_v, 'relay', r.grid_relay_status,
               -- one entry per phase this inverter reports (L1 [, L2, L3])
               'voltages', (select jsonb_agg(v) from unnest(array[r.grid_volt_v, r.grid_volt_l2_v, r.grid_volt_l3_v]) v where v is not null)),
             'load', jsonb_build_object('power', round(r.load_w), 'today', case when r.is_today then r.load_today_kwh end, 'total', r.load_total_kwh, 'frequency', r.load_freq_hz),
             'output', jsonb_build_object('power', round(r.output_w), 'voltage', r.output_volt_v, 'frequency', r.output_freq_hz,
               'voltages', (select jsonb_agg(v) from unnest(array[r.output_volt_v, r.output_volt_l2_v, r.output_volt_l3_v]) v where v is not null))) as snap,
           coalesce(m.ord, 9999) as ord
      from r left join plants.meta_info m on m.sn = r.sn left join st on st.sn = r.sn left join st5 on st5.sn = r.sn
  ),
  -- the inverters with a battery (a module count, else a charge read), in list order; reading: not
  -- "not reporting" by the plant's answer (plants.now, SOLAR-705 R1)
  bi as (
    select r.sn, coalesce(m.ord, 9999) as ord, coalesce(m.number_of_batteries, 1) as nb, coalesce(m.capacity_ah, 0) as ah,
           r.batt_soc as soc, plants.batt_temp(r.batt_temp_c) as t, plants.batt_temp_word(r.batt_temp_c) as word,
           plants.batt_temp(r.batt2_temp_c) as t2, plants.batt_temp_word(r.batt2_temp_c) as word2,
           r.batt2_soc is not null as two, r.batt2_soc as soc2,
           -- reports a second bank at all (a charge, volts or a temperature): it takes part in that bank's sensor check
           coalesce(r.batt2_soc, r.batt2_voltage_v, r.batt2_temp_c) is not null as has2,
           coalesce((select x.answer->'inverters'->r.sn->>'state' from plants.now x where x.plant = v_plant), 'not_reporting') <> 'not_reporting' as reading
      from r left join plants.meta_info m on m.sn = r.sn
     where coalesce(m.number_of_batteries, 1) > 0 or r.batt_soc > 0
  ),
  sh as (select coalesce((select c.battery_banks = 'shared' from public.plant_cfg(v_plant) c), false) as shared),
  -- each bank an inverter reports (a second one only when it reads its charge), for its sensor (SOLAR-828)
  bk as (select bi.reading, b.no, b.soc, b.t from bi cross join lateral (values (1, bi.soc, bi.t), (2, bi.soc2, bi.t2)) b(no, soc, t)
          where b.no = 1 or bi.has2),
  -- a shared pack's rows under the inverter that reads its sensor (the slaves read -100); one whose
  -- answer came back empty this minute is likely it; else the first
  pk as (
    select bi.* from bi, sh where not sh.shared
    union all
    (select bi.* from bi, sh where sh.shared order by bi.t is null, bi.t is null and bi.soc is not null, bi.ord, bi.sn limit 1)
  ),
  -- the hottest pack read now (SOLAR-794's word), a second bank's too
  -- (each bank only with its own charge read)
  hp as (select x.t, x.word from bi cross join lateral (values (case when bi.soc is not null then bi.t end, bi.word),
                                                               (case when bi.two then bi.t2 end, bi.word2)) x(t, word)
          where bi.reading and x.t is not null order by x.t desc limit 1)
  select jsonb_build_object(
    'inverters', coalesce((select jsonb_agg(snap order by ord, sn) from inv), '[]'::jsonb),
    'battery', jsonb_build_object(
      'modules', coalesce((select case when sh.shared then max(bi.nb) else sum(bi.nb) end from bi, sh group by sh.shared), 0),
      'ah', round(coalesce((select case when sh.shared then max(bi.ah) else sum(bi.ah) end from bi, sh group by sh.shared), 0)::numeric),
      'packs', coalesce((select sum(case when pk.two then 2 else 1 end) from pk), 0),
      'packSns', coalesce((select jsonb_agg(pk.sn order by pk.ord, pk.sn) from pk), '[]'::jsonb),
      'temp', (select round(hp.t::numeric) from hp), 'tempWord', (select hp.word from hp),
      -- a sensor not reading, judged bank by bank on the inverters reading now with that bank's charge
      -- read: a shared pack has one sensor (its slaves read -100), so it is judged only when every one
      -- of them answered
      'sensorOff', coalesce((select bool_or(x.off) from (
                               select count(*) filter (where bk.soc is not null) > 0
                                      and case when sh.shared
                                               then count(*) filter (where bk.soc is not null) = count(*)
                                                    and count(*) filter (where bk.soc is not null and bk.t is not null) = 0
                                               else count(*) filter (where bk.soc is not null and bk.t is null) > 0 end as off
                                 from bk, sh where bk.reading group by sh.shared, bk.no) x), false)))
    into v_out;
  return v_out;
end $function$;

-- a raw day is left until agg_minute_rollup has rolled up its minutes (it reads the raw rows to tell
-- which inverter read a refilled minute): a deploy or a failed 04:40 run can't let the 05:01 run drop it first
CREATE OR REPLACE PROCEDURE private.rollup_old_days(IN p_days integer DEFAULT 31, IN p_cap interval DEFAULT '00:01:00'::interval, IN p_target_rows integer DEFAULT 25000, IN p_slow interval DEFAULT '00:00:02'::interval)
 LANGUAGE plpgsql
AS $procedure$
declare
  cutoff  bigint := extract(epoch from ((now() at time zone 'UTC')::date - p_days)::timestamp at time zone 'UTC')::bigint;
  started timestamptz := clock_timestamp();
  my_pid  integer := pg_backend_pid();
  my_qs   timestamptz;
  skip    oid[] := '{}';
  c record; pr record;
  est double precision; w integer; t_to bigint; n_in bigint; n_out bigint;
  p bigint; live boolean; got boolean;
  t_key timestamptz; slow_ms integer := 0; slow_part text; busy boolean; have boolean; waits boolean;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy keeps its raw days (0339)
  if p_days is null or p_days < 1 then
    raise exception 'rollup_old_days: p_days must be 1 or more, got %', p_days;
  end if;
  select query_start into my_qs from pg_stat_activity where pid = my_pid;

  -- register partitions past the line; forget rows whose partition is gone or changed
  -- a partition replaced under the same name after part of it was rolled up: the new
  -- rows can't overwrite the buckets already written (on conflict do nothing), so stop
  -- and alert rather than drop the new raw rows. Clear by hand once checked.
  if exists (select 1 from private.rollup_progress g
              where g.next_ts > g.lo and to_regclass(format('public.%I', g.part_name)) is not null
                and not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi)) then
    raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
      (select string_agg(g.part_name, ', ') from private.rollup_progress g
        where g.next_ts > g.lo and to_regclass(format('public.%I', g.part_name)) is not null
          and not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi));
  end if;
  delete from private.rollup_progress g
   where not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi);
  for c in
    select p.relname as parent, ch.oid, ch.relname as name, ch.reltuples,
           private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'FROM') as lo,
           private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'TO')   as hi
      from pg_inherits i
      join pg_class ch on ch.oid = i.inhrelid
      join pg_class p  on p.oid  = i.inhparent
     where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
     order by 6, 1
  loop
    continue when c.hi > cutoff;
    -- a monthly, default or open-ended partition: not this job's
    if c.lo is null or c.hi is null or c.hi - c.lo <> 86400 or c.lo % 300 <> 0 then
      raise notice 'rollup_old_days: % is not a day partition, skipped', c.name;
      continue;
    end if;
    continue when exists (select 1 from private.rollup_progress where part_oid = c.oid);
    -- a raw day whose minutes agg_minute_rollup has not rolled up yet: it reads these raw rows to
    -- know which inverter read a refilled minute, so leave the day until it has (SOLAR-790 step 4)
    continue when c.parent = 'readings'
              and exists (select 1 from public.agg_minute a
                           where a.ts >= c.lo and a.ts < c.hi and a.plant_id is not null);
    -- rows a day: the planner's count, or the size on disk when it has none yet
    -- (pg_relation_size locks the table, so only for one not registered yet)
    est := greatest(c.reltuples, pg_relation_size(c.oid) / case when c.parent = 'readings' then 200 else 80 end, 1);
    w := least(86400, greatest(300, floor(p_target_rows * 86400.0 / est / 300) * 300))::integer;
    insert into private.rollup_progress (part_oid, part_name, parent, lo, hi, next_ts, width)
    values (c.oid, c.name, c.parent, c.lo, c.hi, c.lo, w)
    on conflict (part_oid) do nothing;
  end loop;
  commit;

  <<work>>
  loop
    exit when clock_timestamp() - started > p_cap;
    select * into pr from private.rollup_progress
     where hi <= cutoff and part_oid <> all (skip) order by lo, parent limit 1;
    exit when not found;
    -- minutes banked into a registered raw day since (a History refill): wait for agg_minute_rollup
    if pr.parent = 'readings' and exists (select 1 from public.agg_minute a
                                           where a.ts >= pr.lo and a.ts < pr.hi and a.plant_id is not null) then
      skip := skip || pr.part_oid;
      continue;
    end if;

    if pr.next_ts < pr.hi or cardinality(pr.redo) > 0 then
      -- ── a slice or a redo: the key, then the partition as registered ──
      if not private.rollup_try_key() then exit work; end if;
      select * into pr from private.rollup_progress where part_oid = pr.part_oid;
      if not found then commit; continue; end if;
      -- never wait for the table while holding the key: a history delete waits on the key
      busy := false;
      begin
        execute format('lock table public.%I in access share mode nowait', pr.part_name);
      exception
        when undefined_table then null;
        when lock_not_available then busy := true;
      end;
      if busy then commit; exit work; end if;
      if not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
        if pr.next_ts > pr.lo and to_regclass(format('public.%I', pr.part_name)) is not null then
          raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
            pr.part_name;
        end if;
        -- dropped, or replaced before any slice: forget it; a new one registers next run
        raise notice 'rollup_old_days: % changed since it was registered, progress dropped', pr.part_name;
        delete from private.rollup_progress where part_oid = pr.part_oid;
        commit;
        continue;
      end if;
      -- another run finished it meanwhile: let go of the key before the drop
      if pr.next_ts >= pr.hi and cardinality(pr.redo) = 0 then commit; continue; end if;
    end if;

    if pr.next_ts < pr.hi then
      -- ── a slice: mark it, then do it ──
      w := pr.width;
      if pr.attempt_pid is not null then
        perform pg_stat_clear_snapshot();
        select exists (select 1 from pg_stat_activity
                        where pid = pr.attempt_pid and pid <> my_pid
                          and state = 'active' and query_start = pr.attempt_qstart) into live;
        if live then commit; exit work; end if;
        -- the last slice died: half as wide for the rest of this partition
        w := greatest(300, (pr.attempt_width / 2 / 300) * 300);
        raise notice 'rollup_old_days: % slice of % s died, now % s', pr.part_name, pr.attempt_width, w;
      end if;
      update private.rollup_progress
         set width = w, attempt_width = w, attempt_pid = my_pid, attempt_qstart = my_qs, updated_at = now()
       where part_oid = pr.part_oid;
      commit;

      if not private.rollup_try_key() then
        -- a history delete or the sign check came in between: undo our mark, try later
        update private.rollup_progress set attempt_width = null, attempt_pid = null, attempt_qstart = null
         where part_oid = pr.part_oid and attempt_pid = my_pid and attempt_qstart = my_qs;
        commit;
        exit work;
      end if;
      t_key := clock_timestamp();
      select * into pr from private.rollup_progress where part_oid = pr.part_oid;
      if not found or pr.attempt_pid is distinct from my_pid or pr.attempt_qstart is distinct from my_qs then
        commit; continue;
      end if;
      -- never wait for the table while holding the key: a history delete waits on the key
      busy := false;
      begin
        execute format('lock table public.%I in access share mode nowait', pr.part_name);
      exception
        when undefined_table then null;
        when lock_not_available then busy := true;
      end;
      if busy then
        update private.rollup_progress set attempt_width = null, attempt_pid = null, attempt_qstart = null
         where part_oid = pr.part_oid and attempt_pid = my_pid and attempt_qstart = my_qs;
        commit;
        exit work;
      end if;
      if not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
        commit; continue;   -- the check at the top of the next turn forgets it
      end if;
      t_to := least(pr.next_ts + pr.width, pr.hi);
      execute format('select count(*) from public.%I where ts >= %s and ts < %s', pr.part_name, pr.next_ts, t_to)
        into n_in;
      perform private.rollup_partition(pr.parent, pr.part_name, pr.next_ts, t_to);
      update private.rollup_progress
         set next_ts = t_to, rows_in = rows_in + n_in,
             attempt_width = null, attempt_pid = null, attempt_qstart = null, updated_at = now()
       where part_oid = pr.part_oid;
      commit;
      if clock_timestamp() - t_key > p_slow and pr.width > 300 then
        -- held the key too long: narrower from the next slice on
        update private.rollup_progress set width = greatest(300, (width / 2 / 300) * 300)
         where part_oid = pr.part_oid;
        commit;
      elsif pr.width = 300 and extract(epoch from clock_timestamp() - t_key) * 1000 > slow_ms then
        -- the slowest slice that can't get narrower: the early warning for SOLAR-659
        slow_ms := (extract(epoch from clock_timestamp() - t_key) * 1000)::integer;
        slow_part := pr.part_name;
      end if;

    elsif cardinality(pr.redo) > 0 then
      -- ── one plant again, from raw rows its sign check flipped (readings only) ──
      p := pr.redo[1];
      if pr.parent = 'readings' then
        delete from public.readings_5m where plant_id = p and ts >= pr.lo and ts < pr.hi;
        n_out := private.rollup_partition(pr.parent, pr.part_name, pr.lo, pr.hi, p);
        raise notice 'rollup_old_days: % redone for plant %, % buckets', pr.part_name, p, n_out;
      end if;
      update private.rollup_progress set redo = array_remove(redo, p), updated_at = now()
       where part_oid = pr.part_oid;
      commit;

    else
      -- ── the drop: every lock without waiting, a few tries ──
      got := false;
      for i in 1..10 loop
        waits := false;
        begin
          execute format('lock table only public.%I in access exclusive mode nowait', pr.parent);
          if not pg_try_advisory_xact_lock(8, 651) then
            raise exception 'rollup key busy' using errcode = 'lock_not_available';
          end if;
          select * into pr from private.rollup_progress where part_oid = pr.part_oid;
          have := found;
          if have then
            -- the child too, before reading its bounds (that locks it), all without waiting
            begin
              execute format('lock table public.%I in access exclusive mode nowait', pr.part_name);
            exception when undefined_table then
              null;
            end;
            -- no History refill can bank a minute of this day between the check below and the drop
            if pr.parent = 'readings' then
              lock table public.agg_minute in share mode nowait;
            end if;
          end if;
          if not have then
            null;   -- another run dropped it
          elsif not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
            if to_regclass(format('public.%I', pr.part_name)) is not null then
              raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
                pr.part_name;
            end if;
            delete from private.rollup_progress where part_oid = pr.part_oid;
          elsif pr.parent = 'readings' and exists (select 1 from public.agg_minute a
                                                    where a.ts >= pr.lo and a.ts < pr.hi and a.plant_id is not null) then
            waits := true;   -- a minute banked since the check above: wait for agg_minute_rollup
          elsif pr.next_ts >= pr.hi and cardinality(pr.redo) = 0 then
            execute format('drop table public.%I', pr.part_name);
            insert into private.partitions_dropped (partition_name, upper_bound, rows_dropped)
            values (pr.part_name, to_timestamp(pr.hi), pr.rows_in)
            on conflict (partition_name) do update
              set dropped_at = now(), upper_bound = excluded.upper_bound, rows_dropped = excluded.rows_dropped;
            delete from private.rollup_progress where part_oid = pr.part_oid;
          end if;
          got := true;
        exception when lock_not_available then
          got := false;
        end;
        if got then
          commit;
          if waits then skip := skip || pr.part_oid; end if;
          exit;
        end if;
        rollback;
        perform pg_sleep(0.2);
      end loop;
      if not got then
        raise notice 'rollup_old_days: % busy, drop left for the next run', pr.part_name;
        skip := skip || pr.part_oid;
      end if;
    end if;
  end loop;

  -- the slow-slice alarm stays up for 24 h, so the cron check can't miss a one-off
  if slow_ms > extract(epoch from p_slow) * 1000 then
    insert into private.rollup_slow (part_name, ms) values (slow_part, slow_ms);
  end if;
  delete from private.rollup_slow where at < now() - interval '30 days';
  commit;

  -- a raw day waiting for agg_minute_rollup is not stuck: that job has its own check
  if exists (select 1 from private.rollup_progress g where g.created_at < now() - interval '24 hours'
              and not (g.parent = 'readings' and exists (select 1 from public.agg_minute a
                        where a.ts >= g.lo and a.ts < g.hi and a.plant_id is not null))) then
    raise exception 'rollup_old_days: % waiting over 24 h, not yet rolled up and dropped',
      (select string_agg(g.part_name, ', ' order by g.lo, g.parent) from private.rollup_progress g
        where g.created_at < now() - interval '24 hours'
          and not (g.parent = 'readings' and exists (select 1 from public.agg_minute a
                    where a.ts >= g.lo and a.ts < g.hi and a.plant_id is not null)));
  end if;
  select part_name, ms into slow_part, slow_ms from private.rollup_slow
   where at > now() - interval '24 hours' order by ms desc limit 1;
  if found then
    raise exception 'rollup_old_days: a 300 s slice of % held the rollup key % ms in the last 24 h; plants are near the limit, see SOLAR-659',
      slow_part, slow_ms;
  end if;
end $procedure$;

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
