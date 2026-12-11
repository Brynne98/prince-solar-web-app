CREATE OR REPLACE FUNCTION plants.now_on_login()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform plants.now_save_soon(lp.plant) from plants.login_plants lp where lp.login = new.id order by lp.plant;
  return null;
end $function$;
