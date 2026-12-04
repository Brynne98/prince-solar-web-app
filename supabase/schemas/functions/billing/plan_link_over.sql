CREATE OR REPLACE FUNCTION billing.plan_link_over(p_account uuid)
 RETURNS boolean
 LANGUAGE sql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select exists (select 1 from billing.plan_links l where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null
                    and l.told_at is null and l.linked_plants is null and l.link_by <= clock_timestamp()
                    -- not months later, after a plan they had meanwhile
                    and coalesce(l.lapsed_at, l.link_by) > clock_timestamp() - interval '30 days')
     and not billing.try_open(p_account)                  -- a payment may still be answered: it decides what is said
     and not billing.plan_link_waiting(p_account)
     and (billing.account_status(p_account, now())).state not in ('active', 'past_due')
$function$;
