-- SOLAR-905: Live's "usually N%" is the median charge for the quarter hour it is now, not the mean
-- over the clock hour. Each of the last 7 whole days gives its mean charge in that quarter hour; the
-- median of those days is the figure, so one cloudy day is one vote (538820, 10 Dec: 11:00 mean 92,
-- median 99; within 09:00-09:59 the charge moved 11 points).
--   public.q_by_quarter (new): rows hour, minute (0/15/30/45), soc, days. Replaces q_by_hour.
--   public.api_trends_by_hour: same name and reply shape ('days', 'hours'); each row now a quarter
--     hour with a minute. An app still open finds its hour's first quarter until it reloads.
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
