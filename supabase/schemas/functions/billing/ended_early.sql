CREATE OR REPLACE FUNCTION billing.ended_early(p_sub uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- SOLAR-831: the plan's newest ending was by hand, ended early (end_sub reason 'ended_early', DEPLOY.md)
  select coalesce((select e.reason = 'ended_early' from billing.subscriptions sb join billing.account_events e
                     on e.account = sb.account and e.kind = 'plan_ended' and e.after->>'sub' = sb.id::text
                    where sb.id = p_sub and sb.status = 'ended'
                    order by e.at desc, e.id desc limit 1), false)
$function$;
