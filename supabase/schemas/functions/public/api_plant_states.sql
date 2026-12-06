CREATE OR REPLACE FUNCTION public.api_plant_states()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with mine as (
    select pu.plant_id, pu.plant_name, pu.linked_at, false as view, 0 as k from plants.user_plants pu
     where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
    union all
    -- an admin's view of other people's plants (SOLAR-425), as api_me lists them
    select v.plant, pu.plant_name, pu.linked_at, true, 1
      from private.admin_view_plants() v
      join plants.user_plants pu on pu.plant_id = v.plant and pu.user_id = v.user_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', m.plant_id,
           -- the plant menu's status word only (plantStatus, StatusPill; Settings' zone and brand), not
           -- every plant's figures (SOLAR-794)
           'state', (select jsonb_object_agg(e.k, e.v) from jsonb_each(n.answer) e(k, v)
                      where e.k in ('at', 'day', 'tz', 'status', 'reason', 'login', 'brand', 'lastTs', 'inverters', 'total', 'late', 'notReporting', 'detail', 'faded')),
           'sync', history.progress(m.plant_id))                               -- SOLAR-686 H16
           || case when m.view then jsonb_build_object('view', true) else '{}'::jsonb end
         order by m.k, case when m.view then lower(m.plant_name) end, m.linked_at, m.plant_id), '[]'::jsonb)
    from mine m
    left join plants.now n on n.plant = m.plant_id
$function$;
