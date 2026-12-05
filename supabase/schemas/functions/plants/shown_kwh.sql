CREATE OR REPLACE FUNCTION plants.shown_kwh(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- as energyParts prints it (SOLAR-794), in steps: to 0.1, then whole from 1,000 kWh, then to 100 kWh
  -- from 10,000 (12.3 MWh). 999.96 is 1,000.0, so 1,000
  select case when abs(b) >= 10000 then round(b, -2) else b end::float8
    from (select case when abs(a) >= 1000 then round(a) else a end as b
            from (select round(p::numeric, 1) as a) x) y
$function$;
