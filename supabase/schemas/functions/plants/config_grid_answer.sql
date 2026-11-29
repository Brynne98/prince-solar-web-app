CREATE OR REPLACE FUNCTION plants.config_grid_answer()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null then return new; end if;
  -- only someone whose own login reads the plant answers for it: a visitor on a share can't
  -- turn off the owner's grid emails
  if not exists (select 1 from plants.login_plants lp join plants.logins l on l.id = lp.login
                  where lp.plant = new.plant_id and lp.gone_at is null and l.user_id = auth.uid() and l.kind = 'login') then
    raise exception 'only the plant''s owner sets Uses the grid' using errcode = '42501';
  end if;
  if new.has_grid is not null then
    new.features_source := 'user';
    new.features_updated_at := now();
  end if;
  return new;
end $function$;
