CREATE OR REPLACE FUNCTION billing.plan_link_paid(p_account uuid, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update billing.plan_links set cancelled_at = p_at, cancel_reason = 'paid', start_error = null
   where claimed_by = p_account and started_at is null and cancelled_at is null and lapsed_at is null
$function$;
