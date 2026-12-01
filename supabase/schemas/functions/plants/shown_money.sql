CREATE OR REPLACE FUNCTION plants.shown_money(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case when abs(p) >= 10000 then round(p::numeric, -2) else round(p::numeric) end::float8
$function$;
