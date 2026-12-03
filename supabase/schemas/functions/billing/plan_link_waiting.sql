CREATE OR REPLACE FUNCTION billing.plan_link_waiting(p_account uuid)
 RETURNS boolean
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  select exists (select 1 from billing.plan_links l
                  where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null and l.lapsed_at is null
                    and (l.link_by > clock_timestamp() or l.linked_plants is not null))
$function$;
