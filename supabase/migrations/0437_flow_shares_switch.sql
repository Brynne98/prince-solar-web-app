-- SOLAR-891: the owner's switch for Live's Solar and Home share rows (where solar goes, where the
-- home's power comes from), per plant, on by default; set through api_plant_settings_set and sent
-- in api_overview's config.
begin;
-- the column add takes a full lock: give up rather than queue Live reads behind a long transaction
set local lock_timeout = '10s';

alter table public.plant_config add column show_shares boolean not null default true;
-- the view is select *, fixed at its making: made again to carry the new column
create or replace view plants.settings as select * from public.plant_config;

CREATE OR REPLACE FUNCTION public.api_plant_settings_set(p_plant bigint, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  bad text;
  out jsonb;
begin
  p_patch := coalesce(p_patch, '{}'::jsonb);
  -- the owner's plant settings (SOLAR-687): only these keys, only a plant the caller sees, as
  -- the column grants and plant_config_write allowed before. The guards on plant_config still
  -- mark a user's change (auth.uid() is the caller's here too)
  select string_agg(k, ', ') into bad from jsonb_object_keys(p_patch) k
   where k not in ('tariff_import', 'battery_reserve_pct', 'battery_reserve_confirmed', 'battery_kwh',
                   'battery_groups', 'system_kwp', 'panel_groups', 'has_grid', 'grid_ask_at',
                   -- SOLAR-884: the export rate and the Exported tiles' switch
                   'tariff_export', 'show_export',
                   -- SOLAR-862: the low battery alert's level (null: off)
                   'battery_alert_pct',
                   -- SOLAR-891: Live's share rows switch
                   'show_shares');
  if bad is not null then
    raise exception 'not a plant setting: %', bad using errcode = '22023';
  end if;
  if auth.uid() is null or p_plant is null or p_plant not in (select public.my_plant_ids()) then
    raise exception 'not your plant' using errcode = '42501';
  end if;
  -- only the keys sent are set: a column named in SET fires its triggers even when its value
  -- stays (plant_config_grid_answer refuses anyone but the owner, and marks the grid as theirs)
  if p_patch = '{}'::jsonb then
    select to_jsonb(c) into out from public.plant_config c where c.plant_id = p_plant;
  else
    execute format('update public.plant_config c set %s where c.plant_id = $1 returning to_jsonb(c)',
                   (select string_agg(format('%I = (jsonb_populate_record(null::public.plant_config, $2)).%I', k, k), ', ')
                      from jsonb_object_keys(p_patch) k))
      into out using p_plant, p_patch;
  end if;
  if out is null then
    raise exception 'no settings row for plant %', p_plant using errcode = 'P0002';
  end if;
  return out;
end $function$;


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
    -- the poller's last minute for this plant: api_health's answer (SOLAR-790 plan 3b)
    'lastTs', (public.api_health(v_plant)->>'lastTs')::bigint,
    'plant', jsonb_build_object('id', pu.id, 'name', coalesce(pu.name, 'My plant')),
    'config', jsonb_build_object(
      'battCapacity', c.battery_kwh, 'reserve', c.battery_reserve_pct,
      'currency', c.currency, 'timezone', plants.tz(v_plant), 'tariffImport', c.tariff_import, 'tariffExport', c.tariff_export,
      'systemKwp', c.system_kwp, 'panelTilt', c.panel_tilt, 'panelAzimuth', c.panel_azimuth,
      'geometrySource', c.geometry_source,
      'batteryBanks', c.battery_banks, 'hasBattery', c.has_battery, 'hasGrid', c.has_grid, 'featuresSource', c.features_source,
      'battPositiveMeans', c.batt_positive_means, 'battSignSource', c.batt_sign_source,
      'forecastAvailable', v_plant = public.calibration_plant(),
      -- SOLAR-891: the owner's switch for Live's Solar and Home share rows, on by default
      'showShares', coalesce((select s.show_shares from plants.settings s where s.plant_id = v_plant), true)),
    -- History's progress (SOLAR-686 H16)
    'sync', history.progress(v_plant),
    -- the bell's mark (SOLAR-867): the app asks the alert lists only when it moved
    'alertsMark', public.api_alerts_mark(),
    'state', (select n.answer from plants.now n where n.plant = v_plant));
end $function$;

commit;
