CREATE OR REPLACE FUNCTION plants.day_has(p_plant bigint, OUT batt boolean, OUT grid boolean)
 RETURNS record
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce((select c.has_battery from public.plant_config c where c.plant_id = p_plant), true) is distinct from false,
         coalesce((select n.answer->'grid'->>'kind' from plants.now n where n.plant = p_plant), '') <> 'off_grid'
$function$;
