CREATE OR REPLACE FUNCTION billing.plan_link_of(p_account uuid)
 RETURNS jsonb
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  select jsonb_build_object('plan', l.plan, 'plan_name', pl.name, 'places', l.places, 'months', l.months, 'by', l.link_by)
    from billing.plan_links l join billing.plans pl on pl.code = l.plan
   where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null and l.lapsed_at is null
     and (l.link_by > clock_timestamp() or l.linked_plants is not null)
$function$;
