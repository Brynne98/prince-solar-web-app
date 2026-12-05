CREATE OR REPLACE FUNCTION plants.day_ratios(p_load double precision, p_imp double precision, p_rate double precision, OUT saved double precision, OUT independence double precision)
 RETURNS record
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case when p_rate > 0 then plants.shown_money(greatest(l - i, 0) * p_rate) end,
         case when l > 0 then round(least(100, greatest(0, 100 * (1 - i / l)))::numeric, 1)::float8 end
    from (select coalesce(plants.shown_kwh(p_load), 0) as l, coalesce(plants.shown_kwh(p_imp), 0) as i) x
$function$;
