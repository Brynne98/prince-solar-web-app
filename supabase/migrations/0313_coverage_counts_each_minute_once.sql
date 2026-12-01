-- ============================================================================
-- 0313 — trend coverage counts each minute once (SOLAR-730).
--
-- plants.slice_coverage (0293) added the brand's refill minutes (agg_minute plantfeed/invhistory)
-- on top of every inverter's own minutes, even where the inverter had read that minute itself.
-- 495944 on 31 Oct: 1,440 own minutes + 211 refill minutes on the same minutes = 1,651 of 1,440,
-- so the 90% rule in plants.now_figures passed days it should not.
-- Now, per inverter and five minutes: own minutes, plus refill minutes only where that inverter
-- has no reading in the minute, capped at the minutes of the five that fall in the slice.
-- Own minute rows count distinct minutes. Grants unchanged (create or replace keeps them).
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
                          and r.ts >= a.ts - a.ts % 60 and r.ts < a.ts - a.ts % 60 + 60)
     group by 1, 2),
  frec as (
    select f.ts as b, greatest(f.n - greatest(coalesce(f.n_poller, 0), coalesce(o.n, 0)), 0)::double precision as n
      from public.agg_5m f
      left join (select o.b, max(greatest(o.mn, o.fn)) as n from own o group by 1) o on o.b = f.ts
     where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut),
  per as (
    select k.sn, least(greatest(coalesce(o.mn, 0), coalesce(o.fn, 0) * z.fr) + greatest(coalesce(m.n, 0), coalesce(f.n, 0) * z.fr),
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
