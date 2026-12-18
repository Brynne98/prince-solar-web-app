CREATE OR REPLACE FUNCTION public.api_meta()
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select jsonb_build_object('api', 1, 'min_app', '0.1.0', 'native_startup', 1)
$function$;
