CREATE OR REPLACE FUNCTION plants.period_figures(p_plant bigint, p_from date, p_to date)
 RETURNS TABLE(pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision, f double precision[], n integer)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-715: the one sum of a plant's days (plants.day_energy), from p_from to p_to. f: the seven
  -- flows (pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt); n: days with
  -- figures. Taken into the callers' queries, as plants.minute_sums is
  select coalesce(sum(e.pv), 0), coalesce(sum(e.load), 0), coalesce(sum(e.imp), 0), coalesce(sum(e.exp), 0),
         coalesce(sum(e.chg), 0), coalesce(sum(e.dischg), 0),
         array[coalesce(sum(e.pv_home), 0), coalesce(sum(e.pv_batt), 0), coalesce(sum(e.pv_grid), 0),
               coalesce(sum(e.batt_home), 0), coalesce(sum(e.batt_grid), 0), coalesce(sum(e.grid_home), 0),
               coalesce(sum(e.grid_batt), 0)]::double precision[],
         (count(*) filter (where e.pv is not null))::int
    from plants.day_energy e
   where e.plant_id = p_plant and e.day between p_from and p_to
$function$;
