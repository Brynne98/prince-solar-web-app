CREATE OR REPLACE FUNCTION billing.plan_link_seen(p_account uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update billing.plan_links l
     set linked_plants = (select array_agg(x order by x) from billing.linked_plants(p_account) x
                           where l.link_by > clock_timestamp() or x = any (l.linked_plants))
   where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null and l.lapsed_at is null
     and (l.link_by > clock_timestamp() or l.linked_plants is not null)
$function$;
