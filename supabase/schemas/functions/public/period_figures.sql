CREATE OR REPLACE FUNCTION public.period_figures(p_plant bigint, p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the report emails' span (SOLAR-715): the screens' sum of the days (plants.period_figures) and
  -- their one saved and independence formula (plants.day_ratios), at the plant's rate now. kWh as
  -- shown, so the emails' changes compare printed figures (SOLAR-729).
  -- Independence 0 with no home use, as the emails print a number.
  -- SOLAR-800: the best solar day and the busiest home day, { day, kwh }, by the app's rule
  -- (plants.best_day), from the days with readings (solar or home above 0; a day of zeros is the
  -- brand's filler)
  select jsonb_build_object('made_kwh', plants.shown_kwh(f.pv), 'home_kwh', plants.shown_kwh(f.load),
           'import_kwh', plants.shown_kwh(f.imp), 'independence_pct', coalesce(r.independence, 0), 'saved_rand', r.saved,
           'best_day', (select plants.best_day(jsonb_agg(jsonb_build_array(e.day, e.pv))) from plants.day_energy e
                         where e.plant_id = p_plant and e.day between p_from and p_to and (e.pv > 0 or e.load > 0)),
           'busiest_day', (select plants.best_day(jsonb_agg(jsonb_build_array(e.day, e.load))) from plants.day_energy e
                            where e.plant_id = p_plant and e.day between p_from and p_to and (e.pv > 0 or e.load > 0)))
    from plants.period_figures(p_plant, p_from, p_to) f
    cross join lateral plants.day_ratios(f.load, f.imp,
      (select c.tariff_import from public.plant_cfg(p_plant) c)) r
$function$;
