-- ============================================================================
-- 0321 — plant settings from the browser through one function (SOLAR-687).
--
-- The browser wrote 9 columns of public.plant_config straight through column grants (0196,
-- 0292). plant_config belongs to Logins and plants (SOLAR-681): one owner, writes through its
-- functions. public.api_plant_settings_set(plant, patch) takes the same 9 settings for a plant
-- the caller sees (my_plant_ids, as the plant_config_write policy did) and returns the row.
-- The column rights go; reading stays (select, plant_config_read). Tabs open on the old
-- frontend fail to save until they reload for the release (SOLAR-709): two users, accepted.
-- ============================================================================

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
                   'battery_groups', 'system_kwp', 'panel_groups', 'has_grid', 'grid_ask_at');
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

revoke all on function public.api_plant_settings_set(bigint, jsonb) from public, anon;
grant execute on function public.api_plant_settings_set(bigint, jsonb) to authenticated, service_role;

revoke update on public.plant_config from authenticated;
drop policy if exists plant_config_write on public.plant_config;
