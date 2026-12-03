CREATE OR REPLACE FUNCTION private.jobs_on()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- no row (a database no function has reached yet): on
  select coalesce((select l.until > clock_timestamp() from private.jobs_lease l), true)
$function$;
