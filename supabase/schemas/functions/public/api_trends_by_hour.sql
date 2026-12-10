CREATE OR REPLACE FUNCTION public.api_trends_by_hour(p_days integer DEFAULT 14, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- 'hours': one row per quarter hour (hour, minute, soc, days), Live's usual charge (SOLAR-905)
  select jsonb_build_object('days', least(p_days, 7),   -- what q_by_quarter reads (SOLAR-790 step 4)
    'hours', coalesce((select jsonb_agg(to_jsonb(h) order by h.hour, h.minute)
                         from public.q_by_quarter(public.my_plant(p_plant), p_days) h), '[]'::jsonb))
$function$;
