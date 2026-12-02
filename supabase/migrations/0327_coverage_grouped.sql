-- SOLAR-746: plants.slice_coverage about three times cheaper for a day's slice, the same rows.
-- It matched each refilled minute with every reading the inverter has in the slice (the cost grew
-- with the square of the day) and, as a plain SQL function, was planned again at each call: 82% of
-- a plant's 5-minute work. Now everything is grouped by the minute, and plpgsql keeps the plan.

CREATE OR REPLACE FUNCTION plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
 RETURNS TABLE(sn text, n double precision)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
begin
  -- each inverter's minutes, per five minutes: its own, the brand's refill on top only for the
  -- minutes it lacks, never more than the minutes of the five that fall in the slice (SOLAR-730).
  -- plpgsql keeps the plan between calls, and everything is grouped, nothing joined row by row: the
  -- planner can't know how many minutes a slice holds, and matched each refill minute with every
  -- reading of the day (SOLAR-746)
  return query
  with mins as (
    -- own: read in the slice's own seconds; refill: the brand's, in a minute (the whole of it) the
    -- inverter has no reading in
    select x.sn, x.m, bool_or(x.own) as own, bool_or(x.refill) and not bool_or(x.read) as refill
      from (select r.sn, r.ts - r.ts % 60 as m, r.ts >= p_lo and r.ts <= p_cut as own, true as read, false as refill
              from public.readings r
             where r.plant_id = p_plant and r.ts >= p_lo - p_lo % 60 and r.ts < p_cut - p_cut % 60 + 60
            union all
            select i.sn, a.ts - a.ts % 60, false, false, true
              from public.agg_minute a, plants.inverter_info i
             where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut and a.source in ('plantfeed', 'invhistory')
               and i.plant_id = p_plant) x
     where x.sn in (select i.sn from plants.inverter_info i where i.plant_id = p_plant)
     group by 1, 2),
  fives as (
    -- mn, rn: its own and refilled minutes; fn: its five-minute row's; f_*: the plant's five-minute row
    select y.sn, y.b, sum(y.mn) as mn, sum(y.rn) as rn, sum(y.fn) as fn, max(y.f_n) as f_n, max(y.f_poller) as f_poller,
           max(y.f_refill) as f_refill, max(y.f_read) as f_read,
           max(greatest(sum(y.mn), sum(y.fn))) over (partition by y.b) as busiest,
           -- the part of the five minutes up to the slice's last minute
           least(1.0, (p_cut - p_cut % 60 - y.b + 60) / 300.0)::double precision as fr
      from (select m.sn, m.m - m.m % 300 as b, m.own::int as mn, m.refill::int as rn, 0 as fn, null::int as f_n, null::int as f_poller,
                   null::int as f_refill, null::double precision as f_read
              from mins m
            union all
            select f.sn, f.ts, 0, 0, f.n, null, null, null, null from public.readings_5m f
             where f.sn in (select i.sn from plants.inverter_info i where i.plant_id = p_plant)
               and f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut
            union all
            select i.sn, f.ts, 0, 0, 0, f.n, f.n_poller, f.n_refill, (f.refill_read->>i.sn)::double precision
              from public.agg_5m f, plants.inverter_info i
             where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut and i.plant_id = p_plant) y
     group by 1, 2)
  -- the brand's refill minutes of five as the rollup counted them, less the ones an inverter had
  -- read itself (SOLAR-732); a row rolled up before 0319 (n_refill null): the minutes neither the
  -- poller nor the busiest inverter account for
  select i.sn, coalesce(sum(least(greatest(v.mn, v.fn * v.fr)
                                  + greatest(v.rn, coalesce(case when v.f_refill is not null then greatest(v.f_refill - coalesce(v.f_read, 0), 0)
                                                                 else greatest(v.f_n - greatest(coalesce(v.f_poller, 0), v.busiest), 0) end, 0) * v.fr),
                                  5 * v.fr)), 0)
    from plants.inverter_info i left join fives v on v.sn = i.sn
   where i.plant_id = p_plant
   group by i.sn;
end $function$;
