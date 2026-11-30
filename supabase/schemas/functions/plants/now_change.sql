CREATE OR REPLACE FUNCTION plants.now_change(p_cur double precision, p_prev double precision)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- D4: % change, or the kWh (or money) change when the % is 200 or more or the base was 0;
  -- prev: the earlier figure (SOLAR-713)
  select case
    when p_prev = 0 and p_cur = 0 then jsonb_build_object('as', 'pct', 'pct', 0, 'delta', 0)
    when p_prev = 0 or abs((p_cur - p_prev) / p_prev) >= 2
      then jsonb_build_object('as', 'delta', 'pct', case when p_prev <> 0 then round((100 * (p_cur - p_prev) / p_prev)::numeric, 1) end,
                              'delta', round((p_cur - p_prev)::numeric, 2))
    else jsonb_build_object('as', 'pct', 'pct', round((100 * (p_cur - p_prev) / p_prev)::numeric, 1),
                            'delta', round((p_cur - p_prev)::numeric, 2)) end
  || jsonb_build_object('prev', round(p_prev::numeric, 2))
$function$;
