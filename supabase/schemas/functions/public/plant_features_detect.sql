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
