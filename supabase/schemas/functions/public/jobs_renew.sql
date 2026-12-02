CREATE OR REPLACE FUNCTION public.jobs_renew()
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- written only once 5 of the 20 minutes are used, so the reader's groups rarely meet on the row
  insert into private.jobs_lease as l (until) values (clock_timestamp() + interval '20 minutes')
  on conflict (id) do update set until = excluded.until where l.until < clock_timestamp() + interval '15 minutes'
$function$;
