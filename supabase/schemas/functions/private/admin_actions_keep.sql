CREATE OR REPLACE FUNCTION private.admin_actions_keep()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  raise exception 'admin actions are only added' using errcode = '42501';
end $function$;
