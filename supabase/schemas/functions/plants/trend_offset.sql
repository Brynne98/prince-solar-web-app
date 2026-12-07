CREATE OR REPLACE FUNCTION plants.trend_offset(p_plant bigint)
 RETURNS bigint
 LANGUAGE sql
 IMMUTABLE PARALLEL SAFE
 SET search_path TO ''
AS $function$
  -- the plant's own second (0-299) of each 5 minutes for its trends (plants.now_build): from a hash
  -- of the id, the same for a plant every time, so ids made one after the other spread over all
  -- 5 minutes (plant % 300 put 49 of them in two runs, SOLAR-742)
  select (hashint8(p_plant)::bigint % 300 + 300) % 300
$function$;
