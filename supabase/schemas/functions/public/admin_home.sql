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
    -- live, so a plan given or a payment made shows at once, and the numbers are those of the lists they open
    'counts', private.admin_counts(),
    'next', (select jsonb_object_agg(x.grp, x.ends) from (select s.grp, min(s.ends_at) as ends from private.admin_states() s
              where s.grp in ('free_week', 'free_plan') group by s.grp) x),
    'links', (select jsonb_build_object('open', count(*) filter (where billing.plan_link_status(l) = 'open'),
                                        'waiting', count(*) filter (where billing.plan_link_status(l) = 'used' and l.started_at is null and l.claimed_by is not null))
                from billing.plan_links l where l.cancelled_at is null and l.started_at is null),
    'refused', (select coalesce(jsonb_agg(jsonb_build_object('user', u.id, 'email', u.email) order by u.email), '[]')
                  from private.admin_states() s join auth.users u on u.id = s.user_id where s.grp = 'refused'),
    'ending', (select coalesce(jsonb_agg(jsonb_build_object('user', u.id, 'email', u.email, 'ends', s.ends_at) order by s.ends_at), '[]')
                 from private.admin_states() s join auth.users u on u.id = s.user_id
                where s.grp = 'free_plan' and s.ends_at <= now() + interval '7 days'));
end $function$;
