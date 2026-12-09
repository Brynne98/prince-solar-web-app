CREATE OR REPLACE FUNCTION plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint, OUT pv double precision, OUT load double precision, OUT imp double precision, OUT exp double precision)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- the slice p_lo to p_cut's minute (with it) from the 5-minute blocks (SOLAR-790), kWh: the block
  -- the slice ends in counts for the part of it up to that minute's end. plpgsql: the plan is kept
  -- between calls (SOLAR-746)
  select coalesce(sum(b.pv * b.fr), 0) / 1000, coalesce(sum(b.load * b.fr), 0) / 1000, coalesce(sum(b.imp * b.fr), 0) / 1000,
         coalesce(sum(b.exp * b.fr), 0) / 1000
    into pv, load, imp, exp
    from (select x.pv, x.load, x.imp, x.exp, least(1.0, (p_cut - p_cut % 60 + 60 - x.ts) / 300.0)::double precision as fr
            from (select k.ts, k.pv_wh::float8 as pv, k.load_wh::float8 as load, null::float8 as imp, null::float8 as exp
                    from plants.block_rows(p_plant, p_lo, p_cut + 1) k
                  union all
                  select g.ts, null, null, g.bought_wh, g.sold_wh
                    from plants.plant_5m g where g.plant_id = p_plant and g.ts >= p_lo and g.ts <= p_cut) x) b;
end $function$;
