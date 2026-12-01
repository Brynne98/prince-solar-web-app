CREATE OR REPLACE FUNCTION plants.logins_reconnected()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if old.status = 'needs_reconnect' and new.status = 'ok' then new.reconnected_at := now(); end if;
  return new;
end $function$;
