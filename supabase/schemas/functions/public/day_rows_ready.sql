CREATE OR REPLACE FUNCTION public.day_rows_ready(p_plant bigint, p_day date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a report waits until the day rows it sums hold p_day's last uploads (SOLAR-715): the brand's
  -- finished row, or a row built 15 min after the day ended; or the day had no readings
  -- the brand's finished row not yet copied (a newer sync than the row's) is not ready
  select (exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = p_day
                    and (e.final or e.built_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant))) + interval '15 minutes'))
          and not exists (select 1 from public.plant_energy pe join plants.day_energy e on e.plant_id = pe.plant_id and e.day = pe.period
                           where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null
                             and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)))
                             and pe.synced_at is distinct from e.src_synced))
      or not exists (select 1 from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day
                        and pe.pv_kwh is not null)
     and not exists (select 1 from public.agg_minute a where a.plant_id = p_plant
                       and a.ts >= public.day_start_epoch_tz(p_day, plants.tz(p_plant))
                       and a.ts < public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)))
$function$;
