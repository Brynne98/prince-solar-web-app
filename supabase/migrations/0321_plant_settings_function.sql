-- ============================================================================
-- 0321 — plant settings from the browser through one function (SOLAR-687).
--
-- The browser wrote 9 columns of public.plant_config straight through column grants (0196,
-- 0292). plant_config belongs to Logins and plants (SOLAR-681): one owner, writes through its
-- functions. public.api_plant_settings_set(plant, patch) takes the same 9 settings for a plant
-- the caller sees (my_plant_ids, as the plant_config_write policy did) and returns the row.
-- The column rights go; reading stays (select, plant_config_read).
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
  -- the owner's plant settings (SOLAR-687): only these keys, only a plant the caller sees, as
  -- the column grants and plant_config_write allowed before. The guards on plant_config still
  -- mark a user's change (auth.uid() is the caller's here too)
  select string_agg(k, ', ') into bad from jsonb_object_keys(coalesce(p_patch, '{}'::jsonb)) k
   where k not in ('tariff_import', 'battery_reserve_pct', 'battery_reserve_confirmed', 'battery_kwh',
                   'battery_groups', 'system_kwp', 'panel_groups', 'has_grid', 'grid_ask_at');
  if bad is not null then
    raise exception 'not a plant setting: %', bad using errcode = '22023';
  end if;
  if auth.uid() is null or p_plant is null or p_plant not in (select public.my_plant_ids()) then
    raise exception 'not your plant' using errcode = '42501';
  end if;
  update public.plant_config c set
    tariff_import = case when p_patch ? 'tariff_import' then (p_patch->>'tariff_import')::double precision else c.tariff_import end,
    battery_reserve_pct = case when p_patch ? 'battery_reserve_pct' then (p_patch->>'battery_reserve_pct')::double precision else c.battery_reserve_pct end,
    battery_reserve_confirmed = case when p_patch ? 'battery_reserve_confirmed' then (p_patch->>'battery_reserve_confirmed')::boolean else c.battery_reserve_confirmed end,
    battery_kwh = case when p_patch ? 'battery_kwh' then (p_patch->>'battery_kwh')::double precision else c.battery_kwh end,
    battery_groups = case when p_patch ? 'battery_groups' then nullif(p_patch->'battery_groups', 'null'::jsonb) else c.battery_groups end,
    system_kwp = case when p_patch ? 'system_kwp' then (p_patch->>'system_kwp')::double precision else c.system_kwp end,
    panel_groups = case when p_patch ? 'panel_groups' then nullif(p_patch->'panel_groups', 'null'::jsonb) else c.panel_groups end,
    has_grid = case when p_patch ? 'has_grid' then (p_patch->>'has_grid')::boolean else c.has_grid end,
    grid_ask_at = case when p_patch ? 'grid_ask_at' then (p_patch->>'grid_ask_at')::timestamptz else c.grid_ask_at end
   where c.plant_id = p_plant
  returning to_jsonb(c) into out;
  if out is null then
    raise exception 'no settings row for plant %', p_plant using errcode = 'P0002';
  end if;
  return out;
end $function$;

revoke all on function public.api_plant_settings_set(bigint, jsonb) from public, anon;
grant execute on function public.api_plant_settings_set(bigint, jsonb) to authenticated, service_role;

revoke update on public.plant_config from authenticated;
drop policy if exists plant_config_write on public.plant_config;
