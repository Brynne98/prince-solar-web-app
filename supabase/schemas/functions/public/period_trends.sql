CREATE OR REPLACE FUNCTION public.period_trends(p_plant bigint, p_from date, p_to date, p_prev_from date, p_prev_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-793: the one trend of finished days, for the app's week, month and year (plants.now_figures)
  -- and the emails: null unless every day of both spans has readings (plants.days_read)
  select case when r.c = p_to - p_from + 1 and r.p = p_prev_to - p_prev_from + 1 and r.c > 0 and r.p > 0
              then plants.figure_trends(array[c.pv, c.load, c.imp, c.exp], array[p.pv, p.load, p.imp, p.exp],
                     g.tariff_import, g.tariff_export) end
    from plants.period_figures(p_plant, p_from, p_to) c, plants.period_figures(p_plant, p_prev_from, p_prev_to) p,
         -- days with readings (plants.days_read, SOLAR-807)
         (select (select count(*) from plants.days_read(p_plant, p_from, p_to)) as c,
                 (select count(*) from plants.days_read(p_plant, p_prev_from, p_prev_to)) as p) r,
         public.plant_cfg(p_plant) g
$function$;
