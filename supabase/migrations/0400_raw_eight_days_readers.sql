-- SOLAR-790 step 4, part 1: readers that look past 8 days of raw minutes read the 5-minute rows there.
-- The keep stays 31 days until part 2 switches the schedule; with 31 days every answer here is unchanged.
-- The rollup keeps a lifetime counter that read only 0 as 0 (was null), so a 5-minute row says it.
-- q_missing_minutes_day had no caller but a test: dropped.

-- an inverter's newest 5-minute row with a lifetime counter (inverter_counters, q_grid_feed_scale):
-- an inverter without counters would otherwise be read back through all its rows every build
create index if not exists readings_5m_counters on public.readings_5m (plant_id, sn, ts)
 where (pv_total_kwh is not null or load_total_kwh is not null or grid_import_total_kwh is not null or grid_export_total_kwh is not null or batt_chg_total_kwh is not null or batt_dischg_total_kwh is not null);

CREATE OR REPLACE FUNCTION private.rollup_partition(p_parent text, p_child text, p_from bigint DEFAULT NULL::bigint, p_to bigint DEFAULT NULL::bigint, p_plant bigint DEFAULT NULL::bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare n bigint; f text := '';
begin
  if (p_from is null) <> (p_to is null) then
    raise exception 'rollup_partition: give both p_from and p_to, or neither';
  end if;
  if p_from is not null then
    -- a slice never cuts a 5-minute bucket: on conflict do nothing would keep half of it
    if p_from % 300 <> 0 or p_to % 300 <> 0 then
      raise exception 'rollup_partition: % to % is not on 5-minute bounds', p_from, p_to;
    end if;
    f := format(' and ts >= %s and ts < %s', p_from, p_to);
  end if;
  if p_plant is not null then
    f := f || format(' and plant_id = %s', p_plant);
  end if;
  if p_parent = 'readings' then
    execute format($q$
      insert into public.readings_5m (plant_id, sn, ts, n, n_fresh, n_carried, status_last, status_kinds, relay_last, relay_open_min, grid_off_min, pv_w_avg, pv_w_min, pv_w_max, batt_w_avg, batt_w_min, batt_w_max, batt_power_w_avg, batt_power_w_min, batt_power_w_max, grid_w_avg, grid_w_min, grid_w_max, load_w_avg, load_w_min, load_w_max, output_w_avg, output_w_min, output_w_max, batt2_power_w_avg, batt2_power_w_min, batt2_power_w_max, batt_current_a_avg, batt_current_a_min, batt_current_a_max, batt2_current_a_avg, batt2_current_a_min, batt2_current_a_max, batt_voltage_v_avg, batt_voltage_v_min, batt_voltage_v_max, batt2_voltage_v_avg, batt2_voltage_v_min, batt2_voltage_v_max, grid_volt_v_avg, grid_volt_v_min, grid_volt_v_max, grid_volt_l2_v_avg, grid_volt_l2_v_min, grid_volt_l2_v_max, grid_volt_l3_v_avg, grid_volt_l3_v_min, grid_volt_l3_v_max, output_volt_v_avg, output_volt_v_min, output_volt_v_max, output_volt_l2_v_avg, output_volt_l2_v_min, output_volt_l2_v_max, output_volt_l3_v_avg, output_volt_l3_v_min, output_volt_l3_v_max, batt_soc_avg, batt_soc_min, batt_soc_max, batt2_soc_avg, batt2_soc_min, batt2_soc_max, batt_temp_c_avg, batt_temp_c_min, batt_temp_c_max, batt2_temp_c_avg, batt2_temp_c_min, batt2_temp_c_max, grid_freq_hz_min, grid_freq_hz_max, load_freq_hz_min, load_freq_hz_max, output_freq_hz_min, output_freq_hz_max, grid_pf_avg, grid_in_w_avg, grid_out_w_avg, batt_pos_w_avg, batt_neg_w_avg, pv_today_kwh, pv_total_kwh, batt_chg_today_kwh, batt_dischg_today_kwh, batt_chg_total_kwh, batt_dischg_total_kwh, grid_import_today_kwh, grid_export_today_kwh, grid_import_total_kwh, grid_export_total_kwh, load_today_kwh, load_total_kwh)
      select plant_id, sn, (ts / 300) * 300,
           count(*),
           count(*) filter (where device_time is not null and not coalesce(carried, false)),
           count(*) filter (where carried),
           (array_agg(status order by ts desc))[1],
           count(distinct status),
           (array_agg(grid_relay_status order by ts desc))[1],
           count(*) filter (where grid_relay_status = '0'),
           count(*) filter (where device_time is not null and grid_volt_v is not null and not public.grid_live(grid_volt_v)),
           avg(pv_w),
           min(pv_w),
           max(pv_w),
           avg(batt_w),
           min(batt_w),
           max(batt_w),
           avg(batt_power_w),
           min(batt_power_w),
           max(batt_power_w),
           avg(grid_w),
           min(grid_w),
           max(grid_w),
           avg(load_w),
           min(load_w),
           max(load_w),
           avg(output_w),
           min(output_w),
           max(output_w),
           avg(batt2_power_w),
           min(batt2_power_w),
           max(batt2_power_w),
           avg(batt_current_a),
           min(batt_current_a),
           max(batt_current_a),
           avg(batt2_current_a),
           min(batt2_current_a),
           max(batt2_current_a),
           avg(batt_voltage_v),
           min(batt_voltage_v),
           max(batt_voltage_v),
           avg(batt2_voltage_v),
           min(batt2_voltage_v),
           max(batt2_voltage_v),
           avg(grid_volt_v),
           min(grid_volt_v),
           max(grid_volt_v),
           avg(grid_volt_l2_v),
           min(grid_volt_l2_v),
           max(grid_volt_l2_v),
           avg(grid_volt_l3_v),
           min(grid_volt_l3_v),
           max(grid_volt_l3_v),
           avg(output_volt_v),
           min(output_volt_v),
           max(output_volt_v),
           avg(output_volt_l2_v),
           min(output_volt_l2_v),
           max(output_volt_l2_v),
           avg(output_volt_l3_v),
           min(output_volt_l3_v),
           max(output_volt_l3_v),
           avg(nullif(batt_soc, 0)),
           min(nullif(batt_soc, 0)),
           max(nullif(batt_soc, 0)),
           avg(nullif(batt2_soc, 0)),
           min(nullif(batt2_soc, 0)),
           max(nullif(batt2_soc, 0)),
           avg(plants.batt_temp(batt_temp_c)),
           min(plants.batt_temp(batt_temp_c)),
           max(plants.batt_temp(batt_temp_c)),
           avg(plants.batt_temp(batt2_temp_c)),
           min(plants.batt_temp(batt2_temp_c)),
           max(plants.batt_temp(batt2_temp_c)),
           min(grid_freq_hz),
           max(grid_freq_hz),
           min(load_freq_hz),
           max(load_freq_hz),
           min(output_freq_hz),
           max(output_freq_hz),
           avg(grid_pf),
           avg(greatest(grid_w, 0)),
           avg(greatest(-grid_w, 0)),
           avg(greatest(batt_w, 0)),
           avg(greatest(-batt_w, 0)),
           (array_agg(pv_today_kwh order by ts desc) filter (where pv_today_kwh is not null))[1],
           -- a lifetime counter: its newest non-zero value (a 0 between is a glitch), else 0 when it read only 0
           -- (a slave's grid, a battery-only inverter's pv), null only when it never read (SOLAR-790 step 4)
           coalesce((array_agg(pv_total_kwh order by ts desc) filter (where pv_total_kwh <> 0))[1], (array_agg(pv_total_kwh order by ts desc) filter (where pv_total_kwh is not null))[1]),
           (array_agg(batt_chg_today_kwh order by ts desc) filter (where batt_chg_today_kwh is not null))[1],
           (array_agg(batt_dischg_today_kwh order by ts desc) filter (where batt_dischg_today_kwh is not null))[1],
           coalesce((array_agg(batt_chg_total_kwh order by ts desc) filter (where batt_chg_total_kwh <> 0))[1], (array_agg(batt_chg_total_kwh order by ts desc) filter (where batt_chg_total_kwh is not null))[1]),
           coalesce((array_agg(batt_dischg_total_kwh order by ts desc) filter (where batt_dischg_total_kwh <> 0))[1], (array_agg(batt_dischg_total_kwh order by ts desc) filter (where batt_dischg_total_kwh is not null))[1]),
           (array_agg(grid_import_today_kwh order by ts desc) filter (where grid_import_today_kwh is not null))[1],
           (array_agg(grid_export_today_kwh order by ts desc) filter (where grid_export_today_kwh is not null))[1],
           coalesce((array_agg(grid_import_total_kwh order by ts desc) filter (where grid_import_total_kwh <> 0))[1], (array_agg(grid_import_total_kwh order by ts desc) filter (where grid_import_total_kwh is not null))[1]),
           coalesce((array_agg(grid_export_total_kwh order by ts desc) filter (where grid_export_total_kwh <> 0))[1], (array_agg(grid_export_total_kwh order by ts desc) filter (where grid_export_total_kwh is not null))[1]),
           (array_agg(load_today_kwh order by ts desc) filter (where load_today_kwh is not null))[1],
           coalesce((array_agg(load_total_kwh order by ts desc) filter (where load_total_kwh <> 0))[1], (array_agg(load_total_kwh order by ts desc) filter (where load_total_kwh is not null))[1])
        from public.%I
       where plant_id is not null%s
       group by plant_id, sn, (ts / 300) * 300
      on conflict do nothing$q$, p_child, f);
  elsif p_parent = 'strings' then
    execute format($q$
      insert into public.strings_5m (plant_id, sn, no, ts, n, volt_v_avg, volt_v_min, volt_v_max, current_a_avg, current_a_min, current_a_max, power_w_avg, power_w_min, power_w_max, today_kwh)
      select plant_id, sn, no, (ts / 300) * 300,
           count(*),
           avg(volt_v),
           min(volt_v),
           max(volt_v),
           avg(current_a),
           min(current_a),
           max(current_a),
           avg(power_w),
           min(power_w),
           max(power_w),
           (array_agg(today_kwh order by ts desc) filter (where today_kwh <> 0))[1]
        from public.%I
       where plant_id is not null%s
       group by plant_id, sn, no, (ts / 300) * 300
      on conflict do nothing$q$, p_child, f);
  else
    raise exception 'rollup_partition: unknown parent %', p_parent;
  end if;
  get diagnostics n = row_count;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION private.grid_minutes(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, present boolean, at bigint, until bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- G1/G2 (SOLAR-705), per minute: a vote counts while it is fresh (its inverter's: 10 min, or a
  -- slower logger's hold plus the poll's minute); of those only the ones with the newest device time
  -- vote; L1 over 100 V is On, a dated 0 V or a low voltage is Off, an undated 0 V does not vote. A
  -- minute with no stored voltage takes the brand's history: 40 Hz or more is On. until: when the
  -- deciding evidence stops saying the grid's state (G1 now: until it has passed, and due then).
  -- each inverter's freshness, as of the window's end (the one hold rule, private.hold_s)
  with vh as materialized (select u.sn, greatest(600, u.hold_s + 60) as fresh from private.hold_s(p_plant, p_to, 'live') u),
  voters as (
    -- an impossible upload time (device_ts null) is no date: it neither dates a vote nor wins
    -- "newest" over a real one (as text, '2099-02-30' beat any real time; SOLAR-785)
    select r.ts, r.sn, r.grid_volt_v, case when private.device_ts(r.device_time) is not null then r.device_time end as device_time
      from public.readings r
     where r.plant_id = p_plant
       and r.ts >= p_from - 900 and r.ts < p_to   -- 15 min before (the longest hold): where a held sample stops (hist)
       and r.grid_volt_v is not null
       and (r.grid_volt_v <> 0 or private.device_ts(r.device_time) is not null)
  ),
  fv as (
    -- the votes still fresh: an old upload carried into this minute does not vote
    select x.* from (
      select v.*, extract(epoch from (private.device_ts(v.device_time) at time zone plants.tz(p_plant)))::bigint as dev,
             coalesce((select vh.fresh from vh where vh.sn = v.sn), 600) as fresh
        from voters v) x
     where x.dev is null or x.dev >= x.ts - x.fresh
  ),
  newest as (select v.ts, max(v.device_time) as dt from fv v group by v.ts),
  ours as (
    select v.ts, bool_or(public.grid_live(v.grid_volt_v)) as present, coalesce(min(v.dev), v.ts) as at,
           -- an On vote decides (one inverter On is On), so its own freshness says how long
           coalesce(max(coalesce(v.dev, v.ts) + v.fresh) filter (where public.grid_live(v.grid_volt_v)),
                    max(coalesce(v.dev, v.ts) + v.fresh)) as until
      from fv v join newest n on n.ts = v.ts
     where v.device_time is not distinct from n.dt
     group by v.ts
  ),
  nogrid as (
    -- an owner who said "no grid": the brand's frequency is the inverter's own (G3)
    select coalesce((select c.features_source = 'user' and c.has_grid = false
                       from plants.settings c where c.plant_id = p_plant), false) as yes
  ),
  hs as materialized (
    select h.sn, h.ts, h.grid_fac_hz >= 40 as present
      from public.inverter_history h
     where h.plant_id = p_plant
       and h.ts >= p_from - 900 and h.ts < p_to
       and h.grid_fac_hz is not null
       and not (select yes from nogrid)
  ),
  -- how long each inverter's sample holds: the one shared rule, as stored (hold_s)
  -- (materialized: read only when there are samples, and once)
  hh as materialized (select u.sn, u.hold_s::bigint as hold from private.hold_s(p_plant, p_to, 'history') u),
  hist as (
    -- a history sample holds each minute up to the next sample of its inverter, as toMinutes
    -- does (minute m takes the newest sample at or before m*60+59, under the hold older): samples
    -- come every 1, 5, 10 minutes or other, so one minute per sample counted a fraction of an
    -- outage and broke the band between samples (SOLAR-783). At most the inverter's hold
    -- (hh, hold_s): a longer gap is an outage of the feed and stays empty. It stops at the next minute our
    -- own reading votes: that is newer evidence. And only past minutes, besides the sample's own:
    -- a minute read now must not be taken before its reading lands. A minute any inverter has
    -- 40 Hz or more for is On.
    select m.ts, bool_or(s.present) as present,
           coalesce(max(s.ts) filter (where s.present), max(s.ts)) as at,   -- the evidence that decided
           -- how long it says the grid's state: 10 min, or the sample's hold plus the poll's minute
           coalesce(max(s.ts + greatest(600, s.hold + 60)) filter (where s.present), max(s.ts + greatest(600, s.hold + 60))) as until
      from (select e.ts, e.present, lead(e.ts) over (partition by e.sn order by e.ts) as nx, e.nv,
                   coalesce((select hh.hold from hh where hh.sn = e.sn), 360) as hold
              from (select x.sn, x.ts, x.present,
                           -- the next minute with a vote of ours: newest first, so the frame only grows
                           min(x.m) filter (where x.sn is null) over (order by x.ts desc, x.sn nulls last
                                                                      rows between unbounded preceding and 1 preceding) as nv
                      from (select hs.sn, hs.ts, hs.present, null::bigint as m from hs
                            union all
                            -- ours by its evidence's time: a reading taken after the sample
                            select null, o.at, null, o.ts from ours o) x) e
             where e.sn is not null) s
      cross join lateral generate_series((s.ts / 60) * 60,
                                         least(s.ts + s.hold - 60, coalesce(s.nx - 60, s.ts + s.hold - 60), coalesce(s.nv - 60, s.ts + s.hold - 60),
                                               greatest(s.ts, extract(epoch from now())::bigint - 120)), 60) m(ts)
     where m.ts >= p_from and m.ts < p_to
     group by m.ts
  ),
  -- past 8 days the minutes are rolled up (SOLAR-783, SOLAR-790 step 4): a 5-minute slot with no minutes left takes
  -- its 5-minute rows. Readings: On for as many minutes as the inverter with the most On minutes
  -- had (one inverter with voltage is On, as above), the rest Off; brand
  -- history: the whole slot On at 40 Hz or more. Only for a window of about a day that reaches
  -- back (the Grid screen's day), not for the callers that read back to the last On.
  r5 as (
    select f.ts + i * 60 as ts, i >= f.k as present, f.ts + i * 60 as at
      from (select r.ts, least(max(r.n), 5) as n,
                   -- Off: the slot's minutes less the most any inverter had On. An inverter with
                   -- nothing over 100 V had none On (an undated low voltage votes Off too)
                   greatest(least(max(r.n), 5) - max(case when r.grid_volt_v_max <= 100 then 0
                                                         else greatest(r.n - coalesce(r.grid_off_min, 0), 0) end), 0) as k
              from public.readings_5m r
             where r.plant_id = p_plant
               and r.ts >= p_from - p_from % 300 and r.ts < p_to
               and p_from < extract(epoch from now())::bigint - 7 * 86400 and p_to - p_from <= 90000
               and (r.grid_volt_v_max > 0 or r.grid_off_min > 0)   -- an undated 0 V does not vote
               and not exists (select 1 from voters v where v.ts - v.ts % 300 = r.ts)
             group by r.ts) f
      cross join lateral generate_series(0, f.n - 1) i
     where f.ts + i * 60 >= p_from and f.ts + i * 60 < p_to
  ),
  h5 as (
    select f.ts + i * 60 as ts, f.present, f.ts as at
      from (select h.ts, bool_or(h.gfac_max >= 40) as present
              from public.inverter_history_5m h
             where h.plant_id = p_plant
               and h.ts >= p_from - p_from % 300 and h.ts < p_to
               and p_from < extract(epoch from now())::bigint - 7 * 86400 and p_to - p_from <= 90000
               and h.gfac_max is not null
               and not (select yes from nogrid)
               and not exists (select 1 from voters v where v.ts - v.ts % 300 = h.ts)
               and not exists (select 1 from r5 where r5.ts - r5.ts % 300 = h.ts)
             group by h.ts) f
      cross join generate_series(0, 4) i
     where f.ts + i * 60 >= p_from and f.ts + i * 60 < p_to
       and not exists (select 1 from hist x where x.ts = f.ts + i * 60)
  )
  select o.ts, o.present, o.at, o.until from ours o where o.ts >= p_from
  union all
  select h.ts, h.present, h.at, h.until from hist h where not exists (select 1 from voters v where v.ts = h.ts)
                                                         and not exists (select 1 from r5 where r5.ts = h.ts)
  union all
  select r.ts, r.present, r.at, r.at + 600 from r5 r
  union all
  select h.ts, h.present, h.at, h.at + 600 from h5 h
$function$;

CREATE OR REPLACE FUNCTION private.outage_start(p_plant bigint, p_seen bigint, p_after bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  -- One outage's start (SOLAR-816), for the Live tile (plants.now_build), the alert and email
  -- (email_plant_apply) and the bell (grid_notice_data). p_seen: a minute the grid was seen Off.
  -- since: the first Off minute after the last On, at or before p_seen; from: that last On, when it
  -- is over 3 min before since (the minutes between are not known: "went off between"). Null when
  -- no grid minute is known. The last On is looked for from p_after (now_build's last On), else the
  -- plant's last On before p_seen (plants.now), at most a day back; with none there, a day further
  -- back each time (grid_minutes reads old 5-minute rows a day at a time), until a day with no minute.
  hint bigint := coalesce(nullif(p_after, 0), (select n.grid_on_at from plants.now n
                                                 where n.plant = p_plant and n.grid_on_at between 1 and p_seen));
  lo bigint := greatest(coalesce(hint, 0), p_seen - 86400);   -- at most a day a read
  hi bigint := p_seen + 1;
  on_ts bigint; off_ts bigint; k bigint; any_k boolean := false;
begin
  loop
    select max(g.ts) filter (where g.present), count(*) into on_ts, k
      from private.grid_minutes(p_plant, lo, hi) g;
    any_k := any_k or k > 0;
    exit when on_ts is not null or k = 0;
    hi := lo; lo := lo - 86400;
  end loop;
  if not any_k then return null; end if;
  -- the first Off after it, a day a read too: grid_minutes reads old 5-minute rows only for a
  -- window of about a day (raw minutes are kept 8 days, SOLAR-790 step 4)
  lo := coalesce(on_ts + 1, hi);
  while off_ts is null and lo <= p_seen loop
    select min(g.ts) into off_ts
      from private.grid_minutes(p_plant, lo, least(lo + 86400, p_seen + 1)) g where not g.present;
    lo := lo + 86400;
  end loop;
  return jsonb_build_object('since', coalesce(off_ts, p_seen))
      || case when on_ts is not null and coalesce(off_ts, p_seen) - on_ts > 180
              then jsonb_build_object('from', on_ts) else '{}'::jsonb end;
end
$function$;

CREATE OR REPLACE FUNCTION public.email_hot_days(p_plant bigint)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- raw minutes are kept 8 days (SOLAR-790 step 4): older days count from their 5-minute rows'
  -- hottest minute
  select count(distinct (timezone(public.plant_tz(p_plant), to_timestamp(h.ts)))::date)::int
    from (select r.ts from public.readings r
           where r.plant_id = p_plant and r.ts >= extract(epoch from now())::bigint - 30 * 86400
             and plants.batt_temp_word(r.batt_temp_c) = 'hot'
          union all
          select f.ts from public.readings_5m f
           where f.plant_id = p_plant and f.ts >= extract(epoch from now())::bigint - 30 * 86400
             and plants.batt_temp_word(f.batt_temp_c_max) = 'hot') h
$function$;

CREATE OR REPLACE FUNCTION public.q_by_hour(p_plant bigint, p_days integer DEFAULT 14)
 RETURNS TABLE(hour integer, pv_w numeric, load_w numeric, baseline_load_w numeric, grid_w numeric, soc numeric, samples bigint, surplus_w numeric, spare_w numeric, solar_w numeric, batt_load_w numeric, grid_load_w numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with pz as (select public.plant_tz(p_plant) as tz),
  -- minutes are kept 8 days (SOLAR-790 step 4): at most the last 7 (the app asks 7)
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
  select jsonb_build_object('days', least(p_days, 7),   -- q_by_hour reads at most 7 (SOLAR-790 step 4)
    'hours', coalesce((select jsonb_agg(to_jsonb(h) order by h.hour)
                         from public.q_by_hour(public.my_plant(p_plant), p_days) h), '[]'::jsonb))
$function$;

CREATE OR REPLACE FUNCTION public.api_overview(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_plant bigint := public.my_plant(p_plant);
  c record;
  pu record;
begin
  select * into c from public.plant_cfg(v_plant);
  select u.plant_id as id, u.plant_name as name into pu from plants.user_plants u
   where u.plant_id = v_plant and u.user_id = auth.uid() limit 1;
  -- live watts, charge and every state word are the plant's answer (plants.now: SOLAR-705, the
  -- live sample SOLAR-716); the inverter list is Equipment's own (api_inverters)
  return jsonb_build_object(
    'generatedAt', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    -- the poller's last minute for this plant, as api_health answers it
    -- (past the 8 days of minutes, the newest 5-minute row's: SOLAR-790 step 4)
    'lastTs', greatest((select max(ts) from public.agg_minute where plant_id = v_plant),
                       (select max(ts) from public.agg_5m where plant_id = v_plant)),
    'plant', jsonb_build_object('id', pu.id, 'name', coalesce(pu.name, 'My plant')),
    'config', jsonb_build_object(
      'battCapacity', c.battery_kwh, 'reserve', c.battery_reserve_pct,
      'currency', c.currency, 'timezone', plants.tz(v_plant), 'tariffImport', c.tariff_import, 'tariffExport', c.tariff_export,
      'systemKwp', c.system_kwp, 'panelTilt', c.panel_tilt, 'panelAzimuth', c.panel_azimuth,
      'geometrySource', c.geometry_source,
      'batteryBanks', c.battery_banks, 'hasBattery', c.has_battery, 'hasGrid', c.has_grid, 'featuresSource', c.features_source,
      'battPositiveMeans', c.batt_positive_means, 'battSignSource', c.batt_sign_source,
      'forecastAvailable', v_plant = public.calibration_plant()),
    -- History's progress (SOLAR-686 H16)
    'sync', history.progress(v_plant),
    'state', (select n.answer from plants.now n where n.plant = v_plant));
end $function$;

CREATE OR REPLACE FUNCTION public.api_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with s as (
    -- one plant's: past the 8 days of minutes, the newest 5-minute row's (SOLAR-790 step 4); all
    -- plants' (stale or not) needs only the minutes
    select greatest((select max(ts) from public.agg_minute where p_plant is null or plant_id = public.my_plant(p_plant)),
                    (select max(ts) from public.agg_5m where p_plant is not null and plant_id = public.my_plant(p_plant))) as last_ts
  ),
  a as (
    select s.last_ts,
           s.last_ts is null
           or (extract(epoch from now())::bigint - s.last_ts) > 900 as stale
      from s
  )
  select case when p_plant is null
    then jsonb_build_object('stale', a.stale)
    else jsonb_build_object(
      'lastTs', a.last_ts,
      'ageSeconds', case when a.last_ts is null then null
                         else extract(epoch from now())::bigint - a.last_ts end,
      'stale', a.stale,
      'expectedIntervalSeconds', 60,
      'scope', 'plant')
  end
  from a
$function$;

CREATE OR REPLACE FUNCTION plants.inverter_counters(p_plant bigint, p_from bigint)
 RETURNS TABLE(chg double precision, dischg double precision, life double precision[])
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
#variable_conflict use_column
begin
  -- SOLAR-742: plpgsql with one generic plan, so a run of builds plans it once (as a SQL function
  -- its three lookups were planned over the 39 day tables at every call, ~25 ms a build)
  return query
  -- SOLAR-789: the inverters' own kWh counters, summed per inverter, never netted across them
  -- (parallel inverters can charge and discharge at once; a sum of plant minutes nets that away).
  --   chg, dischg  today's battery in and out: each inverter's newest row since p_from (the plant's
  --                midnight), as the brand's day rows sum them, so today matches the finished days;
  --                null unless every inverter has a row today (a partial sum is worse than the minutes')
  --   life         lifetime pv, load, imp, exp, chg, dischg: each inverter's newest row however old,
  --                grid x the CT scale (q_grid_feed_scale); null unless every inverter has one
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select t.c, t.d, coalesce(l.pv, o.pv, f.pv) as pv, coalesce(l.ld, o.ld, f.ld) as ld, coalesce(l.imp, o.imp, f.imp) as imp,
           coalesce(l.ex, o.ex, f.ex) as ex, coalesce(l.lc, o.lc, f.lc) as lc, coalesce(l.lx, o.lx, f.lx) as lx
      from inv
      left join lateral (
        select r.batt_chg_today_kwh as c, r.batt_dischg_today_kwh as d from public.readings r
         where r.sn = inv.sn and r.plant_id = p_plant and r.ts >= p_from
           and r.batt_chg_today_kwh is not null and r.batt_dischg_today_kwh is not null
         order by r.ts desc limit 1) t on true
      -- the newest row: today's (the usual case opens today's rows only), else however old, asked
      -- only when today has none
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings r
         where r.sn = inv.sn and r.plant_id = p_plant and r.pv_total_kwh is not null and r.ts >= p_from
         order by r.ts desc limit 1) l on true
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings r
         where l.pv is null and r.sn = inv.sn and r.plant_id = p_plant and r.pv_total_kwh is not null and r.ts < p_from
         order by r.ts desc limit 1) o on true
      -- past the 8 days of minutes, its newest 5-minute row with a counter (SOLAR-790 step 4)
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings_5m r
         where l.pv is null and o.pv is null and r.plant_id = p_plant and r.sn = inv.sn and r.pv_total_kwh is not null
         order by r.ts desc limit 1) f on true
  ),
  -- each figure only when every inverter has it: a partial sum is worse than the brand's rows
  s as (
    select count(*) as n,
           case when count(x.c) = count(*) then sum(x.c) end as c, case when count(x.d) = count(*) then sum(x.d) end as d,
           case when count(x.pv) = count(*) then sum(x.pv) end as pv, case when count(x.ld) = count(*) then sum(x.ld) end as ld,
           case when count(x.imp) = count(*) then sum(x.imp) end as imp, case when count(x.ex) = count(*) then sum(x.ex) end as ex,
           case when count(x.lc) = count(*) then sum(x.lc) end as lc, case when count(x.lx) = count(*) then sum(x.lx) end as lx
      from x)
  select s.c, s.d,
         case when s.n > 0 and s.pv is not null then
           array[s.pv, s.ld, s.imp * coalesce(g.k, 1), s.ex * coalesce(g.k, 1), s.lc, s.lx] end
    from s
    -- grid x the CT scale (the one rule, q_grid_feed_scale), asked only when there is a lifetime grid to scale
    left join lateral (select public.q_grid_feed_scale(p_plant) as k where s.imp is not null or s.ex is not null) g on true;
end
$function$;

CREATE OR REPLACE FUNCTION public.q_grid_feed_scale(p_plant bigint)
 RETURNS double precision
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
begin
  -- SOLAR-742: plpgsql with one generic plan, so a run of builds plans it once: a SQL function's
  -- queries are planned at every call (Postgres 17), ~45 ms over the 39 day tables for 2 ms of work.
  -- The day tables are cut at run time (the bounds are parameters and now())
  return (
  -- the plant's inverters from its inverter list, each by its newest reading, however old (the last
  -- 2 days first, so the usual call opens 2 days of rows): a slave quiet for days still counts.
  -- Scale = inverters read / those with a grid counter. Null (the totals step waits) while a listed
  -- inverter has not read and the plant is new (no reading over 2 days old): on a fresh link the CT
  -- inverter often reads first, and x1 would bank a parallel plant's grid at half. Past 2 days an
  -- inverter that never reads (gone) no longer holds the totals up
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select coalesce(
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
                 and r.ts > extract(epoch from now())::bigint - 2 * 86400 order by r.ts desc limit 1),
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1),
             -- past the 8 days of minutes, its newest 5-minute row with a counter (SOLAR-790 step 4)
             (select r.grid_import_total_kwh from public.readings_5m r
               where r.plant_id = p_plant and r.sn = inv.sn and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1)) as imp
      from inv
  ),
  n as (select count(*) as inv, count(x.imp) filter (where x.imp > 0) as ct, count(x.imp) as seen from x)
  -- SOLAR-742: the new-plant test only where it decides (an inverter unread and a CT seen), and as
  -- the plant's newest reading over 2 days old through its (plant_id, ts) index: as an exists, the
  -- function's generic plan read every old partition whole for a plant with none (~1.3 s a build,
  -- 40% of the minute builds over 3.5 s)
  select case when inv <= 1 then 1
              when seen < inv and ct > 0
                   and (select r.ts from public.readings r where r.plant_id = p_plant
                         and r.ts < extract(epoch from now())::bigint - 2 * 86400
                         order by r.plant_id, r.ts desc limit 1) is null
                   -- a plant back after 8+ silent days has its old readings as 5-minute rows only
                   and not exists (select 1 from public.readings_5m f where f.plant_id = p_plant) then null
              when ct > 0 then seen::double precision / ct
              when seen < inv then null   -- the unread one may hold the CT
              else 1 end
    from n);
end
$function$;

drop function public.q_missing_minutes_day(bigint, date);
