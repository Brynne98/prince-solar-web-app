CREATE OR REPLACE FUNCTION public.q_by_quarter(p_plant bigint, p_days integer DEFAULT 7)
 RETURNS TABLE(hour integer, minute integer, soc numeric, days bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- Live's usual charge (SOLAR-905; was q_by_hour, the mean over the clock hour): for each quarter
  -- hour of the plant's day, each whole day's mean charge in it, then the median of those days, so
  -- one cloudy day is one vote. At most 7 days, and only whole days count (all 24 hours seen). The
  -- plant's 5-minute slots (plants.block_slots, the blocks' one read), one sample each.
  with pz as (select public.plant_tz(p_plant) as tz),
  since as (select (extract(epoch from now())::bigint - least(p_days, 7) * 86400) as t),
  sl as (select (to_timestamp(k.ts) at time zone (select tz from pz)) as lt, k.soc
           from since, plants.block_slots(p_plant, since.t - since.t % 300, extract(epoch from now())::bigint) k
          where k.ts + 300 > since.t),   -- the slot the window starts in counts
  whole as (select sl.lt::date as d from sl group by 1 having count(distinct extract(hour from sl.lt)) >= 24),
  per_day as (
    select sl.lt::date as d, extract(hour from sl.lt)::int as h, (extract(minute from sl.lt)::int / 15) * 15 as m,
           avg(sl.soc) as s
      from sl
     where sl.lt::date in (select whole.d from whole) and sl.soc is not null
     group by 1, 2, 3
  )
  select per_day.h, per_day.m, round(percentile_cont(0.5) within group (order by per_day.s)::numeric), count(*)
    from per_day group by 1, 2 order by 1, 2
$function$;
