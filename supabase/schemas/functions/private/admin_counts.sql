CREATE OR REPLACE FUNCTION private.admin_counts(p_states private.admin_state[] DEFAULT NULL::private.admin_state[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- how many are in each group, over everyone, test users left out; and the paid plans by size and period
  with s as materialized (select * from unnest(coalesce(p_states, array(select x from private.admin_states() x))) u where not u.test)
  select jsonb_build_object(
    'all', count(*), 'week', count(*) filter (where s.joined > now() - interval '7 days'),
    'free_week', count(*) filter (where s.grp = 'free_week'), 'free_plan', count(*) filter (where s.grp = 'free_plan'),
    'paying', count(*) filter (where s.grp = 'paying'), 'refused', count(*) filter (where s.grp = 'refused'),
    'ended', count(*) filter (where s.grp = 'ended'),
    'month_minor', coalesce(round(sum(s.month_minor) filter (where s.grp = 'paying')), 0),
    'plans', (select coalesce(jsonb_agg(jsonb_build_object('plan', p.plan, 'period', p.period, 'n', p.n)), '[]')
                from (select z.plan, z.period, count(*) as n from s z where z.grp = 'paying' group by 1, 2) p))
    from s
$function$;
