CREATE OR REPLACE FUNCTION plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint, OUT pv double precision, OUT load double precision, OUT imp double precision)
 RETURNS record
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with m as (
    select a.ts - a.ts % 300 as b, count(*)::double precision as n, sum(a.pv_w)::double precision as pv,
           sum(a.load_w)::double precision as load, sum(greatest(a.grid_w, 0))::double precision as imp
      from public.agg_minute a where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut group by 1),
  f as (
    select f.ts as b, f.n * k.k as n, f.pv_w_avg * f.n * k.k as pv, f.load_w_avg * f.n * k.k as load,
           f.grid_in_w_avg * f.n * k.k as imp
      from public.agg_5m f
      cross join lateral (select least(1.0, (p_cut - p_cut % 60 - f.ts + 60) / 300.0) as k) k
     where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut)
  select coalesce(sum(case when coalesce(f.n, 0) > coalesce(m.n, 0) then f.pv else m.pv end), 0) / 60000.0,
         coalesce(sum(case when coalesce(f.n, 0) > coalesce(m.n, 0) then f.load else m.load end), 0) / 60000.0,
         coalesce(sum(case when coalesce(f.n, 0) > coalesce(m.n, 0) then f.imp else m.imp end), 0) / 60000.0
    from m full join f on f.b = m.b
$function$;
