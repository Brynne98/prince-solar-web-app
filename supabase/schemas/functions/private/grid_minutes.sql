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
       and r.ts >= p_from and r.ts < p_to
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
  hist as (
    select (h.ts / 60) * 60 as ts, bool_or(h.grid_fac_hz >= 40) as present
      from public.inverter_history h
     where h.plant_id = p_plant
       and h.ts >= p_from and h.ts < p_to
       and h.grid_fac_hz is not null
       -- an owner who said "no grid": the brand's frequency is the inverter's own (G3)
       and not coalesce((select c.features_source = 'user' and c.has_grid = false
                           from plants.settings c where c.plant_id = p_plant), false)
     group by 1
  )
  select o.ts, o.present, o.at from ours o
  union all
  select h.ts, h.present, h.ts from hist h where not exists (select 1 from voters v where v.ts = h.ts)
$function$;
