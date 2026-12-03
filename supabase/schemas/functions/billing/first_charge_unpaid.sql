CREATE OR REPLACE FUNCTION billing.first_charge_unpaid(p_account uuid, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select id from billing.subscriptions
   where account = p_account and status in ('active', 'past_due') and started_at = period_end and started_at <= p_at
$function$;
