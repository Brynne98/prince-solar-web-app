CREATE OR REPLACE FUNCTION history.ready(p_plant bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a plant read before: a block with time in it (SOLAR-790 plan 3b)
  select exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'done')
      or (not exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'open')
          and exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.covered_s > 0))
$function$;
