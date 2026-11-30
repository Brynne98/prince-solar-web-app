CREATE OR REPLACE FUNCTION plants.day_ratios(p_load double precision, p_imp double precision, p_rate double precision, OUT saved double precision, OUT independence double precision)
 RETURNS record
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case when p_rate > 0 then greatest(coalesce(p_load, 0) - coalesce(p_imp, 0), 0) * p_rate end,
         case when p_load > 0 then least(100, greatest(0, 100 * (1 - coalesce(p_imp, 0) / p_load))) end
$function$;
