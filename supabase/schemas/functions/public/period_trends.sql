CREATE OR REPLACE FUNCTION public.period_trends(p_plant bigint, p_from date, p_to date, p_prev_from date, p_prev_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select plants.figure_trends(array[c.pv, c.load, c.imp], array[p.pv, p.load, p.imp],
           (select g.tariff_import from public.plant_cfg(p_plant) g))
    from plants.period_figures(p_plant, p_from, p_to) c, plants.period_figures(p_plant, p_prev_from, p_prev_to) p
$function$;
