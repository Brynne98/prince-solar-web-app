CREATE OR REPLACE FUNCTION public.day_rows_ready(p_plant bigint, p_day date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a report waits until the day rows it sums hold p_day's last uploads (SOLAR-715): the brand's
  -- finished row, or a row built 15 min after the day ended; or the day had no readings
  select exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = p_day
                   and (e.final or e.built_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant))) + interval '15 minutes'))
      or not exists (select 1 from public.agg_minute a where a.plant_id = p_plant
                       and a.ts >= public.day_start_epoch_tz(p_day, plants.tz(p_plant))
                       and a.ts < public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)))
$function$;
