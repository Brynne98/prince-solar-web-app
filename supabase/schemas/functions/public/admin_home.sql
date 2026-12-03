CREATE OR REPLACE FUNCTION public.admin_home()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare out jsonb;
begin
  perform private.require_admin();
  with st as materialized (select x.*, x as row, u.email from private.admin_states() x join auth.users u on u.id = x.user_id)
  select jsonb_build_object(
    'now', now(),
    'snapshot', (select s.data - 'cron' - 'tables' - 'errors' from private.admin_snapshot s order by s.at desc limit 1),
    'server', private.admin_server(),
    'requests', private.admin_requests(),
    -- live, so a plan given or a payment made shows at once, and the numbers are those of the lists they open
    'counts', private.admin_counts(array(select st.row from st)),
    'plants', (select count(distinct up.plant_id) from plants.user_plants up
                where up.share_gone_at is null and not exists (select 1 from private.test_users t where t.user_id = up.user_id)),
    'next', (select jsonb_object_agg(x.grp, x.ends) from (select s.grp, min(s.ends_at) as ends from st s where s.grp in ('free_week', 'free_plan') group by s.grp) x),
    'links', (select jsonb_build_object('open', count(*) filter (where billing.plan_link_status(l) = 'open'),
                                        'waiting', count(*) filter (where billing.plan_link_status(l) = 'used' and l.started_at is null and not exists (
                                          select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id where a.id = l.claimed_by)
                                          and l.claimed_by is not null))
                from billing.plan_links l where l.cancelled_at is null and l.started_at is null),
    'refused', (select coalesce(jsonb_agg(jsonb_build_object('user', s.user_id, 'email', s.email) order by s.email), '[]')
                  from (select * from st where grp = 'refused' order by email limit 20) s),
    'ending_n', (select count(*) from st s where s.grp = 'free_plan' and s.ends_at <= now() + interval '7 days'),
    'ending', (select coalesce(jsonb_agg(jsonb_build_object('user', s.user_id, 'email', s.email, 'ends', s.ends_at) order by s.ends_at), '[]')
                 from (select * from st where grp = 'free_plan' and ends_at <= now() + interval '7 days' order by ends_at limit 20) s)) into out;
  return out;
end $function$;
