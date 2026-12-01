CREATE OR REPLACE FUNCTION public.plant_now_get(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select n.answer from plants.now n where n.plant = p_plant
$function$;
