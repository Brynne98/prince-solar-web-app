CREATE OR REPLACE FUNCTION private.admin_states(p_tests boolean DEFAULT false)
 RETURNS SETOF private.admin_state
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- everyone, in one of the admin page's groups (free_week, free_plan, paying, refused, ended, none), from
  -- the account's state as billing.account_status gives it to every screen (SOLAR-809): a paid plan is
  -- paying (refused while past due), a plan without one (given) free_plan, trialing free_week. Test users
  -- only when asked. A yearly plan is a twelfth a month.
  select x.id, x.account, x.created_at, x.test,
         case when st.state is null or st.state = 'none' then 'none'
              when st.sub is not null then case st.state when 'past_due' then 'refused' else 'paying' end
              when st.state = 'active' then 'free_plan'
              when st.state = 'trialing' then 'free_week'
              else 'ended' end,
         case when st.sub is not null then coalesce(st.plan_ends_at, st.period_end)
              when st.state = 'active' then (select case when bool_or(h.ends_at is null) then null else max(h.ends_at) end
                                               from billing.grants h where h.account = x.account and h.starts_at <= now()
                                                and (h.ends_at is null or h.ends_at > now()))
              when st.state = 'trialing' then st.trial_ends_at end,
         st.plan, st.interval,
         (select (s.amount_minor + s.extra_places * s.extra_place_minor) / case s.interval when 'year' then 12.0 else 1.0 end
            from billing.subscriptions s where s.id = st.sub)
    from (select u.id, u.created_at, a.id as account, t.user_id is not null as test
            from auth.users u
            left join billing.accounts a on a.user_id = u.id
            left join private.test_users t on t.user_id = u.id
           where p_tests or t.user_id is null) x
    left join lateral billing.account_status(x.account, now()) st on x.account is not null
$function$;
