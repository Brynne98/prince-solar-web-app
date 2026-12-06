CREATE OR REPLACE FUNCTION public.admin_people(p_search text DEFAULT NULL::text, p_filter text DEFAULT NULL::text, p_plan text DEFAULT NULL::text, p_period text DEFAULT NULL::text, p_offset integer DEFAULT 0)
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
  with st as materialized (
    select x from private.admin_states(s is not null and p_filter is null) x
  ), hit as (
    select (st.x).*, u.email from st join auth.users u on u.id = (st.x).user_id
     where ((s is not null and p_filter is null) or not (st.x).test)
       and (s is null or strpos(lower(u.email), lower(s)) > 0
            or u.id in (select up.user_id from plants.user_plants up join plants.plant_info p on p.id = up.plant_id
                         where p.vendor_id = s or p.id::text = s))
       and (p_filter is null or (st.x).grp = p_filter) and (p_plan is null or (st.x).plan = p_plan) and (p_period is null or (st.x).period = p_period)
  ), page as (
    select h.*, row_number() over (order by case when p_filter in ('free_week', 'free_plan') then h.ends_at end, h.joined desc, h.user_id) as rn
      from hit h order by rn limit 50 offset greatest(coalesce(p_offset, 0), 0)
  )
  select jsonb_build_object(
           'counts', private.admin_counts(array(select st.x from st)), 'total', (select count(*) from hit),
           'people', coalesce(jsonb_agg(jsonb_build_object(
              'id', p.user_id, 'email', p.email, 'joined', p.joined, 'test', p.test,
              'plan', case when p.account is not null then private.admin_plan(p.account) end) order by p.rn), '[]'))
    into out from page p;
  return out;
end $function$;
