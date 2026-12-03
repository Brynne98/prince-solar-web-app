CREATE OR REPLACE FUNCTION billing.year_now(s billing.subscriptions, p_interval text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- a paid month moved to yearly: the year is paid now and starts at the payment, on a bigger
  -- plan (SOLAR-675) and on the same one (SOLAR-761). Yearly to monthly waits for the year's end.
  select coalesce(p_interval = 'year' and s.interval = 'month', false)
$function$;
