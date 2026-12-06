CREATE OR REPLACE FUNCTION history.floor_ts(p_plant bigint)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the plant's first block with time in it, any inverter's or the plant's own (SOLAR-790 plan 3b)
  select least((select min(k.ts) from plants.inverter_5m k where k.plant_id = p_plant and k.covered_s > 0),
               (select public.day_start_epoch_tz(min(i.floor_day), plants.tz(p_plant))
                  from history.imports i where i.plant = p_plant and i.status <> 'stopped'))
$function$;
