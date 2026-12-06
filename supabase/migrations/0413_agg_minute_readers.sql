-- SOLAR-790 plan 3a: the readers of public.agg_minute move off it, so it can stop being written
-- (3b) and go (plan 2). Writers are untouched here; agg_minute is still written and read by
-- plants.blocks_build/minute_blocks (the brand's plant-feed minutes, 3b) and the history coverage
-- (its own step). The functions plants.now_build calls are SOLAR-839's.
--   the minutes read, by plant: public.readings (one row per inverter per minute read; on prod the
--     same plant-minutes as agg_minute's poller rows, 6 Dec 2026)
--   the plant's charge: its inverters' charge averaged over those above 0, rounded, as the poller's
--     plant row (agg_minute.soc) had it; email_plant_apply now asks public.soc_at
--   public.q_by_hour (Trends by hour): the plant's 5-minute slots (plants.block_slots), which hold
--     history refills too (agg_minute's 'invhistory' minutes are not in the raw readings); a figure
--     moves by up to 2% or 10 W (scripts/agg-readers-compare.mjs on production data)
--   billing.has_history: agg_minute left out (on prod no plant has minutes without a reading,
--     a 5-minute row, a brand total or inverter history, 6 Dec 2026)
-- Going back: the functions as in the migrations before this one.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.soc_at(p_plant bigint, p_at bigint)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the plant's charge at its newest minute in the 10 minutes to p_at: its inverters' charge
  -- averaged over those reading one (a dropped BMS link reads 0), as the poller's plant row had it
  -- (SOLAR-790 plan 3: from the raw readings, not agg_minute)
  select x.soc from (select r.ts, round(avg(r.batt_soc) filter (where r.batt_soc > 0)::numeric)::int as soc
                       from public.readings r
                      where r.plant_id = p_plant and r.ts between p_at - 600 and p_at
                      group by r.ts) x
   where x.soc is not null
   order by x.ts desc limit 1
$function$;

CREATE OR REPLACE FUNCTION private.email_plant_apply(p_plant bigint, p_ts bigint, f jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  s private.plant_alert_state;
  present boolean := (f->>'present')::boolean;
  dev bigint := (f->>'dev')::bigint;
  temp numeric := (f->>'temp')::numeric;
  spread numeric := (f->>'spread')::numeric;
  k text;
  off jsonb;                                                                     -- 0164
begin
  insert into private.plant_alert_state (plant_id) values (p_plant) on conflict do nothing;
  select * into s from private.plant_alert_state where plant_id = p_plant for update;
  if s.stepped_ts is not null and p_ts <= s.stepped_ts then return; end if;

  -- Grid. Unknown minutes (no voltage reported) are skipped. Off and back each on the first
  -- known minute that says so (SOLAR-727; was 3 minutes off, 5 back).
  if present is not null then
    if present is distinct from s.grid_run_on then
      s.grid_run_on := present; s.grid_run_n := 1; s.grid_run_start := p_ts;
    else
      s.grid_run_n := s.grid_run_n + 1;
    end if;
    if s.grid_on is distinct from s.grid_run_on
       and s.grid_run_n >= 1 then
      if s.grid_on is null then
        null;                                       -- first state seen: taken silently
      elsif not s.grid_run_on then
        -- G4 (SOLAR-705): never for an off-grid plant, or one with "Uses the grid" off
        if not exists (select 1 from plants.now n where n.plant = p_plant
                        and (n.answer->'grid'->>'kind' = 'off_grid' or n.answer->'grid'->>'uses' = 'false')) then
          k := 'grid_down:' || p_plant || ':' || s.grid_run_start;
          off := coalesce(private.outage_start(p_plant, s.grid_run_start),          -- SOLAR-816
                        jsonb_build_object('since', s.grid_run_start));
          perform private.email_enqueue_plant(p_plant, 'grid_down', k, off || jsonb_build_object(   -- 0164
            'chargePct', public.soc_at(p_plant, p_ts)));
          s.grid_off_key := k;
          s.grid_run_start := (off->>'since')::bigint;                                 -- 0164: grid back counts from here
        end if;
      elsif s.grid_off_key is not null then
        -- SOLAR-835: since and from saved here, so the bell shows them as sent (it worked them out on every
        -- read); the bell shows its Grid off with these too, so Off minutes that landed late move both,
        -- from the minute the outage was seen (the number in its Grid off's key), as 0406 did for older ones
        off := private.outage_start(p_plant, coalesce(substring(s.grid_off_key from '^grid_down:[0-9]+:([0-9]+)$')::bigint, s.grid_since));  -- SOLAR-816
        -- with no grid minute known: the start its Grid off saved, else the one seen then
        perform private.email_enqueue_plant(p_plant, 'grid_back', 'grid_back:' || p_plant || ':' || split_part(s.grid_off_key, ':', 3),  -- SOLAR-816: its own outage's
          coalesce(off,
                   (select jsonb_strip_nulls(jsonb_build_object('since', d.data->'since', 'from', d.data->'from'))
                      from public.email_queue d where d.key = s.grid_off_key and d.kind = 'grid_down' and d.data ? 'since'
                     order by d.id limit 1),
                   jsonb_build_object('since', s.grid_since)) || jsonb_build_object('at', s.grid_run_start), s.grid_off_key);
        s.grid_off_key := null;
      end if;
      s.grid_on := s.grid_run_on; s.grid_since := s.grid_run_start;
    end if;
  end if;

  -- Readings: SunSynk's own clock, the newest device_time on the plant this minute.
  -- While stale, back on the first new reading (SOLAR-727, was 15 min of steady readings).
  -- new_ts: the minute it reached us, which the sweep counts from.
  if dev is not null and dev > coalesce(s.last_dev, 0) then
    if s.stale then
      if s.stale_key is not null then
        perform private.email_enqueue_plant(p_plant, 'logger_back', 'logger_back:' || substr(s.stale_key, 14),
          jsonb_build_object('since', split_part(s.stale_key, ':', 3)::bigint, 'at', dev), s.stale_key);
      end if;
      s.stale := false; s.stale_key := null; s.stale_clear_at := null;
    end if;
    s.last_dev := dev;
    s.new_ts := p_ts;
  end if;

  -- Battery temperature: the hottest inverter this minute, hot by plants.batt_temp_word (over 45 C,
  -- unrounded, as the app shows it), on the first such minute. Ends on the first minute at 43 C or below
  -- (SOLAR-727; was 3 minutes in a row, and 15 min at 43 C).
  if (f->>'has_batt')::boolean and temp is not null then
    s.hot_run_n := case when plants.batt_temp_word(temp::float8) is distinct from 'hot' then 0
                        when p_ts - coalesce(s.hot_at, 0) <= 120 then s.hot_run_n + 1 else 1 end;
    s.hot_temp := round(temp); s.hot_at := p_ts;
    if not s.hot and s.hot_run_n >= 1 then
      s.hot := true; s.hot_since := p_ts; s.hot_n := 1; s.hot_sent_at := now(); s.hot_clear_at := null;
      perform private.email_enqueue_plant(p_plant, 'batt_hot', 'batt_hot:' || p_plant || ':' || s.hot_since || ':1',
        jsonb_build_object('at', p_ts, 'tempC', round(temp), 'limitC', plants.batt_hot_c()));
    elsif s.hot and temp <= 43 then
      s.hot_clear_at := coalesce(s.hot_clear_at, p_ts);
      if true then                                -- SOLAR-727: no 15 min wait
        perform private.email_enqueue_plant(p_plant, 'batt_hot_back', 'batt_hot_back:' || p_plant || ':' || s.hot_since,
          jsonb_build_object('since', s.hot_since, 'at', s.hot_clear_at, 'tempC', round(temp)),
          'batt_hot:' || p_plant || ':' || s.hot_since || ':1');
        s.hot := false; s.hot_clear_at := null;
      end if;
    elsif s.hot then
      s.hot_clear_at := null;
    end if;
  end if;

  -- Charge spread between inverters' own batteries: uneven on the first minute 10 points
  -- apart, even on the first under 8 (SOLAR-727; was 60 min and 15 min).
  if (f->>'has_batt')::boolean and not (f->>'shared')::boolean then
    if spread is not null then
      if spread >= 10 then
        s.drift_run_start := coalesce(s.drift_run_start, p_ts);
        s.drift_clear_at := null;
        s.drift_banks := (select jsonb_agg(jsonb_build_object('name', coalesce(nullif(m.alias, ''), 'Inverter ' || r.sn),
                                                              'chargePct', round(r.batt_soc)::int) order by m.ord nulls last, r.sn)
                            from public.readings r left join plants.meta_info m on m.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100);
        if not s.drift then
          s.drift := true; s.drift_since := s.drift_run_start; s.drift_n := 1; s.drift_sent_at := now();
          perform private.email_enqueue_plant(p_plant, 'bank_drift', 'bank_drift:' || p_plant || ':' || s.drift_since || ':1',
            jsonb_build_object('since', s.drift_since, 'banks', s.drift_banks));
        end if;
      else
        s.drift_run_start := null;
        if s.drift and spread < 8 then
          s.drift_clear_at := coalesce(s.drift_clear_at, p_ts);
          if true then                            -- SOLAR-727: no 15 min wait
            perform private.email_enqueue_plant(p_plant, 'bank_drift_back', 'bank_drift_back:' || p_plant || ':' || s.drift_since,
              jsonb_build_object('since', s.drift_since, 'at', s.drift_clear_at,
                'banks', (select jsonb_agg(jsonb_build_object('name', coalesce(nullif(m.alias, ''), 'Inverter ' || r.sn),
                                                              'chargePct', round(r.batt_soc)::int) order by m.ord nulls last, r.sn)
                            from public.readings r left join plants.meta_info m on m.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100)),
              'bank_drift:' || p_plant || ':' || s.drift_since || ':1');
            s.drift := false; s.drift_clear_at := null;
          end if;
        elsif s.drift then
          s.drift_clear_at := null;
        end if;
      end if;
    end if;
  elsif s.drift or s.drift_run_start is not null then
    s.drift := false; s.drift_run_start := null; s.drift_clear_at := null;
  end if;

  s.stepped_ts := p_ts;
  update private.plant_alert_state set
    grid_on = s.grid_on, grid_since = s.grid_since, grid_off_key = s.grid_off_key,
    grid_run_on = s.grid_run_on, grid_run_n = s.grid_run_n, grid_run_start = s.grid_run_start,
    last_dev = s.last_dev, new_ts = s.new_ts, stale = s.stale, stale_key = s.stale_key, stale_clear_at = s.stale_clear_at,
    hot = s.hot, hot_since = s.hot_since, hot_temp = s.hot_temp, hot_at = s.hot_at, hot_sent_at = s.hot_sent_at, hot_n = s.hot_n,
    hot_run_n = s.hot_run_n, hot_clear_at = s.hot_clear_at,
    drift = s.drift, drift_run_start = s.drift_run_start, drift_since = s.drift_since, drift_banks = s.drift_banks,
    drift_sent_at = s.drift_sent_at, drift_n = s.drift_n, drift_clear_at = s.drift_clear_at, stepped_ts = s.stepped_ts
  where plant_id = p_plant;
end $function$;

CREATE OR REPLACE FUNCTION public.alerts_now(p_ts bigint, p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m bigint;
  r jsonb;
  failed jsonb := '[]'::jsonb;
begin
  for m in
    -- the minutes read in the 10 before (raw readings: one per plant per minute read, SOLAR-790 plan 3)
    select distinct r.ts from public.readings r join private.plant_alert_state s on s.plant_id = r.plant_id
     where r.plant_id = any (p_plants) and r.ts >= p_ts - 600 and r.ts < p_ts and r.ts > coalesce(s.stepped_ts, 0)
     order by 1
  loop
    r := public.email_poll_step(m, '[]'::jsonb, p_plants);
    failed := failed || coalesce(r->'failed', '[]'::jsonb);
  end loop;
  r := public.email_poll_step(p_ts, '[]'::jsonb, p_plants);
  return jsonb_build_object('plants', r->'plants', 'failed', failed || coalesce(r->'failed', '[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION private.alerts_minute()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  last_done bigint := (select c.value::bigint from public.app_config c where c.key = 'ALERTS_DONE_TS');
  -- two minutes back: every read of that minute has saved or given up by then (50 s deadline)
  upto bigint := (floor(extract(epoch from now()) / 60) * 60)::bigint - 120;
  m bigint;
  n int := 0;
begin
  if not pg_try_advisory_xact_lock(hashtext('private.alerts_minute')) then return jsonb_build_object('busy', true); end if;
  m := greatest(coalesce(last_done, upto - 60), upto - 600) + 60;
  while m <= upto loop
    perform public.email_poll_step(m, '[]'::jsonb, array(select distinct r.plant_id from public.readings r where r.ts = m order by 1));
    insert into public.app_config (key, value, note) values ('ALERTS_DONE_TS', m, 'the last minute the alert step ran for (private.alerts_minute)')
    on conflict (key) do update set value = excluded.value;
    n := n + 1;
    m := m + 60;
  end loop;
  return jsonb_build_object('minutes', n, 'upto', upto);
end $function$;

CREATE OR REPLACE FUNCTION billing.has_history(p_plant bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
begin
  if p_plant is null then return false; end if;
  -- the tables keyed on the plant first; readings last, a probe of each day table (SOLAR-745)
  -- (agg_minute left out, SOLAR-790 plan 3a: its minutes are readings or a history import's, which
  -- the tables below hold too)
  if exists (select 1 from public.agg_5m where plant_id = p_plant)
     or exists (select 1 from public.plant_energy where plant_id = p_plant)
     or exists (select 1 from public.inverter_history where plant_id = p_plant) then
    return true;
  end if;
  return plants.has_reading(p_plant);
end $function$;

CREATE OR REPLACE FUNCTION public.q_by_hour(p_plant bigint, p_days integer DEFAULT 14)
 RETURNS TABLE(hour integer, pv_w numeric, load_w numeric, baseline_load_w numeric, grid_w numeric, soc numeric, samples bigint, surplus_w numeric, spare_w numeric, solar_w numeric, batt_load_w numeric, grid_load_w numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with pz as (select public.plant_tz(p_plant) as tz),
  -- at most 7 days, and only whole days count. The plant's 5-minute slots (plants.block_slots, the
  -- blocks' one read: live minutes and history refills alike; battery + = charging), one sample each
  -- (SOLAR-790 plan 3a: was the minutes of agg_minute)
  since as (select (extract(epoch from now())::bigint - least(p_days, 7) * 86400) as t),
  sl as (select k.* from since, plants.block_slots(p_plant, since.t - since.t % 300, extract(epoch from now())::bigint) k
          where k.ts >= since.t),
  day_stats as (
    select public.local_day_tz(ts, (select tz from pz)) as d, count(distinct public.local_hour_tz(ts, (select tz from pz))) as hours
      from sl group by 1
  ),
  d as (
    select public.local_hour_tz(ts, (select tz from pz)) as hour,
           coalesce(pv_w, 0) as pv, coalesce(load_w, 0) as load, coalesce(batt_w, 0) as batt, coalesce(grid_w, 0) as grid, soc,
           least(coalesce(pv_w, 0), coalesce(load_w, 0)) as s2l
      from sl
     where public.local_day_tz(ts, (select tz from pz)) in (select d from day_stats where hours >= 24)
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

commit;
