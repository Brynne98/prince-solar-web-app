CREATE OR REPLACE FUNCTION public.admin_plants(p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare out jsonb;
begin
  perform private.require_admin();
  -- every plant a person who is no test user has linked, once, by name; the last reading only of those shown
  with mine as (
    select distinct on (up.plant_id) up.plant_id, up.user_id, up.plant_name, l.plant is not null as read
      from plants.user_plants up left join private.admin_live_plants() l on l.plant = up.plant_id
     where up.share_gone_at is null and not exists (select 1 from private.test_users t where t.user_id = up.user_id)
     order by up.plant_id, (l.user_id = up.user_id) desc nulls last, up.linked_at, up.user_id
  ), page as (select * from mine order by lower(plant_name), plant_id limit 100 offset greatest(coalesce(p_offset, 0), 0))
  select jsonb_build_object('total', (select count(*) from mine),
           'plants', coalesce(jsonb_agg(jsonb_build_object('id', p.plant_id, 'user', p.user_id, 'email', u.email, 'name', p.plant_name, 'plant', i.vendor_id, 'read', p.read,
             'last', case when p.read then (select to_timestamp(a.ts) from public.agg_minute a where a.plant_id = p.plant_id order by a.ts desc limit 1) end)
             order by lower(p.plant_name), p.plant_id), '[]'))
    into out from page p join plants.plant_info i on i.id = p.plant_id join auth.users u on u.id = p.user_id;
  return out;
end $function$;
