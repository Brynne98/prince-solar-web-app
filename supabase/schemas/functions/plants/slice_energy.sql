CREATE OR REPLACE FUNCTION plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint, OUT pv double precision, OUT load double precision, OUT imp double precision)
 RETURNS record
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with m as (
    select a.ts - a.ts % 300 as b, sum(a.pv_w)::double precision as pv, sum(a.load_w)::double precision as load,
           sum(greatest(a.grid_w, 0))::double precision as imp
      from public.agg_minute a where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut group by 1),
  f as (
    select f.pv_w_avg * f.n * k.k as pv, f.load_w_avg * f.n * k.k as load, f.grid_in_w_avg * f.n * k.k as imp
      from public.agg_5m f
      cross join lateral (select least(1.0, (p_cut - f.ts + 60) / 300.0) as k) k
     where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut
       and not exists (select 1 from m where m.b = f.ts))
  select coalesce(sum(x.pv), 0) / 60000.0, coalesce(sum(x.load), 0) / 60000.0, coalesce(sum(x.imp), 0) / 60000.0
    from (select m.pv, m.load, m.imp from m union all select f.pv, f.load, f.imp from f) x
$function$;
