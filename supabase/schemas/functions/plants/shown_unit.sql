CREATE OR REPLACE FUNCTION plants.shown_unit(p double precision[])
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- one unit for energy figures shown side by side (a period's cards, an email's tiles): MWh when any
  -- of them is shown in MWh (plants.shown_kwh, 10,000 kWh and up), else kWh (SOLAR-794, Brynne 5 Dec:
  -- "9.6 MWh" next to "10.7 MWh", never "9,585 kWh" next to it)
  select case when exists (select 1 from unnest(p) x where abs(plants.shown_kwh(x)) >= 10000) then 'MWh' else 'kWh' end
$function$;
