CREATE OR REPLACE FUNCTION plants.base_version(p_plant bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- what plants.now_base was built from (SOLAR-715): the day rows (the sum of their build times,
  -- so a row rebuilt with an older stamp than the newest still counts; count) and the brand's
  -- month rows (each one's sync time, SOLAR-753). Any change builds the base again.
  return jsonb_build_array(
    (select sum(extract(epoch from e.built_at)) from plants.day_energy e where e.plant_id = p_plant),
    (select count(*) from plants.day_energy e where e.plant_id = p_plant),
    (select md5(string_agg(pe.period::text || extract(epoch from pe.synced_at), ',' order by pe.period))
       from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month'));
end $function$;
