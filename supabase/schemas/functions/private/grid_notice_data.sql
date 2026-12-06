CREATE OR REPLACE FUNCTION private.grid_notice_data(p_plant bigint, p_kind text, d jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case when p_kind in ('grid_down', 'grid_back') and p_plant is not null and d ? 'since'
    then coalesce((d - 'from') || private.outage_start(p_plant, (d->>'since')::bigint), d)
    else d end
$function$;
