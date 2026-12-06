CREATE OR REPLACE FUNCTION public.api_string_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  -- the signed-in owner's plant: the one rule in plants.string_health (SOLAR-805)
  select plants.string_health(public.my_plant(p_plant))
$function$;
