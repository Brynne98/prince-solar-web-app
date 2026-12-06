CREATE OR REPLACE FUNCTION public.q_by_hour(p_plant bigint, p_days integer DEFAULT 14)
 RETURNS TABLE(hour integer, soc numeric, samples bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with pz as (select public.plant_tz(p_plant) as tz),
  -- at most 7 days, and only whole days count. The plant's 5-minute slots (plants.block_slots, the
  -- blocks' one read: live minutes and history refills alike), one sample each (SOLAR-790 plan 3a:
  -- was the minutes of agg_minute). Charge only: the app shows nothing else from here, and the
  -- watts of 5-minute slots are not the per-minute figures the old fields meant
  since as (select (extract(epoch from now())::bigint - least(p_days, 7) * 86400) as t),
  sl as (select k.* from since, plants.block_slots(p_plant, since.t - since.t % 300, extract(epoch from now())::bigint) k
          where k.ts + 300 > since.t),   -- the slot the window starts in counts, as its minutes did
  day_stats as (
    select public.local_day_tz(ts, (select tz from pz)) as d, count(distinct public.local_hour_tz(ts, (select tz from pz))) as hours
      from sl group by 1
  )
  select public.local_hour_tz(ts, (select tz from pz)) as hour, round(avg(soc)::numeric) as soc, count(*) as samples
    from sl
   where public.local_day_tz(ts, (select tz from pz)) in (select d from day_stats where hours >= 24)
   group by 1 order by 1
$function$;
