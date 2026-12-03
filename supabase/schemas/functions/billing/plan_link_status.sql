CREATE OR REPLACE FUNCTION billing.plan_link_status(p_link billing.plan_links, p_at timestamp with time zone DEFAULT clock_timestamp())
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case when (p_link).cancelled_at is not null then 'cancelled'
              when (p_link).started_at is not null then 'used'
              when coalesce((p_link).link_by, (p_link).expires_at) <= p_at then 'expired'
              when (p_link).claimed_at is not null then 'used'
              else 'open' end
$function$;
