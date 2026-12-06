-- SOLAR-818: off runs are the server's. public.api_grid_today adds offRuns (its off 5-minute slots
-- as [first, last] runs); public.api_inverter_history adds outRuns (slots where any inverter's
-- output was off: 0 Hz or its terminal under 50 V). The app draws them as given.
-- Going back: api_grid_today as 0391, api_inverter_history as 0371.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.api_grid_today(p_plant bigint DEFAULT NULL::bigint, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select public.my_plant(p_plant) as id),
  z as (
    select p.id, plants.tz(p.id) as tz
      from p
  ),
  lo as (
    select z.id, z.tz, extract(epoch from coalesce(p_date, (now() at time zone z.tz)::date)::timestamp at time zone z.tz)::bigint as t0,
           least(extract(epoch from (coalesce(p_date, (now() at time zone z.tz)::date) + 1)::timestamp at time zone z.tz)::bigint,
                 extract(epoch from now())::bigint + 60) as t1
      from z
  ),
  -- the day's 5-minute blocks (SOLAR-790 step 3): the plant's grid off seconds (plants.plant_5m, the
  -- grid rule's minutes as built) and its inverters' grid voltage (history summed into blocks has
  -- none). A block with a dead moment has its average pulled down: its live top stands in. A bucket
  -- by the local clock, as the day graph's slots (public.api_day): a repeated hour shares them
  o as (
    select x.b, bool_or(x.grid_off_s > 0) as off, sum(x.grid_off_s) as grid_off_s from (
      select (extract(hour from l.lt) * 12 + extract(minute from l.lt)::int / 5)::int as b, g.grid_off_s
        from lo join plants.plant_5m g on g.plant_id = lo.id and g.ts >= lo.t0 and g.ts < lo.t1
             cross join lateral (select public.local_ts_tz(g.ts, lo.tz) as lt) l
       where g.voted_s > 0) x
     group by x.b
  ),
  v as (
    select (extract(hour from l.lt) * 12 + extract(minute from l.lt)::int / 5)::int as b,
           avg(case when public.grid_live(k.grid_v_min) then k.grid_v_avg else k.grid_v_max end)
             filter (where public.grid_live(k.grid_v_max)) as volt
      from lo join plants.inverter_5m k on k.plant_id = lo.id and k.ts >= lo.t0 and k.ts < lo.t1
           cross join lateral (select public.local_ts_tz(k.ts, lo.tz) as lt) l
     group by 1
  )
  select jsonb_build_object(
    'buckets', coalesce((
      select jsonb_agg(jsonb_build_object(
               'i', coalesce(v.b, o.b),
               'v', round(v.volt::numeric, 1),
               'off', coalesce(o.off, false))
             order by coalesce(v.b, o.b))
        from v full join o on o.b = v.b), '[]'::jsonb),
    'offMinutes', (select round(coalesce(sum(o.grid_off_s), 0) / 60.0) from o),
    -- the off 5-minute slots as runs [first, last], the server's (SOLAR-818): the page draws them as given
    'offRuns', coalesce((select jsonb_agg(jsonb_build_array(q.a, q.z) order by q.a)
                           from (select min(r.b) as a, max(r.b) as z
                                   from (select o.b, o.b - row_number() over (order by o.b) as k from o where o.off) r
                                  group by r.k) q), '[]'::jsonb),
    'asOf', extract(epoch from now())::bigint                                    -- 0167
  )
$function$;

CREATE OR REPLACE FUNCTION public.api_inverter_history(p_date date DEFAULT NULL::date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  pz as (select public.plant_tz((select id from pl)) as tz),
  d as (select coalesce(p_date, public.today_tz((select tz from pz))) as day),
  -- the plant's day: 23 h at a clock change; a 25 h day keeps its first 24, the chart's 288 slots (SOLAR-794)
  lo as (select public.day_start_epoch_tz((select day from d), (select tz from pz)) as t0,
                least(public.day_start_epoch_tz((select day from d) + 1, (select tz from pz)),
                      public.day_start_epoch_tz((select day from d), (select tz from pz)) + 86400) as t1),
  raw as (
    select t.sn, ((t.ts - (select t0 from lo)) / 300)::int as bkt, t.ts, t.ac_c, t.dc_c, t.vac_v, t.fac_hz, t.grid_fac_hz
      from public.inverter_history t, lo
     where t.plant_id = (select id from pl) and t.ts >= lo.t0 and t.ts < lo.t1
  ),
  fromraw as (
    select sn, bkt, count(*)::int as n, count(dc_c)::int as dcn,
           max(ac_c) as ac, max(dc_c) as dc, min(dc_c) as dcmin,
           min(vac_v) as vmin, max(vac_v) as vmax,
           (array_agg(vac_v order by ts desc) filter (where vac_v is not null))[1] as v,
           min(fac_hz) as fmin, max(fac_hz) as fmax,
           min(grid_fac_hz) as gmin, max(grid_fac_hz) as gmax
      from raw group by sn, bkt
  ),
  b as (
    select * from fromraw
    union all
    select f.sn, ((f.ts - (select t0 from lo)) / 300)::int, f.n::int, case when f.dc_max is null then 0 else f.n::int end,
           f.ac_max, f.dc_max, f.dc_min, f.vac_min, f.vac_max, f.vac_last,
           f.fac_min, f.fac_max, f.gfac_min, f.gfac_max
      from public.inverter_history_5m f, lo
     where f.plant_id = (select id from pl) and f.ts >= lo.t0 and f.ts < lo.t1
       and not exists (select 1 from fromraw r
                        where r.sn = f.sn and r.bkt = ((f.ts - lo.t0) / 300)::int)
  ),
  sns as (
    select r.sn, coalesce(nullif(m.alias, ''), r.sn) as alias,
           -- a DC sensor that never moves is absent (the parents' read 25 C flat)
           (select sum(x.dcn) > 1 and min(x.dcmin) = max(x.dc) from b x where x.sn = r.sn) as dc_flat
      from (select distinct sn from b) r left join plants.meta_info m on m.sn = r.sn
  ),
  hot as (select plants.inv_hot() as h),
  -- each inverter's last temperature of the day, and whether it is hot (SOLAR-794: was the app's)
  nowt as (
    select distinct on (x.sn) x.sn, x.bkt, x.ac, case when not coalesce(s.dc_flat, false) then x.dc end as dc
      from b x join sns s on s.sn = x.sn where x.ac is not null order by x.sn, x.bkt desc
  ),
  -- the slots where any inverter's output was off, as runs [first, last] (SOLAR-818; was the app's)
  outs as (
    select distinct bkt from b where fmin < 10 or vmin < 50
  )
  select jsonb_build_object(
    'date', (select day from d)::text,
    'outRuns', coalesce((select jsonb_agg(jsonb_build_array(q.a, q.z) order by q.a)
                           from (select min(r.bkt) as a, max(r.bkt) as z
                                   from (select bkt, bkt - row_number() over (order by bkt) as k from outs where bkt between 0 and 287) r
                                  group by r.k) q), '[]'::jsonb),
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', s.sn, 'alias', s.alias,
        'dcFlat', s.dc_flat,
        'last', (select public._hm(max(bkt)) from b x where x.sn = s.sn),
        -- hot: the limits; temp.hot: the reading over its limit (AC first), else null
        'hot', (select h from hot),
        'temp', (select jsonb_build_object('ac', n.ac, 'dc', n.dc, 'at', n.bkt * 5,
                          'hot', case when n.ac > (h.h->>'ac')::float8 then n.ac when n.dc > (h.h->>'dc')::float8 then n.dc end)
                   from nowt n, hot h where n.sn = s.sn),
        -- the inverter's output off (an off-grid plant's): 0 Hz or its terminal under 50 V in the bucket
        'points', (select jsonb_agg(jsonb_build_object('time', public._hm(g.i),
                     'ac', x.ac, 'dc', x.dc, 'vmin', x.vmin, 'vmax', x.vmax, 'v', x.v,
                     'fmin', x.fmin, 'fmax', x.fmax, 'gmin', x.gmin, 'gmax', x.gmax,
                     'outOff', x.fmin < 10 or x.vmin < 50) order by g.i)
                     from generate_series(0, 287) g(i) left join b x on x.sn = s.sn and x.bkt = g.i)
      ) order by s.alias) from sns s), '[]'::jsonb))
$function$;

commit;
