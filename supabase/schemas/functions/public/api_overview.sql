CREATE OR REPLACE FUNCTION public.api_overview(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_plant bigint := public.my_plant(p_plant);
  c record;
  pu record;
begin
  select * into c from public.plant_cfg(v_plant);
  select u.plant_id as id, u.plant_name as name into pu from plants.user_plants u
   where u.plant_id = v_plant and u.user_id = auth.uid() limit 1;
  -- an admin's view of another person's plant: that person's name for it (SOLAR-425)
  if pu.id is null then
    select u.plant_id as id, u.plant_name as name into pu from plants.user_plants u
      join private.admin_view_plants(v_plant) v on v.plant = u.plant_id and v.user_id = u.user_id limit 1;
  end if;
  -- live watts, charge and every state word are the plant's answer (plants.now: SOLAR-705, the
  -- live sample SOLAR-716); the inverter list is Equipment's own (api_inverters)
  return jsonb_build_object(
    'generatedAt', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    -- the poller's last minute for this plant, as api_health answers it
    -- (past the 8 days of minutes, the newest 5-minute row's: SOLAR-790 step 4)
    'lastTs', greatest((select max(ts) from public.agg_minute where plant_id = v_plant),
                       (select max(ts) from public.agg_5m where plant_id = v_plant)),
    'plant', jsonb_build_object('id', pu.id, 'name', coalesce(pu.name, 'My plant')),
    'config', jsonb_build_object(
      'battCapacity', c.battery_kwh, 'reserve', c.battery_reserve_pct,
      'currency', c.currency, 'timezone', plants.tz(v_plant), 'tariffImport', c.tariff_import, 'tariffExport', c.tariff_export,
      'systemKwp', c.system_kwp, 'panelTilt', c.panel_tilt, 'panelAzimuth', c.panel_azimuth,
      'geometrySource', c.geometry_source,
      'batteryBanks', c.battery_banks, 'hasBattery', c.has_battery, 'hasGrid', c.has_grid, 'featuresSource', c.features_source,
      'battPositiveMeans', c.batt_positive_means, 'battSignSource', c.batt_sign_source,
      'forecastAvailable', v_plant = public.calibration_plant()),
    -- History's progress (SOLAR-686 H16)
    'sync', history.progress(v_plant),
    'state', (select n.answer from plants.now n where n.plant = v_plant));
end $function$;
