CREATE OR REPLACE FUNCTION public.plant_days(p_plant bigint, p_from date, p_to date)
 RETURNS TABLE(period date, pv_kwh double precision, load_kwh double precision, imp_kwh double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the report emails' days (SOLAR-715): the screens' day rows (plants.day_energy), those with figures
  select e.day, e.pv, e.load, e.imp from plants.day_energy e
   where e.plant_id = p_plant and e.day between p_from and p_to and e.pv is not null
   order by e.day
$function$;
