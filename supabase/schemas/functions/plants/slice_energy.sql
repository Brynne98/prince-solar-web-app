CREATE OR REPLACE FUNCTION plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint, OUT pv double precision, OUT load double precision, OUT imp double precision)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- the minutes; a five-minute row that holds more of them takes the place of the minutes in its
  -- five (whole watts come off whole watts, so nothing is lost; f_*: the rows'). plpgsql: the plan
  -- is kept between calls (SOLAR-746)
  select (coalesce(sum(z.pv), 0) + coalesce(sum(z.f_pv), 0)) / 60000, (coalesce(sum(z.load), 0) + coalesce(sum(z.f_load), 0)) / 60000,
         (coalesce(sum(z.imp), 0) + coalesce(sum(z.f_imp), 0)) / 60000 into pv, load, imp
    from (select s.pv, s.load, s.imp, null::double precision as f_pv, null::double precision as f_load, null::double precision as f_imp
            from plants.minute_sums(p_plant, p_lo, p_cut + 1) s
          union all
          select -s.pv, -s.load, -s.imp, f.pv_w_avg * x.n, f.load_w_avg * x.n, f.grid_in_w_avg * x.n
            from public.agg_5m f
            cross join lateral (select f.n * least(1.0, (p_cut - p_cut % 60 - f.ts + 60) / 300.0)::double precision as n) x
            cross join lateral plants.minute_sums(p_plant, f.ts, least(f.ts + 300, p_cut + 1)) s
           where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut and x.n > s.k) z;
end $function$;
