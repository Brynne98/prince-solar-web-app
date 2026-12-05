CREATE OR REPLACE FUNCTION plants.inv_hot()
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-794: an inverter is hot above these (C, the limits pvbiz alerts on): AC side, DC side.
  -- The app's Temperature chart, Inverters card and problem cards read them from api_inverter_history
  select '{"ac": 60, "dc": 75}'::jsonb
$function$;
