CREATE OR REPLACE FUNCTION public.day_row(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a past day's figures for the day on screen, from its row alone (SOLAR-715): the totals (null:
  -- none), the seven flows, measured. Only for the caller's own plants (public.my_plant).
  select jsonb_build_object('pv', round(e.pv::numeric, 4), 'load', round(e.load::numeric, 4), 'imp', round(e.imp::numeric, 4),
           'exp', round(e.exp::numeric, 4), 'chg', round(e.chg::numeric, 4), 'dischg', round(e.dischg::numeric, 4),
           'flows', jsonb_build_object(
             'pvHome', round(e.pv_home::numeric, 4), 'pvBatt', round(e.pv_batt::numeric, 4), 'pvGrid', round(e.pv_grid::numeric, 4),
             'battHome', round(e.batt_home::numeric, 4), 'battGrid', round(e.batt_grid::numeric, 4),
             'gridHome', round(e.grid_home::numeric, 4), 'gridBatt', round(e.grid_batt::numeric, 4)),
           'measured', e.measured)
    from plants.day_energy e
   where e.plant_id = public.my_plant(p_plant) and e.day = p_day
     and p_day < (now() at time zone plants.tz(e.plant_id))::date
$function$;
