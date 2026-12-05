CREATE OR REPLACE FUNCTION public.q_day_agg(p_plant bigint, p_day date, p_source text DEFAULT NULL::text, p_peaks boolean DEFAULT false)
 RETURNS TABLE(hm text, pv_w numeric, load_w numeric, batt_w numeric, grid_w numeric, soc numeric, feed_n bigint, row_n bigint, pv_max real, pv_max_ts bigint, load_max real, load_max_ts bigint, grid_max real, grid_max_ts bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- a day's 5-minute slots: the minutes' averages, a 5-minute row where its minutes are gone.
  -- p_peaks: *_max, *_max_ts, the slot's top minute and when (the earliest of equals); a 5-minute
  -- row's own top at its start. The day's peaks come from these (api_day, SOLAR-717); the flows
  -- don't ask, and don't pay for them.
  with pz as (select public.plant_tz(p_plant) as tz),
  -- the plant's day: 23 h at a clock change; a 25 h day keeps its first 24, the day graph's 288 slots (SOLAR-794)
  b as (select x.lo, least(public.day_start_epoch_tz(p_day + 1, (select tz from pz)), x.lo + 86400) as hi
          from (select public.day_start_epoch_tz(p_day, (select tz from pz)) as lo) x),
  m as (
    select (a.ts - b.lo) / 300 as k,
           min(a.ts) as t,
           round(avg(a.pv_w)::numeric)   as pv_w,
           round(avg(a.load_w)::numeric) as load_w,
           round(avg(a.batt_w)::numeric) as batt_w,
           round(avg(a.grid_w)::numeric) as grid_w,
           round(avg(a.soc)::numeric)    as soc,
           sum(case when coalesce(a.source, 'poller') <> 'poller' then 1 else 0 end) as feed_n,
           count(*) as row_n,
           max(a.pv_w) filter (where p_peaks)::real as pv_max,
           (array_agg(a.ts order by a.pv_w desc nulls last, a.ts) filter (where p_peaks))[1] as pv_max_ts,
           max(a.load_w) filter (where p_peaks)::real as load_max,
           (array_agg(a.ts order by a.load_w desc nulls last, a.ts) filter (where p_peaks))[1] as load_max_ts,
           max(a.grid_w) filter (where p_peaks)::real as grid_max,
           (array_agg(a.ts order by a.grid_w desc nulls last, a.ts) filter (where p_peaks))[1] as grid_max_ts
      from public.agg_minute a, b
     where a.plant_id = p_plant
       and a.ts >= b.lo and a.ts < b.hi
       and (p_source is null or a.source = p_source)
     group by (a.ts - b.lo) / 300
  ),
  f as (
    select (f.ts - b.lo) / 300 as k, f.ts as t,
           round(f.pv_w_avg::numeric), round(f.load_w_avg::numeric), round(f.batt_w_avg::numeric),
           round(f.grid_w_avg::numeric), round(f.soc_avg::numeric),
           (f.n - f.n_poller)::bigint, f.n::bigint,
           case when p_peaks then f.pv_w_max end, f.ts, case when p_peaks then f.load_w_max end, f.ts,
           case when p_peaks then f.grid_w_max end, f.ts
      from public.agg_5m f, b
     where f.plant_id = p_plant
       and f.ts >= b.lo and f.ts < b.hi
       and p_source is null          -- a 5-minute row mixes sources; every caller passes null
       and not exists (select 1 from m where m.k = (f.ts - b.lo) / 300)
  )
  select to_char(public.local_ts_tz(x.t, (select tz from pz)), 'HH24:MI'),
         x.pv_w, x.load_w, x.batt_w, x.grid_w, x.soc, x.feed_n, x.row_n,
         x.pv_max, case when x.pv_max is not null then x.pv_max_ts end,
         x.load_max, case when x.load_max is not null then x.load_max_ts end,
         x.grid_max, case when x.grid_max is not null then x.grid_max_ts end
    from (select * from m union all select * from f) x
   order by x.t
$function$;
