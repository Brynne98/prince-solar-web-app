CREATE OR REPLACE FUNCTION public.admin_system()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform private.require_admin();
  return jsonb_build_object(
    'now', now(),
    'snapshot', (select jsonb_build_object('cron', case jsonb_typeof(s.data->'cron') when 'object' then (s.data->'cron') - 'top' end, 'tables', s.data->'tables', 'errors', s.data->'errors')
                   from private.admin_snapshot s order by s.at desc limit 1),
    'server', private.admin_server(),
    'requests', private.admin_requests(),
    'alarms', (select coalesce(jsonb_agg(jsonb_build_object('name', c.name, 'since', c.since, 'detail', c.detail) order by c.since desc), '[]')
                 from private.job_checks c where c.failing),
    'feedback', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'at', f.created_at, 'user', u.id, 'email', u.email,
                                                              'message', f.message, 'image', f.has_image) order by f.id desc), '[]')
                   from (select * from private.feedback order by id desc limit 20) f left join auth.users u on u.id = f.user_id),
    'done', private.admin_done());
end $function$;
