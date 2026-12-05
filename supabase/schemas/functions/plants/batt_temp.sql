CREATE OR REPLACE FUNCTION plants.batt_temp(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-794: the one rule for a battery temperature worth showing or judging. 0 C or below is a
  -- missing sensor (a shared pack's slaves read -100, some firmware 0); 80 C or above is no reading
  select case when p > 0 and p < 80 then p end
$function$;
