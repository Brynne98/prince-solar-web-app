CREATE OR REPLACE FUNCTION public.admin_home()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform private.require_admin();
  return jsonb_build_object(
    'now', now(),
    'snapshot', (select s.data - 'cron' - 'tables' - 'errors' from private.admin_snapshot s order by s.at desc limit 1),
    'server', private.admin_server(),
    'requests', private.admin_requests(),
    -- live, so a plan given or a payment made shows at once
    'refused', (select coalesce(jsonb_agg(jsonb_build_object('user', u.id, 'email', u.email, 'since', s.past_due_since) order by s.past_due_since desc), '[]')
                  from billing.subscriptions s join billing.accounts a on a.id = s.account join auth.users u on u.id = a.user_id
                 where s.status = 'past_due' and (billing.account_status(a.id, now())).state = 'past_due'
                   and not exists (select 1 from private.test_users t where t.user_id = u.id)),
    'ending', (select coalesce(jsonb_agg(jsonb_build_object('user', u.id, 'email', u.email, 'ends', g.ends_at) order by g.ends_at), '[]')
                 from billing.grants g join billing.accounts a on a.id = g.account join auth.users u on u.id = a.user_id
                where g.starts_at <= now() and g.ends_at > now() and g.ends_at <= now() + interval '7 days'
                  and not exists (select 1 from private.test_users t where t.user_id = u.id)));
end $function$;
