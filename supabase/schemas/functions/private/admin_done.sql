CREATE OR REPLACE FUNCTION private.admin_done(p_user uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what was done, the last 20: free plans given, extended and ended, on the page or by the script, and
  -- (p_user null) what was done to links (0346). A deleted account has no email left.
  select coalesce(jsonb_agg(d.j order by d.at desc, d.src, d.id desc), '[]')
    from (select y.* from (
      (select 1 as src, e.id, e.at, jsonb_build_object('at', e.at, 'kind', e.kind, 'user', u.id, 'email', u.email,
                                                       'places', e.after->'places', 'ends', e.after->'ends') as j
         from billing.account_events e
         left join billing.accounts a on a.id = e.account
         left join auth.users u on u.id = a.user_id
        where e.kind like 'given\_plan\_%'
          and (p_user is not null or e.actor <> 'plan_link')      -- a link's plan is started by its owner
          and (p_user is null or e.account = (select x.id from billing.accounts x where x.user_id = p_user))
        order by e.at desc, e.id desc limit 20)
      union all
      (select 2, n.id, n.at, jsonb_build_object('at', n.at, 'kind', n.action, 'name', l.name,
                                                'plan', (select p.name from billing.plans p where p.code = l.plan), 'months', l.months)
         from private.admin_actions n left join billing.plan_links l on l.id = n.target
        where p_user is null and n.action like 'link\_%'
        order by n.at desc, n.id desc limit 20)) y
     order by y.at desc, y.src, y.id desc limit 20) d
$function$;
