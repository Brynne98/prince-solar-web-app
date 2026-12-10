CREATE OR REPLACE FUNCTION public.q_by_quarter(p_plant bigint, p_days integer DEFAULT 7)
 RETURNS TABLE(hour integer, minute integer, soc numeric, days bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- Live's usual charge (SOLAR-905; was q_by_hour, the mean over the clock hour): for each quarter
  -- hour of the plant's day, each whole day's mean charge in it, then the median of those days, so
  -- one cloudy day is one vote. The last 7 whole local days, today not counted (at most 7; was a
  -- rolling 7 x 24 h, so 6 days, and today once its 23:00 hour had a reading); a day counts only with
  -- every clock hour it has seen. The plant's 5-minute slots (plants.block_slots, the blocks' one read).
  with pz as (select public.plant_tz(p_plant) as tz),
  today as (select (now() at time zone (select tz from pz))::date as d),
  win as (select extract(epoch from ((today.d - least(p_days, 7))::timestamp at time zone (select tz from pz)))::bigint as t0,
                 extract(epoch from (today.d::timestamp at time zone (select tz from pz)))::bigint as t1
            from today),
  sl as (select (to_timestamp(k.ts) at time zone (select tz from pz)) as lt, k.soc
           from win, plants.block_slots(p_plant, win.t0, win.t1) k),
  -- a 23-hour day (clocks forward) has 23 clock hours; a 25-hour one repeats an hour, so 24
  whole as (select sl.lt::date as d from sl group by 1
             having count(distinct extract(hour from sl.lt))
                    >= least(24, extract(epoch from ((sl.lt::date + 1)::timestamp at time zone (select tz from pz))
                                                  - (sl.lt::date::timestamp at time zone (select tz from pz))) / 3600)),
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
