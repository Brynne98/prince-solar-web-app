CREATE OR REPLACE FUNCTION plants.days_read(p_plant bigint, p_from date, p_to date)
 RETURNS SETOF plants.day_energy
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-807: a plant's day rows with readings, the one rule for the emails and the trends: figures,
  -- and some solar or use (a day of zeros is a vendor's filler for a day with none; a house always
  -- uses something)
  select e.* from plants.day_energy e
   where e.plant_id = p_plant and e.day between p_from and p_to and e.pv is not null and (e.pv > 0 or e.load > 0)
$function$;
