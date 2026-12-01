CREATE OR REPLACE FUNCTION plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
 RETURNS TABLE(sn text, n double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with own as (
    select i.sn, x.b, sum(x.mn) as mn, sum(x.fn) as fn
      from plants.inverter_info i
      cross join lateral (
        select r.ts - r.ts % 300 as b, count(*)::double precision as mn, 0::double precision as fn
          from public.readings r
         where r.sn = i.sn and r.plant_id = p_plant and r.ts >= p_lo and r.ts <= p_cut group by 1
        union all
        select f.ts, 0, coalesce(f.n, 0) from public.readings_5m f
         where f.sn = i.sn and f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) x
     where i.plant_id = p_plant
     group by 1, 2),
  rec as (
    select coalesce(sum(greatest(coalesce(m.n, 0), coalesce(f.n, 0))), 0) as n
      from (select a.ts - a.ts % 300 as b, count(*)::double precision as n from public.agg_minute a
             where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut and a.source in ('plantfeed', 'invhistory')
             group by 1) m
      full join (select f.ts as b, greatest(f.n - greatest(coalesce(f.n_poller, 0), coalesce(o.n, 0)), 0)
                                   * least(1.0, (p_cut - p_cut % 60 - f.ts + 60) / 300.0) as n
                   from public.agg_5m f
                   left join (select o.b, max(greatest(o.mn, o.fn)) as n from own o group by 1) o on o.b = f.ts
                  where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) f on f.b = m.b)
  select i.sn, coalesce(sum(greatest(o.mn, o.fn * least(1.0, (p_cut - p_cut % 60 - o.b + 60) / 300.0))), 0) + rec.n
    from plants.inverter_info i
    cross join rec
    left join own o on o.sn = i.sn
   where i.plant_id = p_plant
   group by i.sn, rec.n
$function$;
