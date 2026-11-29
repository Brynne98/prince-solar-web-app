CREATE OR REPLACE FUNCTION plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
 RETURNS TABLE(sn text, n double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with rec as (
    select coalesce(sum(greatest(coalesce(m.n, 0), coalesce(f.n, 0))), 0) as n
      from (select a.ts - a.ts % 300 as b, count(*)::double precision as n from public.agg_minute a
             where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut and a.source in ('plantfeed', 'invhistory')
             group by 1) m
      full join (select f.ts as b, (f.n - f.n_poller) * least(1.0, (p_cut - f.ts + 60) / 300.0) as n from public.agg_5m f
                  where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) f on f.b = m.b)
  select i.sn, own.n + rec.n
    from plants.inverter_info i
    cross join rec
    cross join lateral (
      select coalesce(sum(greatest(coalesce(m.n, 0), coalesce(f.n, 0))), 0) as n
        from (select r.ts - r.ts % 300 as b, count(*)::double precision as n from public.readings r
               where r.sn = i.sn and r.plant_id = p_plant and r.ts >= p_lo and r.ts <= p_cut group by 1) m
        full join (select f.ts as b, coalesce(f.n, 0) * least(1.0, (p_cut - f.ts + 60) / 300.0) as n from public.readings_5m f
                    where f.sn = i.sn and f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) f on f.b = m.b) own
   where i.plant_id = p_plant
$function$;
