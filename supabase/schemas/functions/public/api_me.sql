CREATE OR REPLACE FUNCTION public.api_me()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with mine as (
    select pu.plant_id, pu.plant_name, pu.linked_at, false as view, 0 as k
      from plants.user_plants pu
     where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
    union all
    -- an admin's view of other people's plants (SOLAR-425), by their owner's name for it
    select v.plant, pu.plant_name, pu.linked_at, true, 1
      from private.admin_view_plants() v
      join plants.user_plants pu on pu.plant_id = v.plant and pu.user_id = v.user_id
  )
  select jsonb_build_object(
    'user', jsonb_build_object('id', auth.uid()),
    'prefs', coalesce((select prefs from public.profiles where user_id = auth.uid()), '{}'::jsonb),
    'plants', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', m.plant_id, 'name', m.plant_name, 'linkedAt', m.linked_at,
               'config', (to_jsonb(c) - 'plant_id' - 'updated_by') || jsonb_build_object('timezone', plants.tz(m.plant_id),
                 -- "Uses the grid" as set (unset: yes) and the Exported tile, the server's (SOLAR-804); before the first answer: yes, no export
                 'usesGrid', coalesce((select (n.answer->'grid'->>'usesGrid')::boolean from plants.now n where n.plant = m.plant_id), true),
                 'exports', coalesce((select (n.answer->'grid'->>'exports')::boolean from plants.now n where n.plant = m.plant_id), false)))
               || case when m.view then jsonb_build_object('view', true) else '{}'::jsonb end
             order by m.k, case when m.view then lower(m.plant_name) end, m.linked_at, m.plant_id)
        from mine m
        left join plants.settings c on c.plant_id = m.plant_id), '[]'::jsonb))
$function$;
