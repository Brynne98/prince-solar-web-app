CREATE OR REPLACE FUNCTION private.admin_states(p_tests boolean DEFAULT false)
 RETURNS TABLE(user_id uuid, account uuid, joined timestamp with time zone, test boolean, grp text, ends_at timestamp with time zone, plan text, period text, month_minor numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- everyone, in one of the admin page's groups (free_week, free_plan, paying, refused, ended, none): what
  -- billing.account_status says, asked of it only where a plan is paid for or the plain facts don't settle it.
  -- Test users only when asked. A yearly plan is a twelfth a month.
  select x.id, x.account, x.created_at, x.test,
         case when x.account is null then 'none'
              when st.sub is not null then case st.state when 'past_due' then 'refused' else 'paying' end
              when x.cand then case st.state when 'active' then 'free_plan' when 'trialing' then 'free_week' when 'ended' then 'ended' else 'none' end
              when x.granted then 'free_plan'
              when x.trial then 'free_week'
              when x.before or st.state = 'ended' then 'ended'
              else 'none' end,
         case when st.sub is not null then coalesce(st.plan_ends_at, st.period_end) when x.granted then x.grant_ends when x.trial then x.trial_ends_at end,
         st.plan, st.interval,
         (select (s.amount_minor + s.extra_places * s.extra_place_minor) / case s.interval when 'year' then 12.0 else 1.0 end
            from billing.subscriptions s where s.id = st.sub)
    from (select u.id, u.created_at, a.id as account, a.trial_ends_at, t.user_id is not null as test,
                 exists (select 1 from billing.subscriptions s where s.account = a.id and s.started_at <= now()
                            and (s.status <> 'ended' or s.ended_at > now())) as cand,
                 coalesce(g.n > 0, false) as granted, g.ends as grant_ends,
                 coalesce(a.trial_started_at <= now() and now() < a.trial_ends_at, false) as trial,
                 coalesce(a.trial_started_at <= now(), false)
                   or exists (select 1 from billing.subscriptions s where s.account = a.id and s.started_at <= now())
                   or exists (select 1 from billing.grants h where h.account = a.id and h.starts_at <= now()) as before
            from auth.users u
            left join billing.accounts a on a.user_id = u.id
            left join private.test_users t on t.user_id = u.id
            left join lateral (select count(*) as n, case when bool_or(h.ends_at is null) then null else max(h.ends_at) end as ends
                                 from billing.grants h where h.account = a.id and h.starts_at <= now() and (h.ends_at is null or h.ends_at > now())) g on true
           where p_tests or t.user_id is null) x
    left join lateral (select s.* from billing.account_status(x.account, now()) s
                        where x.cand or not (x.granted or x.trial or x.before)) st on x.account is not null
$function$;
