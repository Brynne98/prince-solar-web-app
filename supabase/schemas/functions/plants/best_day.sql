CREATE OR REPLACE FUNCTION plants.best_day(p_days jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-800: the one rule for a best (or busiest) day, for the app's 30-day bars (plants.now_figures,
  -- today among them) and the emails (public.period_figures): the most kWh to 0.0001 (as the day rows
  -- are sent), the earlier day on a tie, so today counts only once it has passed every finished day.
  -- p_days: [[date, kWh], ...], the days with readings only; a day with no kWh (null) is left out.
  -- { day, kwh: to 0.0001, as ranked }; null with none.
  select jsonb_build_object('day', e->>0, 'kwh', round((e->>1)::numeric, 4)::float8)
    from jsonb_array_elements(coalesce(p_days, '[]'::jsonb)) e
   where jsonb_typeof(e->1) = 'number'
   order by round((e->>1)::numeric, 4) desc, e->>0
   limit 1
$function$;
