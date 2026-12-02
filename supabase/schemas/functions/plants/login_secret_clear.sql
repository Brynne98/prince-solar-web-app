CREATE OR REPLACE FUNCTION plants.login_secret_clear()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- a token another login still holds stays, as in plants.remove_login
  if not exists (select 1 from plants.logins o where o.refresh_secret_id = old.refresh_secret_id) then
    delete from vault.secrets s where s.id = old.refresh_secret_id;
  end if;
  return null;
end $function$;
