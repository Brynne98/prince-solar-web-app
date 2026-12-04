-- SOLAR-783: a brand-history sample is not a minute. private.grid_minutes made one minute per
-- history sample, and samples come every ~5 min: a day filled from history counted a fifth of an
-- outage ("Off 4 h 41 min" on a day off from start to end), and slots with no sample broke the red
-- band. Every grid reader goes through it: the Grid screen and card (api_grid_today), outage history
-- (grid_off_update), the outage start (grid_off_began, grid_off_start), the now build's Off count
-- (off-grid after 24 h) and the alert step.
--   private.grid_minutes: a sample holds each minute up to its inverter's next sample, as
--     toMinutes does (HOLD_S 360), and stops at the next minute our own reading votes and at
--     minutes not yet past. Live-read minutes are as before. Past 31 days the minutes are rolled
--     up: for a window of about a day, a 5-minute slot with no minutes left takes readings_5m
--     (On for the most On minutes any of its inverters had, the rest Off), else
--     inverter_history_5m (the slot On at 40 Hz or more).
--   public.api_grid_today: the voltage line takes readings_5m past 31 days too.
-- Read time only; no stored row changes (grid_off rows already written stay as they are). Going
-- back: grid_minutes in 0292, api_grid_today in 0283.

begin;
set local lock_timeout = '5s';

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
       and r.ts >= p_from - 360 and r.ts < p_to   -- 6 min before: where a held sample stops (hist)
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
  hist as (
    -- a history sample holds each minute up to the next sample of its inverter, as toMinutes
    -- does (HOLD_S 360: minute m takes the newest sample at or before m*60+59, under 360 s older):
    -- samples come every ~5 min, so one minute per sample counted a fifth of an outage and broke
    -- the band between samples (SOLAR-783). It stops at the next minute our own reading votes:
    -- that is newer evidence. And only past minutes, besides the sample's own: a minute read now
    -- must not be taken before its reading lands. A minute any inverter has 40 Hz or more for is On.
    select m.ts, bool_or(s.present) as present,
           coalesce(max(s.ts) filter (where s.present), max(s.ts)) as at   -- the evidence that decided
      from (select e.ts, e.present, lead(e.ts) over (partition by e.sn order by e.ts) as nx, e.nv
              from (select x.sn, x.ts, x.present,
                           -- the next minute with a vote of ours: newest first, so the frame only grows
                           min(x.m) filter (where x.sn is null) over (order by x.ts desc, x.sn nulls last
                                                                      rows between unbounded preceding and 1 preceding) as nv
                      from (select h.sn, h.ts, h.grid_fac_hz >= 40 as present, null::bigint as m
                              from public.inverter_history h
                             where h.plant_id = p_plant
                               and h.ts >= p_from - 360 and h.ts < p_to
                               and h.grid_fac_hz is not null
                               and not (select yes from nogrid)
                            union all
                            -- ours by its evidence's time: a reading taken after the sample
                            select null, o.at, null, o.ts from ours o) x) e
             where e.sn is not null) s
      cross join lateral generate_series((s.ts / 60) * 60,
                                         least(s.ts + 300, coalesce(s.nx - 60, s.ts + 300), coalesce(s.nv - 60, s.ts + 300),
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

CREATE OR REPLACE FUNCTION public.api_grid_today(p_plant bigint DEFAULT NULL::bigint, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select public.my_plant(p_plant) as id),
  z as (
    select p.id, plants.tz(p.id) as tz
      from p
  ),
  lo as (
    select z.id, extract(epoch from coalesce(p_date, (now() at time zone z.tz)::date)::timestamp at time zone z.tz)::bigint as t0,
           least(extract(epoch from (coalesce(p_date, (now() at time zone z.tz)::date) + 1)::timestamp at time zone z.tz)::bigint,
                 extract(epoch from now())::bigint + 60) as t1
      from z
  ),
  m as (
    select g.ts, g.present
      from lo, private.grid_minutes(lo.id, lo.t0, lo.t1) g
  ),
  v as (
    select ((r.ts - lo.t0) / 300)::int as b,
           avg(r.grid_volt_v) filter (where public.grid_live(r.grid_volt_v)) as volt
      from lo join public.readings r on r.plant_id = lo.id and r.ts >= lo.t0 and r.ts < lo.t1
     group by 1
    union all
    -- past 31 days the minutes are rolled up: the 5-minute rows' voltage (SOLAR-783). A slot with
    -- a dead minute has its average pulled down: its live top stands in
    select ((f.ts - lo.t0) / 300)::int,
           avg(case when public.grid_live(f.grid_volt_v_min) then f.grid_volt_v_avg else f.grid_volt_v_max end)
             filter (where public.grid_live(f.grid_volt_v_max))
      from lo join public.readings_5m f on f.plant_id = lo.id and f.ts >= lo.t0 and f.ts < lo.t1
     where lo.t0 < extract(epoch from now())::bigint - 30 * 86400
       and not exists (select 1 from public.readings r where r.plant_id = lo.id and r.ts >= f.ts and r.ts < f.ts + 300)
     group by 1
  ),
  o as (
    select ((m.ts - lo.t0) / 300)::int as b, bool_or(not m.present) as off
      from m, lo
     group by 1
  )
  select jsonb_build_object(
    'buckets', coalesce((
      select jsonb_agg(jsonb_build_object(
               'i', coalesce(v.b, o.b),
               'v', round(v.volt::numeric, 1),
               'off', coalesce(o.off, false))
             order by coalesce(v.b, o.b))
        from v full join o on o.b = v.b), '[]'::jsonb),
    'offMinutes', (select count(*) from m where not m.present),
    'asOf', extract(epoch from now())::bigint                                    -- 0167
  )
$function$;

commit;
