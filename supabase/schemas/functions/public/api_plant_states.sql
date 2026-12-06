CREATE OR REPLACE FUNCTION public.api_plant_states()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', pu.plant_id,
           -- the plant menu's status word only (plantStatus, StatusPill; Settings' zone and brand), not
           -- every plant's figures (SOLAR-794)
           'state', (select jsonb_object_agg(e.k, e.v) from jsonb_each(n.answer) e(k, v)
                      where e.k in ('at', 'day', 'tz', 'status', 'reason', 'login', 'brand', 'lastTs', 'inverters', 'total', 'late', 'notReporting', 'detail', 'faded')),
           'sync', history.progress(pu.plant_id))                              -- SOLAR-686 H16
         order by pu.linked_at, pu.plant_id), '[]'::jsonb)
    from plants.user_plants pu
    left join plants.now n on n.plant = pu.plant_id
   where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
$function$;
