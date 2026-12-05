CREATE OR REPLACE FUNCTION plants.shown_money(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- as moneyText prints it (SOLAR-794), in steps: to the cent, then whole from 1,000, then to 100 from
  -- 10,000 (R12.3k)
  select case when abs(b) >= 10000 then round(b, -2) else b end::float8
    from (select case when abs(a) >= 1000 then round(a) else a end as b
            from (select round(p::numeric, 2) as a) x) y
$function$;
