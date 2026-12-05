CREATE OR REPLACE FUNCTION plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
 RETURNS TABLE(sn text, n double precision)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
begin
  -- each inverter's minutes in the slice p_lo to p_cut's minute (with it), from the 5-minute blocks'
  -- covered seconds (SOLAR-790); the block the slice ends in counts for the part of it up to that
  -- minute's end. A day stored only summed (sn = ''): every inverter has its covered seconds
  return query
  with c as (
    select k.sn, sum(k.covered_s * least(1.0, (p_cut - p_cut % 60 + 60 - k.ts) / 300.0)) / 60.0 as n
      from plants.block_rows(p_plant, p_lo, p_cut + 1) k
     group by k.sn)
  select i.sn, (coalesce((select c.n from c where c.sn = i.sn), 0) + coalesce((select c.n from c where c.sn = ''), 0))::double precision
    from plants.inverter_info i where i.plant_id = p_plant;
end $function$;
