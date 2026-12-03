CREATE OR REPLACE FUNCTION billing.free_until(p_account uuid, p_at timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select case when bool_or(ends_at is null) then null else max(ends_at) end from billing.grants
   where account = p_account and starts_at <= p_at and (ends_at is null or ends_at > p_at)
$function$;
