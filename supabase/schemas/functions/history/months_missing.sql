CREATE OR REPLACE FUNCTION history.months_missing(p_plant bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a finished month the brand's month rows say made solar, whose day rows are not held yet: the
  -- plant still needs a full totals step (SOLAR-790; it replaced the weekly sweep)
  select exists (
    select 1 from public.plant_energy e
     where e.plant_id = p_plant and e.bucket = 'month' and e.pv_kwh > 0
       and e.period < date_trunc('month', p_at at time zone plants.tz(p_plant))::date
       and not history.month_held(p_plant, e.period))
$function$;
