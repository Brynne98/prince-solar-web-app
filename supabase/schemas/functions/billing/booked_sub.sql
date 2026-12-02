CREATE OR REPLACE FUNCTION billing.booked_sub(p_account uuid, p_at timestamp with time zone)
 RETURNS billing.subscriptions
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select * from billing.subscriptions where account = p_account and status = 'active' and started_at > p_at
$function$;
