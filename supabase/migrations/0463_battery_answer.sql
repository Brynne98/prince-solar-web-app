-- SOLAR-1057: "Do you have a battery?" in setup, phone and web. The owner's answer is kept:
-- battery_by_owner marks it, and detection from readings (plant_features_detect) leaves it.
-- features_source stays the grid's alone, so answering the battery no longer marks the grid answered.
begin;
-- the column add takes a full lock: give up rather than queue Live reads behind a long transaction
set local lock_timeout = '10s';

alter table public.plant_config add column battery_by_owner boolean not null default false;
-- the view is select *, fixed at its making: made again to carry the new column
create or replace view plants.settings as select * from public.plant_config;

CREATE OR REPLACE FUNCTION plants.config_battery_answer()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null then return new; end if;
  -- as the grid's answer (config_grid_answer): only someone whose own login reads the plant
  if not exists (select 1 from plants.login_plants lp join plants.logins l on l.id = lp.login
                  where lp.plant = new.plant_id and lp.gone_at is null and l.user_id = auth.uid() and l.kind = 'login') then
    raise exception 'only the plant''s owner sets Has a battery' using errcode = '42501';
  end if;
  -- answered: detection (plant_features_detect) leaves it; cleared: detection takes over again
  new.battery_by_owner := new.has_battery is not null;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.plant_config_features_guard()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  -- features_source is the grid's: the battery's answer is battery_by_owner (SOLAR-1057)
  if auth.uid() is not null and new.has_grid is distinct from old.has_grid then
    new.features_source := case when new.has_grid is null then 'default' else 'user' end;
    new.features_updated_at := now();
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.plant_features_detect(p_plant bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  cur record;
  hb boolean;
  n  bigint;
  v_floor bigint := extract(epoch from now())::bigint - 86400;
begin
  select has_battery, features_source, features_checked_at into cur from public.plant_config where plant_id = p_plant;
  -- features_source = 'user' is the owner's "Uses the grid" answer (SOLAR-705); the battery is
  -- still detected then, unless the owner answered it too (battery_by_owner, SOLAR-1057).
  -- The battery rarely changes: a day between checks.
  if cur.features_source <> 'default' and cur.features_checked_at > now() - interval '1 day' then
    return jsonb_build_object('plant', p_plant, 'skipped', 'checked today');
  end if;
  select count(*), bool_or((batt_soc between 1 and 100) or coalesce(batt_voltage_v, 0) > 10)
    into n, hb
    from public.readings
   where plant_id = p_plant and ts > v_floor and not carried;
  if n < 30 then
    return jsonb_build_object('plant', p_plant, 'decided', false, 'rows', n);
  end if;
  update public.plant_config
     set has_battery = hb, features_source = case when features_source = 'user' then 'user' else 'detected' end,
         features_updated_at = now()
   where plant_id = p_plant and not battery_by_owner
     and (has_battery is distinct from hb or features_source = 'default');
  update public.plant_config set features_checked_at = now() where plant_id = p_plant;
  return jsonb_build_object('plant', p_plant, 'decided', true, 'hasBattery', hb, 'rows', n);
end $function$;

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
                   -- SOLAR-1057: the owner's battery answer (plant_config_battery_answer keeps it)
                   'has_battery');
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

create trigger plant_config_battery_answer before update of has_battery on public.plant_config
  for each row execute function plants.config_battery_answer();

commit;
