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
    -- past the 8 days of raw samples: the inverter's blocks (SOLAR-790 plan 2: plants.inverter_5m), a block
    -- with a temperature or the output side; n: one sample, its last volts the block's highest
    select f.sn, ((f.ts - (select t0 from lo)) / 300)::int, 1, case when f.dc_c_max is null then 0 else 1 end,
           f.ac_c_max, f.dc_c_max, f.dc_c_min, f.out_v_min, f.out_v_max, f.out_v_max,
           f.out_hz_min, f.out_hz_max, f.grid_hz_min, f.grid_hz_max
      from plants.inverter_5m f, lo
     where f.plant_id = (select id from pl) and f.ts >= lo.t0 and f.ts < lo.t1 and f.sn <> ''
       and (f.ac_c_max is not null or f.dc_c_max is not null or f.out_v_min is not null or f.out_hz_min is not null)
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
        -- whole degrees, as shown (SOLAR-802); hot and the warmest inverter judged on the reading
        'temp', (select jsonb_build_object('ac', round(n.ac::numeric), 'dc', round(n.dc::numeric), 'at', n.bkt * 5,
                          'warmest', n.sn = (select w.sn from nowt w order by w.ac desc, w.bkt desc, w.sn limit 1),
                          'hot', case when n.ac > (h.h->>'ac')::float8 then round(n.ac::numeric) when n.dc > (h.h->>'dc')::float8 then round(n.dc::numeric) end)
                   from nowt n, hot h where n.sn = s.sn),
        -- the inverter's output off (an off-grid plant's): 0 Hz or its terminal under 50 V in the bucket
        'points', (select jsonb_agg(jsonb_build_object('time', public._hm(g.i),
                     'ac', x.ac, 'dc', x.dc, 'vmin', x.vmin, 'vmax', x.vmax, 'v', x.v,
                     'fmin', x.fmin, 'fmax', x.fmax, 'gmin', x.gmin, 'gmax', x.gmax,
                     'outOff', x.fmin < 10 or x.vmin < 50) order by g.i)
                     from generate_series(0, 287) g(i) left join b x on x.sn = s.sn and x.bkt = g.i)
      ) order by s.alias) from sns s), '[]'::jsonb))
$function$;
