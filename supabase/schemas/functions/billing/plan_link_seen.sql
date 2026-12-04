CREATE OR REPLACE FUNCTION billing.plan_link_seen(p_account uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update billing.plan_links l
     set linked_plants = n.left_of,
         -- held past its end by an inverter that is gone now: over from now
         lapsed_at = case when n.left_of is null and l.link_by <= clock_timestamp() then clock_timestamp() end
    from (select o.id, (select array_agg(x order by x) from billing.linked_plants(p_account) x
                         where o.link_by > clock_timestamp() or x = any (o.linked_plants)) as left_of
            from billing.plan_links o where o.claimed_by = p_account) n
   where n.id = l.id and l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null and l.lapsed_at is null
     and (l.link_by > clock_timestamp() or l.linked_plants is not null)
$function$;
