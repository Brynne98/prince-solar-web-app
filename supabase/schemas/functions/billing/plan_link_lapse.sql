CREATE OR REPLACE FUNCTION billing.plan_link_lapse(p_account uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update billing.plan_links set lapsed_at = expires_at, start_error = null
   where claimed_by = p_account and started_at is null and cancelled_at is null and lapsed_at is null and expires_at <= clock_timestamp()
$function$;
