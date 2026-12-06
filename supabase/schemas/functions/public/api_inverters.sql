CREATE OR REPLACE FUNCTION public.api_inverters(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- Equipment's inverter list as before SOLAR-802 (an array), for a tab opened on an older app:
  -- api_equipment's inverters. Drop once no app asks for it (step 4).
  select public.api_equipment(p_plant)->'inverters'
$function$;
