CREATE OR REPLACE FUNCTION plants.calls_since(p_day date)
 RETURNS TABLE(day date, kind text, calls bigint, failed bigint, ms bigint, ms_max integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- requests to the brands per day and type (a shared plant's count with their type), the same
  -- failures as calls_on
  select k.day, regexp_replace(k.kind, '^share:', ''), sum(k.calls)::bigint,
         coalesce(sum(k.calls) filter (where k.result in ('429', '403_throttle', '5xx', 'network', 'timeout')), 0)::bigint,
         sum(k.ms_total)::bigint, max(k.ms_max)
    from plants.brand_calls k where k.day >= p_day and k.brand <> ''
   group by 1, 2
$function$;
