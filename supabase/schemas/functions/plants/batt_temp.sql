CREATE OR REPLACE FUNCTION plants.batt_temp(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- SOLAR-794: the one rule for a battery temperature worth showing or judging: over -40 C and
  -- under 100 C, else no reading (a shared pack's slaves read -100). Exactly 0 is none: the reader
  -- stores 0 when the brand leaves temp and bmsTemp out. No search_path, so it inlines
  select case when p > -40 and p < 100 and p <> 0 then p end
$function$;
