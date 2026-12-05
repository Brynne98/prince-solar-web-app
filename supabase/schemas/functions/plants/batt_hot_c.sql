CREATE OR REPLACE FUNCTION plants.batt_hot_c()
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- SOLAR-808: the one battery-hot limit (C): plants.batt_temp_word judges by it, and the hot alert
  -- carries it (limitC) for its words. No search_path, so it inlines
  select 45::float8
$function$;
