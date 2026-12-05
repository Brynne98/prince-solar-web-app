CREATE OR REPLACE FUNCTION plants.batt_temp_word(p double precision)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- SOLAR-794: hot over 45 C, cold under 5 C, else null; the app, the alert and the hot-days count.
  -- No search_path, so it inlines
  select case when plants.batt_temp(p) > 45 then 'hot' when plants.batt_temp(p) < 5 then 'cold' end
$function$;
