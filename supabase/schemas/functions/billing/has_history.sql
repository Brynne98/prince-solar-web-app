CREATE OR REPLACE FUNCTION billing.has_history(p_plant bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
begin
  if p_plant is null then return false; end if;
  -- the tables keyed on the plant first; readings last, a probe of each day table (SOLAR-745)
  if exists (select 1 from public.agg_minute where plant_id = p_plant)
     or exists (select 1 from public.agg_5m where plant_id = p_plant)
     or exists (select 1 from public.plant_energy where plant_id = p_plant)
     or exists (select 1 from public.inverter_history where plant_id = p_plant)
     or exists (select 1 from public.grid_off where plant_id = p_plant) then
    return true;
  end if;
  return plants.has_reading(p_plant);
end $function$;
