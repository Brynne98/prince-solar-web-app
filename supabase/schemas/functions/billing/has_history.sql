CREATE OR REPLACE FUNCTION billing.has_history(p_plant bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare b boolean;
begin
  if p_plant is null then return false; end if;
  -- the tables keyed on the plant first; readings last, with the plant id written into the query.
  -- As a parameter the plan was generic and read each day partition end to end for a plant with
  -- no rows: 2.3 s a plant, and billing_alerts ran past its 8 s every hour (SOLAR-703).
  if exists (select 1 from public.agg_minute where plant_id = p_plant)
     or exists (select 1 from public.agg_5m where plant_id = p_plant)
     or exists (select 1 from public.plant_energy where plant_id = p_plant)
     or exists (select 1 from public.inverter_history where plant_id = p_plant)
     or exists (select 1 from public.grid_off where plant_id = p_plant) then
    return true;
  end if;
  execute format('select exists (select 1 from public.readings where plant_id = %s)', p_plant) into b;
  return b;
end $function$;
