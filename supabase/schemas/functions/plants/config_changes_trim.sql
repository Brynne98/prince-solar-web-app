CREATE OR REPLACE FUNCTION plants.config_changes_trim()
 RETURNS integer
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  -- SOLAR-794: config changes over 364 days old go (private.retention_trim, daily); the plants part's own
  with d as (delete from public.config_changes c where c.changed_at < now() - interval '364 days' returning 1)
  select count(*)::integer from d
$function$;
