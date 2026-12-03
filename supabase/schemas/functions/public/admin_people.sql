CREATE OR REPLACE FUNCTION public.admin_people(p_search text DEFAULT NULL::text)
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
  -- by part of an email (no pattern signs), or a whole plant ID, the brand's or ours; newest first
  with hit as (
    select u.id, u.email, u.created_at from auth.users u
     where s is null or strpos(lower(u.email), lower(s)) > 0
        or u.id in (select up.user_id from plants.user_plants up join plants.plant_info p on p.id = up.plant_id
                     where p.vendor_id = s or p.id::text = s)
  ), page as (select * from hit order by created_at desc, id limit 50)
  select jsonb_build_object(
           'total', (select count(*) from hit),
           'people', coalesce(jsonb_agg(jsonb_build_object(
              'id', p.id, 'email', p.email, 'joined', p.created_at,
              'test', exists (select 1 from private.test_users t where t.user_id = p.id),
              'plan', case when a.id is not null then private.admin_plan(a.id) end)
              order by p.created_at desc, p.id), '[]'))
    into out from page p left join billing.accounts a on a.user_id = p.id;
  return out;
end $function$;
