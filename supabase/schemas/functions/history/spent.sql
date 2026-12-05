CREATE OR REPLACE FUNCTION history.spent(p_shard integer, p_reserved integer, p_calls integer, p_at timestamp with time zone, p_taken timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what a step really spent against what take reserved for it (a reservation covers the worst
  -- case, SOLAR-790 (d)). Ended in the minute it was taken: the difference, so most steps hand most
  -- of it back. Ended in a later minute: some calls may have been made in this one, so all it spent
  -- is counted here as well (the earlier minute keeps its reservation).
  with x as (
    select date_trunc('minute', p_at) as m, coalesce(p_shard, 0) as s,
           case when date_trunc('minute', p_at) = date_trunc('minute', p_taken) then p_calls - coalesce(p_reserved, 0)
                else p_calls end as d
     where p_calls is not null),
  u as (update history.calls hc set calls = greatest(hc.calls + x.d, 0) from x
         where hc.minute = x.m and hc.shard = x.s and x.d <> 0 returning 1)
  insert into history.calls as hc (minute, shard, calls)
  select x.m, x.s, x.d from x where x.d > 0 and not exists (select 1 from u)
  on conflict (minute, shard) do update set calls = hc.calls + excluded.calls
$function$;
