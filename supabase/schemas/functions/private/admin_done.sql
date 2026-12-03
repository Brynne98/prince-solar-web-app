CREATE OR REPLACE FUNCTION private.admin_done(p_user uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- free plans given, extended and ended, on the page or by the script; the last 20. A deleted account has no email left.
  select coalesce(jsonb_agg(jsonb_build_object('at', x.at, 'kind', x.kind, 'user', u.id, 'email', u.email,
                                               'places', x.after->'places', 'ends', x.after->'ends') order by x.at desc, x.id desc), '[]')
    from (select e.id, e.at, e.kind, e.account, e.after from billing.account_events e
           where e.kind like 'given\_plan\_%'
             and (p_user is not null or e.actor <> 'plan_link')      -- a link's plan is started by its owner
             and (p_user is null or e.account = (select a.id from billing.accounts a where a.user_id = p_user))
           order by e.at desc, e.id desc limit 20) x
    left join billing.accounts a on a.id = x.account
    left join auth.users u on u.id = a.user_id
$function$;
