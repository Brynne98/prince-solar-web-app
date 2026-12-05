CREATE OR REPLACE FUNCTION public.where_it_went(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-800: a past day's Where it went as every card shows it (plants.day_shares): its row's flows
  -- and totals (public.day_row), else, before the plant's history, its flows from its readings and
  -- no totals (public.day_flows). Battery and Grid rows as the plant's answer has them (hasBattery,
  -- grid.kind), as the page does. Null for today, or a day with neither. Only for the caller's own
  -- plants (public.my_plant, inside day_row and day_flows).
  select plants.day_shares(coalesce(x.r->'flows', y.f), coalesce(x.r, '{}'::jsonb),
                           coalesce((a.answer->>'hasBattery')::boolean, true), coalesce(a.answer->'grid'->>'kind', '') <> 'off_grid')
    from (select public.day_row(p_plant, p_day) as r) x
    cross join lateral (select case when x.r is null then public.day_flows(p_plant, p_day) end as f) y
    left join plants.now a on a.plant = public.my_plant(p_plant)
   where x.r is not null or y.f is not null
$function$;
