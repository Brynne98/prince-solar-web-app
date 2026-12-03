CREATE OR REPLACE FUNCTION billing.plan_link_status(p_link billing.plan_links, p_at timestamp with time zone DEFAULT clock_timestamp())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case when (p_link).cancelled_at is not null then 'cancelled'
              when (p_link).started_at is not null then 'used'
              when (p_link).claimed_at is not null and (p_link).link_by <= p_at and (p_link).linked_plants is null then 'expired'
              when (p_link).claimed_at is not null then 'used'
              when (p_link).expires_at <= p_at then 'expired'
              -- made with a key since replaced: it opens nothing
              when billing.plan_link_hash(billing.plan_link_token((p_link).id)) <> (p_link).token_hash then 'expired'
              else 'open' end
$function$;
