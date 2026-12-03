CREATE OR REPLACE FUNCTION plants.day_final(p_synced timestamp with time zone, p_ended timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- the brand's day row is the finished day's: synced after the day ended
  select coalesce(p_synced >= p_ended, false)
$function$;
