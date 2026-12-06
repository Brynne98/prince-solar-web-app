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
