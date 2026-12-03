CREATE OR REPLACE FUNCTION billing.plan_link_hash(p_token text)
 RETURNS bytea
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case when p_token ~ '^[A-Za-z0-9_-]{43}$' then extensions.digest(p_token, 'sha256') end
$function$;
