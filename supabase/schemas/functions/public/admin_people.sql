CREATE OR REPLACE FUNCTION public.admin_people(p_search text DEFAULT NULL::text, p_filter text DEFAULT NULL::text, p_plan text DEFAULT NULL::text, p_period text DEFAULT NULL::text, p_limit integer DEFAULT 50)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s text := nullif(btrim(p_search), '');
  out jsonb;
begin
  perform private.require_admin();
  if p_filter not in ('free_week', 'free_plan', 'paying', 'refused', 'ended') then
    raise exception 'no such list' using errcode = '22023';
  end if;
  -- by part of an email (no pattern signs), or a whole plant ID, the brand's or ours. A test user is
  -- only found by a search, and is in no list. Soonest end first on a free week or plan, else newest first.
  with hit as (
    select x.*, u.email from private.admin_states(s is not null and p_filter is null) x join auth.users u on u.id = x.user_id
     where (s is null or strpos(lower(u.email), lower(s)) > 0
            or u.id in (select up.user_id from plants.user_plants up join plants.plant_info p on p.id = up.plant_id
                         where p.vendor_id = s or p.id::text = s))
       and (p_filter is null or x.grp = p_filter) and (p_plan is null or x.plan = p_plan) and (p_period is null or x.period = p_period)
  ), page as (
    select h.*, row_number() over (order by case when p_filter in ('free_week', 'free_plan') then h.ends_at end, h.joined desc, h.user_id) as rn
      from hit h order by rn limit least(greatest(coalesce(p_limit, 50), 1), 2000)
  )
  select jsonb_build_object(
           'counts', private.admin_counts(), 'total', (select count(*) from hit),
           'people', coalesce(jsonb_agg(jsonb_build_object(
              'id', p.user_id, 'email', p.email, 'joined', p.joined, 'test', p.test,
              'plan', case when p.account is not null then private.admin_plan(p.account) end) order by p.rn), '[]'))
    into out from page p;
  return out;
end $function$;
