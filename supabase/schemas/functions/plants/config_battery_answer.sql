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
