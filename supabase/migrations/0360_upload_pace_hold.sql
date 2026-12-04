-- SOLAR-785, Brynne's design point: loggers upload every 1, 2, 5, 10 minutes or other, so no fixed
-- ~6 min hold. One shared rule for every reader that turns rows into time: a row holds to the next
-- row, at most its inverter's hold, the 95th percentile of its gaps over the last 6 h (gaps of 30 s
-- to 1 h; a longer one is an outage), times 1.25, kept to 120-900 s; 360 s (toMinutes' HOLD_S) with
-- under 5 gaps. Not the stored upload_s (the smaller of the last two gaps: too short on a jittery
-- logger).
--   private.upload_hold(p_plant, p_to, p_source 'live' | 'history') (new): the rule. 'live': gaps
--     between fresh uploads (readings' device times); 'history': gaps between brand history samples.
--   public.api_string_health, public.api_inverters: strings held by it ('live').
--   private.grid_minutes: history samples held by it ('history').
--   public.batt_sign_detect: the half hour needs 3 real rows with no gap over the hold ('live')
--     (was 6 rows and 10 min, which a 10-minute logger can't meet).
-- The history import's toMinutes takes the same rule (usualHold, invhistory.ts).
-- Read time only; no stored row changes. Going back: the earlier bodies in 0352, 0353, 0355, 0357.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION private.upload_hold(p_plant bigint, p_to bigint, p_source text DEFAULT 'live'::text)
 RETURNS TABLE(sn text, hold_s integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- How long a row of each inverter holds, for every reader that turns rows into time (SOLAR-785):
  -- loggers upload every 1, 2, 5, 10 minutes or other, and some jitter (a 1-minute logger with a
  -- 6-minute gap now and then, or one switching between ~1 and ~2 minutes). The 95th percentile of
  -- its gaps in the 6 h before p_to (gaps of 30 s to 1 h; a longer one is an outage, not the pace),
  -- times 1.25 for a late one, kept to 120-900 s (a 30-s logger still fills its own minute; no hold
  -- reaches past the readers' 15-minute look back). 360 s (toMinutes' HOLD_S) with under 5 gaps.
  -- p_source: 'live', the gaps between fresh uploads (the readings' device times), for rows the
  -- poller writes; 'history', the gaps between the brand's history samples. A row then holds to the
  -- next one, at most this long, so a real outage gap is not filled.
  with g as (
    select x.sn, x.t - lag(x.t) over (partition by x.sn order by x.t) as gap
      from (select distinct r.sn, extract(epoch from r.device_time::timestamp)::bigint as t
              from public.readings r
             where p_source = 'live'
               and r.plant_id = p_plant and r.ts >= p_to - 21600 and r.ts < p_to
               and r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$') x
    union all
    select h.sn, h.ts - lag(h.ts) over (partition by h.sn order by h.ts)
      from public.inverter_history h
     where p_source = 'history'
       and h.plant_id = p_plant and h.ts >= p_to - 21600 and h.ts < p_to
  ),
  m as (
    select g.sn, least(greatest(round(1.25 * percentile_cont(0.95) within group (order by g.gap)), 120), 900)::integer as hold_s
      from g where g.gap between 30 and 3600 group by g.sn having count(*) >= 5
  )
  select s.sn, coalesce((select m.hold_s from m where m.sn = s.sn), 360)
    from (select i.sn from plants.inverter_info i where i.plant_id = p_plant union select m.sn from m) s
$function$;

CREATE OR REPLACE FUNCTION public.api_string_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  z as (select public.plant_tz((select id from pl)) as tz),
  t as (
    select public.day_start_epoch_tz(public.today_tz((select tz from z)), (select tz from z)) as t0,
           extract(epoch from now())::bigint as nw
  ),
  w as (select greatest((select nw from t) - (select t0 from t), 60) as len),
  hold as materialized (select h.sn, h.hold_s from private.upload_hold((select id from pl), (select nw from t), 'live') h),
  days as (
    select g as k, public.day_start_epoch_tz(public.today_tz((select tz from z)) - g, (select tz from z)) as d0
      from generate_series(0, 14) g
  ),
  used as (
    select st.sn, st.no
      from public.strings st
     where st.plant_id = (select id from pl)
       and st.ts >= (select d0 from days where k = 14)
       and st.power_w >= 50
     group by st.sn, st.no
  ),
  s as (
    select d.k, x.sn, x.no, x.kwh
      from days d
      cross join lateral (
        -- a row holds until the next one, at most its inverter's usual upload gap (upload_hold):
        -- a logger uploading every 5 or 10 minutes leaves a row that often, so a row is not a minute (SOLAR-785)
        select y.sn, y.no, sum(greatest(y.power_w, 0) * y.held) / 3600000.0 as kwh
          from (select st.sn, st.no, st.power_w,
                       least(coalesce(lead(st.ts) over (partition by st.sn, st.no order by st.ts), d.d0 + (select len from w)) - st.ts,
                             coalesce((select h.hold_s from hold h where h.sn = st.sn), 360)) as held
                  from public.strings st
                 where st.plant_id = (select id from pl)
                   and st.ts >= d.d0 and st.ts < d.d0 + (select len from w)) y
         group by y.sn, y.no
      ) x
      join used u on u.sn = x.sn and u.no = x.no
  ),
  tot as (
    select k, sn, kwh,
           sum(kwh) over (partition by k, sn) as inv_kwh,
           sum(kwh) over (partition by k) as plant_kwh,
           no
      from s
  ),
  shares as (
    select k, sn, no, kwh, plant_kwh,
           case when inv_kwh > 0 then kwh / inv_kwh end as inv_share,
           case when plant_kwh > 0 then kwh / plant_kwh end as plant_share
      from tot
  ),
  usual as (
    select sn, no, avg(inv_share) as inv_share, avg(plant_share) as plant_share
      from shares
     where k between 1 and 14 and plant_kwh > 1
     group by sn, no
  ),
  hist as (
    select count(distinct k) as n from shares where k between 1 and 14 and plant_kwh > 1
  ),
  batt as (
    select r.sn, max(r.batt_soc) >= 98 as full
      from public.readings r
     where r.plant_id = (select id from pl) and r.ts >= (select t0 from t)
     group by r.sn
  ),
  last as (
    select st.sn, max(st.ts) as ts
      from public.strings st
     where st.plant_id = (select id from pl) and st.ts >= (select t0 from t)
     group by st.sn
  ),
  inv as (
    select u.sn,
           jsonb_agg(jsonb_build_object(
             'no', u.no,
             'todayKwh', round(coalesce(td.kwh, 0)::numeric, 2),
             'todayInvShare', round(td.inv_share::numeric, 4),
             'todayPlantShare', round(td.plant_share::numeric, 4),
             'usualInvShare', round(us.inv_share::numeric, 4),
             'usualPlantShare', round(us.plant_share::numeric, 4)) order by u.no) as strings
      from used u
      left join shares td on td.k = 0 and td.sn = u.sn and td.no = u.no
      left join usual us on us.sn = u.sn and us.no = u.no
     group by u.sn
  )
  select jsonb_build_object(
    'historyDays', (select n from hist),
    'todayKwh', round(coalesce((select max(plant_kwh) from shares where k = 0), 0)::numeric, 2),
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', i.sn,
        'battFull', coalesce(b.full, false),
        'lastTs', l.ts,
        'strings', i.strings) order by i.sn)
      from inv i left join batt b on b.sn = i.sn left join last l on l.sn = i.sn), '[]'::jsonb))
$function$;

CREATE OR REPLACE FUNCTION public.api_inverters(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
-- Equipment's inverter list (SOLAR-716): each inverter's newest row with its strings. Only the
-- Equipment tab shows it, so the overview no longer sends it every minute.
declare
  v_plant bigint := public.my_plant(p_plant);
  -- a variable, not now() in the query, so the planner cuts to the last 2 days
  v_floor bigint := extract(epoch from now())::bigint - 2 * 86400;
  v_ts    bigint;
  v_lo    bigint;  -- start of v_ts's local day: day counters count from here
  v_from  bigint;  -- the inverter list's window: the 2-day floor, or v_ts's day if older
  v_glo   bigint;  -- start of the plant's local today: a counter from before it is not today's (D1)
  v_out   jsonb;
begin
  select max(ts) into v_ts from public.readings where plant_id = v_plant and ts > v_floor;
  if v_ts is null then
    -- nothing in 2 days (outage, or a plant that stopped): look further back
    select max(ts) into v_ts from public.readings where plant_id = v_plant;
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
      cross join lateral (select rd.* from public.readings rd
                           where rd.sn = i.sn and rd.plant_id = v_plant and rd.ts >= v_from and rd.ts <= v_ts
                           order by rd.ts desc limit 1) x
     where i.plant_id = v_plant
  ),
  hold as materialized (select h.sn, h.hold_s from private.upload_hold(v_plant, v_ts + 1, 'live') h),   -- once, not per inverter
  st as (
    select s.sn, jsonb_agg(jsonb_build_object('id', null, 'no', s.no, 'power', s.power_w, 'voltage', s.volt_v, 'current', s.current_a,
             'today', case when r.is_today and s.ts >= v_glo then s.today_kwh end) order by s.no) as strings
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
  inv as (
    select r.sn,
           jsonb_build_object(
             'sn', r.sn, 'alias', coalesce(m.alias, r.sn), 'model', m.model, 'status', r.status, 'gsn', m.gsn,
             'soft', m.soft_ver, 'hmi', m.hmi_ver, 'commType', m.comm_type,
             -- when the inverter took this reading, epoch seconds; a 5-minute logger can be minutes behind (0075)
             -- guarded: one malformed device_time must not take the whole snapshot down with a cast error
             'readAt', case when r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                         then extract(epoch from (r.device_time::timestamp at time zone public.plant_tz(v_plant)))::bigint end,
             'pv', jsonb_build_object('power', round(r.pv_w), 'today', case when r.is_today then r.pv_today_kwh end, 'total', r.pv_total_kwh, 'strings', coalesce(st.strings, '[]'::jsonb),
                     -- inputs the inverter reports, wired or not (0061); the page shows the rest as unused
                     'stringSlots', m.string_slots),
             'battery', jsonb_build_object(
               'power', round(abs(r.batt_w)), 'signedPower', round(r.batt_w),
               'soc', r.batt_soc, 'voltage', r.batt_voltage_v, 'current', r.batt_current_a, 'temperature', r.batt_temp_c,
               'capacity', m.capacity_ah, 'numberOfBatteries', m.number_of_batteries,
               'todayCharged', case when r.is_today then r.batt_chg_today_kwh end,
               'todayDischarged', case when r.is_today then r.batt_dischg_today_kwh end,
               'totalCharged', r.batt_chg_total_kwh, 'totalDischarged', r.batt_dischg_total_kwh,
               -- second bank (the API's *2 fields), only when the firmware reports one (0042)
               'bank2', case when r.batt2_soc is not null then jsonb_build_object(
                 'soc', r.batt2_soc, 'voltage', r.batt2_voltage_v, 'current', r.batt2_current_a,
                 'power', r.batt2_power_w, 'temperature', r.batt2_temp_c) end),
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
      from r left join plants.meta_info m on m.sn = r.sn left join st on st.sn = r.sn
  )
  select coalesce(jsonb_agg(snap order by ord, sn), '[]'::jsonb) into v_out from inv;
  return v_out;
end $function$;

CREATE OR REPLACE FUNCTION private.grid_minutes(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, present boolean, at bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- G1/G2 (SOLAR-705), per minute: only the rows with the newest device time vote; L1 over 100 V
  -- is On, a dated 0 V or a low voltage is Off, an undated 0 V does not vote, and a minute whose
  -- newest vote is over 10 min old says nothing. A minute with no stored voltage takes the
  -- brand's history: 40 Hz or more is On.
  with voters as (
    select r.ts, r.grid_volt_v, r.device_time
      from public.readings r
     where r.plant_id = p_plant
       and r.ts >= p_from - 900 and r.ts < p_to   -- 15 min before (the longest hold): where a held sample stops (hist)
       and r.grid_volt_v is not null
       and (r.grid_volt_v <> 0 or r.device_time is not null)
  ),
  newest as (
    select v.ts, max(v.device_time) as dt,
           case when max(v.device_time) ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                then extract(epoch from (max(v.device_time)::timestamp at time zone plants.tz(p_plant)))::bigint end as at
      from voters v group by v.ts
  ),
  ours as (
    select v.ts, bool_or(public.grid_live(v.grid_volt_v)) as present, coalesce(min(n.at), v.ts) as at
      from voters v join newest n on n.ts = v.ts
     where v.device_time is not distinct from n.dt
       and (n.at is null or n.at >= v.ts - 600)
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
  -- how long each inverter's sample holds: the one shared rule (upload_hold)
  -- (materialized: read only when there are samples, and once)
  hh as materialized (select u.sn, u.hold_s::bigint as hold from private.upload_hold(p_plant, p_to, 'history') u),
  hist as (
    -- a history sample holds each minute up to the next sample of its inverter, as toMinutes
    -- does (minute m takes the newest sample at or before m*60+59, under the hold older): samples
    -- come every 1, 5, 10 minutes or other, so one minute per sample counted a fraction of an
    -- outage and broke the band between samples (SOLAR-783). At most the inverter's hold
    -- (hh, upload_hold): a longer gap is an outage of the feed and stays empty. It stops at the next minute our
    -- own reading votes: that is newer evidence. And only past minutes, besides the sample's own:
    -- a minute read now must not be taken before its reading lands. A minute any inverter has
    -- 40 Hz or more for is On.
    select m.ts, bool_or(s.present) as present,
           coalesce(max(s.ts) filter (where s.present), max(s.ts)) as at   -- the evidence that decided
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
  -- past 31 days the minutes are rolled up (SOLAR-783): a 5-minute slot with no minutes left takes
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
               and p_from < extract(epoch from now())::bigint - 30 * 86400 and p_to - p_from <= 90000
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
               and p_from < extract(epoch from now())::bigint - 30 * 86400 and p_to - p_from <= 90000
               and h.gfac_max is not null
               and not (select yes from nogrid)
               and not exists (select 1 from voters v where v.ts - v.ts % 300 = h.ts)
               and not exists (select 1 from r5 where r5.ts - r5.ts % 300 = h.ts)
             group by h.ts) f
      cross join generate_series(0, 4) i
     where f.ts + i * 60 >= p_from and f.ts + i * 60 < p_to
       and not exists (select 1 from hist x where x.ts = f.ts + i * 60)
  )
  select o.ts, o.present, o.at from ours o where o.ts >= p_from
  union all
  select h.ts, h.present, h.at from hist h where not exists (select 1 from voters v where v.ts = h.ts)
                                            and not exists (select 1 from r5 where r5.ts = h.ts)
  union all
  select r.ts, r.present, r.at from r5 r
  union all
  select h.ts, h.present, h.at from h5 h
$function$;

CREATE OR REPLACE FUNCTION public.batt_sign_detect(p_plant bigint, p_default text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  cur      record;
  votes_c  int;
  votes_d  int;
  detected text;
  used     text;
  since    bigint;
  n_read   int := 0;
  n_agg    int := 0;
  n_r5     int := 0;
  n_a5     int := 0;
begin
  -- the nightly rollup is working: decide on a later poll (SOLAR-651). First, before
  -- the vote reads readings, so this never waits for the key holding a table lock.
  if not pg_try_advisory_xact_lock_shared(8, 651) then
    return jsonb_build_object('plant', p_plant, 'skipped', 'rollup busy');
  end if;
  select batt_positive_means, batt_sign_source, batt_sign_updated_at into cur
    from public.plant_config where plant_id = p_plant;
  if cur.batt_sign_source = 'user' then
    return jsonb_build_object('plant', p_plant, 'skipped', 'user override');
  end if;

  -- Half an hour apart, same inverter, real (not carried) rows, battery working
  -- hard enough that SoC must move a whole percent, and power keeping one sign
  -- for the whole window. (A 26 kWh pack at 900 W moves ~0.6 %/10 min, which an
  -- integer SoC cannot show; 30 min is the shortest window that always can.)
  -- By time, not by row: a 5-minute uploader has a real row every ~5 min, so the row 30 back
  -- was ~150 min back and never voted (SOLAR-786). The earlier row: the newest 28-35 min back;
  -- the power's sign must not change from that row on (k counts each inverter's sign changes),
  -- and the span needs 3 real rows with no gap over the inverter's hold (upload_hold; loggers
  -- upload every 1, 2, 5, 10 minutes or other), so samples with an unseen stretch between them
  -- don't vote.
  with r0 as (
    select sn, ts, batt_soc, batt_power_w,
           sign(batt_power_w) is distinct from lag(sign(batt_power_w)) over (partition by sn order by ts) as ch,
           ts - lag(ts) over (partition by sn order by ts) as gap
      from public.readings
     where plant_id = p_plant
       and ts > extract(epoch from now())::bigint - 86400
       and not carried
       and batt_soc between 1 and 100
       and batt_power_w is not null
  ),
  pace as (select u.sn, u.hold_s as hold from private.upload_hold(p_plant, extract(epoch from now())::bigint, 'live') u),
  r1 as (
    select sn, ts, batt_soc, batt_power_w, gap,
           count(*) filter (where ch) over (partition by sn order by ts rows unbounded preceding) as k
      from r0
  ),
  r as (
    select sn, ts, batt_soc, batt_power_w, k,
           last_value(batt_soc) over b as soc0,
           last_value(ts)       over b as ts0,
           last_value(k)        over b as k0,
           count(*)             over w as n_span,
           max(gap)             over w as max_gap
      from r1
    window b as (partition by sn order by ts range between 2100 preceding and 1700 preceding),
           w as (partition by sn order by ts range between 2100 preceding and current row)
  ),
  v as (
    select case when batt_power_w > 0 and batt_soc > soc0 then 'charging'
                when batt_power_w < 0 and batt_soc < soc0 then 'charging'
                when batt_power_w > 0 and batt_soc < soc0 then 'discharging'
                when batt_power_w < 0 and batt_soc > soc0 then 'discharging' end as vote
      from r
     where ts0 is not null and ts - ts0 between 1700 and 2100
       and abs(batt_power_w) >= 200 and k = k0 and n_span >= 3
       and max_gap <= coalesce((select p.hold from pace p where p.sn = r.sn), 360)
       and abs(batt_soc - soc0) >= 1
  )
  select count(*) filter (where vote = 'charging'), count(*) filter (where vote = 'discharging')
    into votes_c, votes_d from v where vote is not null;

  if votes_c + votes_d < 6 then
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false);
  end if;
  if votes_c >= 9 * votes_d then detected := 'charging';
  elsif votes_d >= 9 * votes_c then detected := 'discharging';
  else
    return jsonb_build_object('plant', p_plant, 'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d), 'decided', false, 'reason', 'split');
  end if;

  -- What the poller has been assuming for rows since the last decision.
  used := coalesce(cur.batt_positive_means, p_default);
  since := coalesce(extract(epoch from cur.batt_sign_updated_at)::bigint, 0);

  if detected is distinct from used then
    update public.readings set batt_w = -batt_w
     where plant_id = p_plant and ts >= since and batt_w is not null;
    get diagnostics n_read = row_count;
    -- raw days the rollup already started hold 5-minute rows of the old sign: redo this plant
    update private.rollup_progress
       set redo = array(select distinct unnest(redo || p_plant))
     where parent = 'readings' and next_ts > lo and since < hi;
    update public.agg_minute set batt_w = -batt_w
     where plant_id = p_plant and ts >= since and source in ('poller', 'poller_partial') and batt_w is not null;
    get diagnostics n_agg = row_count;
    -- minutes of the brand's battery reading (P-bat), banked from history in the sign then stored
    -- (SOLAR-787), whenever they were banked: the import of a new plant runs before any decision
    update public.agg_minute set batt_w = -batt_w
     where plant_id = p_plant and source = 'invhistory' and batt_calc = false and batt_w is not null;
    -- days already rolled up, raw rows gone, hold the old sign too (SOLAR-786): their 5-minute
    -- rows turn round. Only a slot with no raw row left: a day still raw is redone above.
    update public.readings_5m f
       set batt_w_avg = -f.batt_w_avg, batt_w_min = -f.batt_w_max, batt_w_max = -f.batt_w_min,
           batt_pos_w_avg = f.batt_neg_w_avg, batt_neg_w_avg = f.batt_pos_w_avg
     where f.plant_id = p_plant and f.ts >= since
       and not exists (select 1 from public.readings x
                        where x.plant_id = p_plant and x.sn = f.sn and x.ts >= f.ts and x.ts < f.ts + 300);
    get diagnostics n_r5 = row_count;
    -- the plant's 5-minute rows with no minutes left, only those known to hold none of the brand's
    -- refill minutes (theirs come from the balance, not the poller): n_refill 0, or unknown with
    -- every minute the poller's
    update public.agg_5m f
       set batt_w_avg = -f.batt_w_avg, batt_w_min = -f.batt_w_max, batt_w_max = -f.batt_w_min,
           batt_pos_w_avg = f.batt_neg_w_avg, batt_neg_w_avg = f.batt_pos_w_avg
     where f.plant_id = p_plant and f.ts >= since and (f.n_refill = 0 or (f.n_refill is null and f.n_poller = f.n))
       and not exists (select 1 from public.agg_minute x
                        where x.plant_id = p_plant and x.ts >= f.ts and x.ts < f.ts + 300);
    get diagnostics n_a5 = row_count;
  end if;

  update public.plant_config
     set batt_positive_means = detected, batt_sign_source = 'detected', batt_sign_updated_at = now()
   where plant_id = p_plant;

  return jsonb_build_object('plant', p_plant, 'detected', detected, 'was', used,
                            'votes', jsonb_build_object('charging', votes_c, 'discharging', votes_d),
                            'flipped', jsonb_build_object('readings', n_read, 'agg', n_agg, 'readings_5m', n_r5, 'agg_5m', n_a5),
                            'decided', true);
end $function$;

commit;
