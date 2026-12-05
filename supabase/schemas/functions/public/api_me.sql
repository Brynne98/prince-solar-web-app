CREATE OR REPLACE FUNCTION public.api_me()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'user', jsonb_build_object('id', auth.uid()),
    'prefs', coalesce((select prefs from public.profiles where user_id = auth.uid()), '{}'::jsonb),
    'plants', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', pu.plant_id, 'name', pu.plant_name, 'linkedAt', pu.linked_at,
               'config', (to_jsonb(c) - 'plant_id' - 'updated_by') || jsonb_build_object('timezone', plants.tz(pu.plant_id),
                 -- "Uses the grid" as set (unset: yes) and the Exported tile, the server's (SOLAR-804); before the first answer: yes, no export
                 'usesGrid', coalesce((select (n.answer->'grid'->>'usesGrid')::boolean from plants.now n where n.plant = pu.plant_id), true),
                 'exports', coalesce((select (n.answer->'grid'->>'exports')::boolean from plants.now n where n.plant = pu.plant_id), false)))
             order by pu.linked_at, pu.plant_id)
        from plants.user_plants pu
        left join plants.settings c on c.plant_id = pu.plant_id
       where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())), '[]'::jsonb))
$function$;
