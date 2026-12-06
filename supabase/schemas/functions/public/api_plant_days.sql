CREATE OR REPLACE FUNCTION public.api_plant_days(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  -- plant and day bounds as variables: planned with fixed values, the
  -- (plant_id, ts) keys are used rather than a walk of the ts index
  v_plant bigint := public.my_plant(p_plant);
  v_tz    text   := public.plant_tz(v_plant);
  v_today date   := public.today_tz(v_tz);
  v_lo    bigint := public.day_start_epoch_tz(v_today - 60, v_tz);
  v_days  bigint;
begin
  -- the 5-minute blocks with something covered (SOLAR-790 step 3)
  if exists (select 1 from plants.inverter_5m k where k.plant_id = v_plant and k.ts < v_lo and k.covered_s > 0) then
    return jsonb_build_object('days', 61);
  end if;
  select count(*) into v_days
    from generate_series(0, 60) g(i)
   where exists (select 1 from plants.inverter_5m k
                  where k.plant_id = v_plant and k.covered_s > 0
                    and k.ts >= public.day_start_epoch_tz(v_today - g.i, v_tz)
                    and k.ts <  public.day_start_epoch_tz(v_today - g.i + 1, v_tz));
  return jsonb_build_object('days', v_days);
end $function$;
