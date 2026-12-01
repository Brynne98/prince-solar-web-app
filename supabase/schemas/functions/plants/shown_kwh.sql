CREATE OR REPLACE FUNCTION plants.shown_kwh(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case when abs(round(p::numeric, 1)) >= 1000 then round(p::numeric, -1) else round(p::numeric, 1) end::float8
$function$;
