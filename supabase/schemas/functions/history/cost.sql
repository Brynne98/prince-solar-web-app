CREATE OR REPLACE FUNCTION history.cost(p_kind text, p_plant bigint, p_grid_only boolean, p_full boolean)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the most a step can spend (SOLAR-790 (d)); history.spent hands back what it did not. A day step:
  -- per inverter the web call, then the official fallback (4 calls, 2 more for the strings when
  -- P-pv is empty), and the plant feed twice (the day, and today's for its scale). A call asked once
  -- more after a 5xx or a stale token (api.ts) is not reserved (about 0.1% of calls): spent counts it.
  select case p_kind
           when 'totals' then case when p_full then 17 else 4 end   -- nightly: 2 months, this year (and last in January)
           else greatest(1, (select count(*) from plants.inverter_info i where i.plant_id = p_plant))::integer
                * case when p_kind = 'minutes' then 7 when p_grid_only then 1 else 2 end
                + case when p_kind = 'minutes' then 2 else 0 end
         end
$function$;
