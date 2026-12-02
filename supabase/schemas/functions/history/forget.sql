CREATE OR REPLACE FUNCTION history.forget(p_plant bigint)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a plant nobody keeps (plants.purge): its imports, their accounts, days and totals
  delete from history.imports where plant = p_plant;
  delete from history.days where plant = p_plant;
  delete from history.totals where plant = p_plant;
$function$;
