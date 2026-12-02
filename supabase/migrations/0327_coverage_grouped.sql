-- SOLAR-746: plants.slice_coverage about four times cheaper for a day's slice, the same rows.
-- It matched each refilled minute with every reading the inverter has in the slice (the cost grew
-- with the square of the day) and, as a plain SQL function, was planned again at each call: 82% of
-- a plant's 5-minute work. Now it is one grouping by five minutes, and plpgsql keeps the plan.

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
  -- plpgsql keeps the plan between calls, and it is one grouping, nothing joined minute by minute: the
  -- planner can't know how many minutes a slice holds, and matched each refill minute with every
  -- reading of the day (SOLAR-746)
  return query
  with inv as materialized (select i.sn, row_number() over () as k from plants.inverter_info i where i.plant_id = p_plant),
  fives as (
    -- per five minutes and inverter (g: the five, times 1000, plus the inverter's number). The bits
    -- are the five's minutes. mn: read in the slice's own seconds; rn: refilled, the whole minute
    -- with no reading; fn: its five-minute row's; f_*: the plant's five-minute row
    select y.g, bit_count(bit_or(y.own)::bit(5)) as mn, bit_count((bit_or(y.refill) & ~bit_or(y.read))::bit(5)) as rn, sum(y.fn) as fn,
           max(y.f_n) as f_n, max(y.f_poller) as f_poller, max(y.f_refill) as f_refill, max(y.f_read) as f_read,
           max(greatest(bit_count(bit_or(y.own)::bit(5)), sum(y.fn))) over (partition by y.g / 1000) as busiest,
           -- the part of the five minutes up to the slice's last minute
           least(1.0, (p_cut - p_cut % 60 - y.g / 1000 * 300 + 60) / 300.0)::double precision as fr
      from (select r.ts / 300 * 1000 + i.k as g, case when r.ts >= p_lo and r.ts <= p_cut then 1 << (r.ts % 300 / 60)::int else 0 end as own,
                   1 << (r.ts % 300 / 60)::int as read, 0 as refill, 0 as fn,
                   null::int as f_n, null::int as f_poller, null::int as f_refill, null::double precision as f_read
              from public.readings r join inv i on i.sn = r.sn
             where r.plant_id = p_plant and r.ts >= p_lo - p_lo % 60 and r.ts < p_cut - p_cut % 60 + 60
            union all
            select a.ts / 300 * 1000 + i.k, 0, 0, 1 << (a.ts % 300 / 60)::int, 0, null, null, null, null
              from public.agg_minute a, inv i
             where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut and a.source in ('plantfeed', 'invhistory')
            union all
            select f.ts / 300 * 1000 + i.k, 0, 0, 0, f.n, null, null, null, null
              from public.readings_5m f join inv i on i.sn = f.sn
             where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut
            union all
            select f.ts / 300 * 1000 + i.k, 0, 0, 0, 0, f.n, f.n_poller, f.n_refill, (f.refill_read->>i.sn)::double precision
              from public.agg_5m f, inv i
             where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) y
     group by y.g)
  -- the brand's refill minutes of five as the rollup counted them, less the ones an inverter had
  -- read itself (SOLAR-732); a row rolled up before 0319 (n_refill null): the minutes neither the
  -- poller nor the busiest inverter account for
  select i.sn, coalesce(sum(least(greatest(v.mn, v.fn * v.fr)
                                  + greatest(v.rn, coalesce(case when v.f_refill is not null then greatest(v.f_refill - coalesce(v.f_read, 0), 0)
                                                                 else greatest(v.f_n - greatest(coalesce(v.f_poller, 0), v.busiest), 0) end, 0) * v.fr),
                                  5 * v.fr)), 0)
    from inv i left join fives v on v.g % 1000 = i.k
   group by i.sn;
end $function$;
