CREATE OR REPLACE FUNCTION billing.plan_link_seen(p_account uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update billing.plan_links set linked_at = clock_timestamp()
   where claimed_by = p_account and started_at is null and cancelled_at is null and lapsed_at is null and linked_at is null
     and link_by > clock_timestamp() and exists (select 1 from billing.linked_plants(p_account))
$function$;
