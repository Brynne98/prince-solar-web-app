-- SOLAR-906: Power flow's shares keep every part above 0 W (were over 5 W only): a 10 W home on
-- 5 W solar and 5 W grid had no line, 4 W solar and 6 W grid read "All from the grid".
-- SOLAR-907: the share rows' switch (SOLAR-891, 0437) went with the rows in v0.78.114: its column,
-- api_overview's showShares and api_plant_settings_set's key go.
begin;

CREATE OR REPLACE FUNCTION plants.flow_shares(p_live jsonb, p_batt boolean, p_grid boolean, p_grid_off boolean, p_dir text)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-885: Power flow's two share bars, now (was the app's, flow.jsx): where solar is going (sun:
  -- home, battery, grid) and where the home's power is coming from (home: solar, battery, grid).
  -- The battery counts only while discharging (home) or charging (sun), the grid only while it
  -- imports (home) or exports (sun) and is not off; solar gives the home whatever is left, never more
  -- than it makes, and when the readings add up to more than solar made all three shrink alike
  -- (SOLAR-55). Each part above 0 W gets a whole %, rounded down, the missing points to the largest
  -- remainders (ties: the first), so the shown parts total 100 (SOLAR-57); no watt cut, however
  -- small the part (SOLAR-906). Under a millionth of a watt is float8 leftover from the
  -- subtractions (10.3 - 10 - 0.3), not power. [[key, %], ...] in order.
  with w as (
    select greatest(0, coalesce((p_live->>'pv')::float8, 0)) as pv, coalesce((p_live->>'load')::float8, 0) as load,
           coalesce(abs((p_live->>'batt')::float8), 0) as batt,
           case when p_grid and p_grid_off then 0 else coalesce((p_live->>'grid')::float8, 0) end as grid),
  f as (
    select w.pv, w.load,
           case when p_batt and p_dir = 'discharging' then w.batt else 0 end as batt_in,
           case when p_grid and w.grid > 0 then w.grid else 0 end as grid_in,
           case when p_batt and p_dir = 'charging' then w.batt else 0 end as sun_batt,
           case when w.grid < 0 then -w.grid else 0 end as grid_out
      from w),
  g as (
    select f.*, greatest(0, f.load - f.batt_in - f.grid_in) as sun_home from f),
  s as (
    select g.*, case when g.sun_home + g.sun_batt + g.grid_out > g.pv then g.pv / (g.sun_home + g.sun_batt + g.grid_out) else 1 end as k from g),
  parts as (
    select 'sun' as bar, x.i, x.key, x.v from s, lateral (values (1, 'home', s.sun_home * s.k), (2, 'battery', s.sun_batt * s.k), (3, 'grid', s.grid_out * s.k)) x(i, key, v)
    union all
    select 'home', x.i, x.key, x.v from s, lateral (values (1, 'solar', greatest(0, least(s.pv, s.load - s.batt_in - s.grid_in))), (2, 'battery', s.batt_in), (3, 'grid', s.grid_in)) x(i, key, v)),
  shown as (
    select p.bar, p.i, p.key, p.v / sum(p.v) over (partition by p.bar) * 100 as ex from parts p where p.v > 1e-6),
  dn as (
    select d.*, floor(d.ex) as fl, 100 - sum(floor(d.ex)) over (partition by d.bar) as lft,
           row_number() over (partition by d.bar order by d.ex - floor(d.ex) desc, d.i) as rk
      from shown d)
  select jsonb_build_object(
    'sun', coalesce((select jsonb_agg(jsonb_build_array(dn.key, (dn.fl + case when dn.rk <= dn.lft then 1 else 0 end)::int) order by dn.i) from dn where dn.bar = 'sun'), '[]'::jsonb),
    'home', coalesce((select jsonb_agg(jsonb_build_array(dn.key, (dn.fl + case when dn.rk <= dn.lft then 1 else 0 end)::int) order by dn.i) from dn where dn.bar = 'home'), '[]'::jsonb));
$function$;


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
                   'battery_alert_pct');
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
      'forecastAvailable', v_plant = public.calibration_plant()),
    -- History's progress (SOLAR-686 H16)
    'sync', history.progress(v_plant),
    -- the bell's mark (SOLAR-867): the app asks the alert lists only when it moved
    'alertsMark', public.api_alerts_mark(),
    'state', (select n.answer from plants.now n where n.plant = v_plant));
end $function$;


commit;

-- SOLAR-907: the view is select *, fixed at its making: dropped to let the column go, made again
-- without it. A reader call that waits on the view while it is swapped would fail, so the swap
-- runs in the quiet part of a minute, in its own few-millisecond transaction, as 0291 did: the
-- reader's groups read their job list (through plants.settings) in its first seconds, the page
-- asks from 12 s. A hosted project only: a local stack has no reader running.
do $$ begin
  if coalesce((select v.decrypted_secret from vault.decrypted_secrets v where v.name = 'functions_url'), '') like '%.supabase.co%' then
    while extract(second from clock_timestamp()) not between 45 and 52 loop perform pg_sleep(0.5); end loop;
  end if;
end $$;
begin;
-- give up rather than queue Live reads behind a long transaction
set local lock_timeout = '5s';
drop view plants.settings;
alter table public.plant_config drop column show_shares;
create view plants.settings as select * from public.plant_config;
revoke all on plants.settings from public, anon, authenticated;
commit;
