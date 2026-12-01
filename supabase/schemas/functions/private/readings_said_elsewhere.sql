CREATE OR REPLACE FUNCTION private.readings_said_elsewhere(p_plant bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- A6 (SOLAR-682): "readings stopped" is not sent while the plant's stored reason (SOLAR-705 R3)
  -- is one with its own message (plant gone, login refused, reconnected, brand down) or ours to fix
  select exists (select 1 from plants.now n where n.plant = p_plant
                  and n.answer->>'reason' in ('plant_gone', 'login_refused', 'reconnected', 'brand_down', 'our_side'))
$function$;
