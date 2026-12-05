CREATE OR REPLACE FUNCTION public.period_trends(p_plant bigint, p_from date, p_to date, p_prev_from date, p_prev_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-793: the one trend of finished days, for the app's week, month and year (plants.now_figures)
  -- and the emails: null unless every day of both spans has figures
  select case when c.n = p_to - p_from + 1 and p.n = p_prev_to - p_prev_from + 1 and c.n > 0 and p.n > 0
              then plants.figure_trends(array[c.pv, c.load, c.imp], array[p.pv, p.load, p.imp],
                     (select g.tariff_import from public.plant_cfg(p_plant) g)) end
    from plants.period_figures(p_plant, p_from, p_to) c, plants.period_figures(p_plant, p_prev_from, p_prev_to) p
$function$;
