CREATE OR REPLACE FUNCTION private.admin_plan(p_account uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- one account's plan for the admin page: state, plan, dates, the free plan running now
  select jsonb_build_object(
           'state', st.state, 'plan', st.plan, 'places', st.places, 'chosen', st.chosen, 'linked', st.linked,
           'period', st.interval, 'period_end', st.period_end, 'ends', coalesce(st.plan_ends_at, (select s.ended_at from billing.subscriptions s where s.id = st.sub)), 'past_due_since', st.past_due_since,
           'trial_ends_at', st.trial_ends_at, 'access_ended_at', st.access_ended_at,
           'given', (select jsonb_build_object('places', g.places, 'ends', g.ends_at)
                       from billing.grants g
                      where g.account = p_account and g.starts_at <= now() and (g.ends_at is null or g.ends_at > now())
                      order by g.ends_at desc nulls first limit 1))
    from billing.account_status(p_account, now()) st
$function$;
