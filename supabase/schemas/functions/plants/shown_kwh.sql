CREATE OR REPLACE FUNCTION plants.shown_kwh(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- to 0.1 first, then to 10 kWh, as energyParts does: 1004.95 is 1005.0, so 1,010 (1.01 MWh)
  select case when abs(round(p::numeric, 1)) >= 1000 then round(round(p::numeric, 1), -1) else round(p::numeric, 1) end::float8
$function$;
