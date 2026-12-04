CREATE OR REPLACE FUNCTION history.day_months(p_plant bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what a full totals step needs to go on from where the last one stopped (day rows back to the
  -- plant's first month): the first month with solar in the brand's month rows, the months that
  -- hold day rows, and whether the recent months were fetched in the last hour (a step before this
  -- one did them)
  select jsonb_build_object(
    'first', (select min(e.period) from public.plant_energy e where e.plant_id = p_plant and e.bucket = 'month' and e.pv_kwh > 0),
    'have', coalesce((select jsonb_agg(distinct date_trunc('month', e.period)::date) from public.plant_energy e
                       where e.plant_id = p_plant and e.bucket = 'day'), '[]'::jsonb),
    'fresh', coalesce((select min(e.synced_at) > p_at - interval '1 hour' from public.plant_energy e
                        where e.plant_id = p_plant and e.bucket = 'day'
                          and e.period >= (date_trunc('month', p_at at time zone plants.tz(p_plant)) - interval '5 months')::date), false))
$function$;
