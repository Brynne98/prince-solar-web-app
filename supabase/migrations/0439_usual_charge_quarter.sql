-- SOLAR-905: Live's "usually N%" is the median charge for the quarter hour it is now, not the mean
-- over the clock hour. Each of the last 7 whole local days (today not counted) gives its mean charge
-- in that quarter hour; the median of those days is the figure, so one cloudy day is one vote
-- (538820, 10 Dec: 11:00 mean 92, median 99; within 09:00-09:59 the charge moved 11 points). Was a
-- rolling 7 x 24 h: 6 whole days, and today once its 23:00 hour had a reading. A clock-change day
-- counts with its own number of clock hours (23 or 24 seen), not 24.
--   public.q_by_quarter (new): rows hour, minute (0/15/30/45), soc, days. Replaces q_by_hour.
--   public.api_trends_by_hour: same name and reply shape ('days', 'hours'); each row now a quarter
--     hour with a minute.
--   public.q_by_hour dropped (its one caller was api_trends_by_hour).
-- Going back: q_by_hour and api_trends_by_hour as 0414 left them, q_by_quarter dropped.

begin;
set local lock_timeout = '5s';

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

revoke all on function public.q_by_quarter(bigint, integer) from public, anon, authenticated;
grant execute on function public.q_by_quarter(bigint, integer) to service_role;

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

drop function public.q_by_hour(bigint, integer);

commit;
notify pgrst, 'reload schema';
