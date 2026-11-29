CREATE OR REPLACE FUNCTION private.error_outside(p_kind text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- E2 (SOLAR-682): an outside service's fault: a brand's call (<brand>_<result>:<data>, the only
  -- kinds with a colon), a login the brand failed, the email service (mail_service_<status>), or
  -- history the brand no longer has
  select p_kind ~ '^[a-z0-9]+_[a-z0-9_]+:' or p_kind ~ '^mail_service_' or p_kind = 'account_failed_vendor' or p_kind ~ '_given_up$'
$function$;
