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
    -- an impossible upload time (device_ts null) is no date: it neither dates a vote nor wins
    -- "newest" over a real one (text max picked '2026-02-30' over '2026-02-28')
    select r.ts, r.grid_volt_v, case when private.device_ts(r.device_time) is not null then r.device_time end as device_time
      from public.readings r
     where r.plant_id = p_plant
       and r.ts >= p_from - 900 and r.ts < p_to   -- 15 min before (the longest hold): where a held sample stops (hist)
       and r.grid_volt_v is not null
       and (r.grid_volt_v <> 0 or private.device_ts(r.device_time) is not null)
  ),
  newest as (
    select v.ts, max(v.device_time) as dt,
           extract(epoch from (private.device_ts(max(v.device_time)) at time zone plants.tz(p_plant)))::bigint as at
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
