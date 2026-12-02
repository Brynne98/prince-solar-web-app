CREATE OR REPLACE FUNCTION plants.has_reading(p_plant bigint, p_to bigint DEFAULT NULL::bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
begin
  -- between and the order by plant_id are on purpose (SOLAR-745): only the (plant_id, ts) index
  -- gives rows in that order, so any other way would have to read and sort the day table. With
  -- "= p_plant", or as exists(), the order by is dropped, and for a plant with no rows the plan
  -- read whole day tables or all of their (ts, sn) key.
  return (select r.plant_id from public.readings r
           where r.plant_id between p_plant and p_plant and r.ts <= coalesce(p_to, 9223372036854775807)
           order by r.plant_id limit 1) is not null;
end $function$;
