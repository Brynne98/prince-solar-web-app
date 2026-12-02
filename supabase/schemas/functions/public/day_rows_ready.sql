CREATE OR REPLACE FUNCTION public.day_rows_ready(p_plant bigint, p_day date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a report waits until the day rows it sums hold p_day's last uploads (SOLAR-715)
  select p_plant is null or p_day is null or coalesce((select x.ready from plants.past_days(p_plant, p_day) x), true)
$function$;
