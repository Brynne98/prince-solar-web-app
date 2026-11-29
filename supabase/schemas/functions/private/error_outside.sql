CREATE OR REPLACE FUNCTION private.error_outside(p_kind text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- E2 (SOLAR-682): an outside service's fault: a brand's call (<brand>_<result>:<data>), a login
  -- the brand failed, Resend, or history the brand no longer has
  select p_kind ~ '^(sunsynk|deye|solarman|resend)_' or p_kind = 'account_failed_vendor' or p_kind ~ '_given_up$'
$function$;
