CREATE OR REPLACE FUNCTION public.jobs_renew()
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- written only once 5 of the 20 minutes are used: a fresh row is only read, never locked
  insert into private.jobs_lease as l (until)
  select clock_timestamp() + interval '20 minutes'
   where not exists (select 1 from private.jobs_lease f where f.until >= clock_timestamp() + interval '15 minutes')
  on conflict (id) do update set until = excluded.until where l.until < clock_timestamp() + interval '15 minutes'
$function$;
