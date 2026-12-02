-- ============================================================================
-- 0322 — trend coverage reads only its slice's days (SOLAR-743, found under SOLAR-742).
--
-- plants.slice_coverage looked for each refill minute's own reading with bounds taken from the
-- agg_minute row only, so the planner hashed every kept day of the plant's readings (538820:
-- 55,499 rows, 0.2-2.9 s a trend). Since 0313 (1 Dec 20:04 SAST) plant-now ran up to 46 s every
-- 5 minutes holding the plant's lock, and poll_commit_v2 timed out on it. The slice's own bounds
-- as well: 12-25 ms, the same counts. Grants unchanged (create or replace keeps them).
-- ============================================================================

CREATE OR REPLACE FUNCTION plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
 RETURNS TABLE(sn text, n double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- each inverter's minutes, per five minutes: its own, the brand's refill on top only for the
  -- minutes it lacks, never more than the minutes of the five that fall in the slice (SOLAR-730)
  with own as (
    select i.sn, x.b, sum(x.mn) as mn, sum(x.fn) as fn
      from plants.inverter_info i
      cross join lateral (
        select r.ts - r.ts % 300 as b, count(distinct r.ts - r.ts % 60)::double precision as mn, 0::double precision as fn
          from public.readings r
         where r.sn = i.sn and r.plant_id = p_plant and r.ts >= p_lo and r.ts <= p_cut group by 1
        union all
        select f.ts, 0, coalesce(f.n, 0) from public.readings_5m f
         where f.sn = i.sn and f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) x
     where i.plant_id = p_plant
     group by 1, 2),
  mrec as (
    select i.sn, a.ts - a.ts % 300 as b, count(distinct a.ts - a.ts % 60)::double precision as n
      from plants.inverter_info i
      join public.agg_minute a on a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut and a.source in ('plantfeed', 'invhistory')
     where i.plant_id = p_plant
       and not exists (select 1 from public.readings r
                        where r.sn = i.sn and r.plant_id = p_plant
                          -- the slice's own bounds as well, so only its days' readings are read: a
                          -- bound from the outer row alone read every day kept (SOLAR-743)
                          and r.ts >= p_lo - p_lo % 60 and r.ts < p_cut - p_cut % 60 + 60
                          and r.ts >= a.ts - a.ts % 60 and r.ts < a.ts - a.ts % 60 + 60)
     group by 1, 2),
  -- the brand's refill minutes of five as the rollup counted them, less the ones an inverter had
  -- read itself (SOLAR-732); a row rolled up before 0319 (n_refill null): the minutes neither the
  -- poller nor the busiest inverter account for
  frec as (
    select f.ts as b, f.refill_read as rr, f.n_refill is not null as exact,
           coalesce(f.n_refill, greatest(f.n - greatest(coalesce(f.n_poller, 0), coalesce(o.n, 0)), 0))::double precision as n
      from public.agg_5m f
      left join (select o.b, max(greatest(o.mn, o.fn)) as n from own o group by 1) o on o.b = f.ts
     where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut),
  per as (
    select k.sn, least(greatest(coalesce(o.mn, 0), coalesce(o.fn, 0) * z.fr)
                       + greatest(coalesce(m.n, 0), coalesce(case when f.exact then greatest(f.n - coalesce((f.rr->>k.sn)::double precision, 0), 0)
                                                                  else f.n end, 0) * z.fr),
                       5 * z.fr) as n
      from (select o.sn, o.b from own o
            union select m.sn, m.b from mrec m
            union select i.sn, f.b from frec f cross join plants.inverter_info i where i.plant_id = p_plant and f.n > 0) k
      left join own o on o.sn = k.sn and o.b = k.b
      left join mrec m on m.sn = k.sn and m.b = k.b
      left join frec f on f.b = k.b
      -- the part of the five minutes up to the slice's last minute
      cross join lateral (select least(1.0, (p_cut - p_cut % 60 - k.b + 60) / 300.0) as fr) z)
  select i.sn, coalesce(sum(p.n), 0)
    from plants.inverter_info i
    left join per p on p.sn = i.sn
   where i.plant_id = p_plant
   group by i.sn
$function$;
