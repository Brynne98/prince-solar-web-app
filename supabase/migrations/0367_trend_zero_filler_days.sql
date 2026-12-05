-- SOLAR-793 review (Sol): a day of zeros (no solar, no use) is a vendor's filler for a day with no
-- readings, as the emails always counted it (notify hasData). public.period_trends, the one trend of
-- finished days for the app's week, month and year and the emails, now needs every day of both spans
-- to have figures and some solar or use; before, a filler day counted as a day with figures.
-- Read time only; no stored row changes. Going back: period_trends in 0364.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.period_trends(p_plant bigint, p_from date, p_to date, p_prev_from date, p_prev_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-793: the one trend of finished days, for the app's week, month and year (plants.now_figures)
  -- and the emails: null unless every day of both spans has readings: figures, and some solar or use
  -- (a day of zeros is a vendor's filler for a day with none; a house always uses something)
  select case when r.c = p_to - p_from + 1 and r.p = p_prev_to - p_prev_from + 1 and r.c > 0 and r.p > 0
              then plants.figure_trends(array[c.pv, c.load, c.imp], array[p.pv, p.load, p.imp],
                     (select g.tariff_import from public.plant_cfg(p_plant) g)) end
    from plants.period_figures(p_plant, p_from, p_to) c, plants.period_figures(p_plant, p_prev_from, p_prev_to) p,
         (select count(*) filter (where e.day between p_from and p_to) as c,
                 count(*) filter (where e.day between p_prev_from and p_prev_to) as p
            from plants.day_energy e
           where e.plant_id = p_plant and (e.day between p_from and p_to or e.day between p_prev_from and p_prev_to)
             and e.pv is not null and (e.pv > 0 or e.load > 0)) r
$function$;

commit;
