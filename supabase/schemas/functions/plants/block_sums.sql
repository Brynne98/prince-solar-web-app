CREATE OR REPLACE FUNCTION plants.block_sums(p_plant bigint, p_from bigint, p_to bigint, p_kept jsonb DEFAULT NULL::jsonb)
 RETURNS TABLE(k bigint, pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one sum of a plant's 5-minute blocks that start in [p_from, p_to), on top of sums
  -- kept before (p_kept, the same names). The open block is the builder's, to the latest reading.
  -- Watt-minutes (Wh x 60): / 60000 for kWh. Solar, home and battery from the inverter blocks as
  -- plants.block_rows reads them; bought and sold from the plant's net grid (plants.plant_5m). k: the minutes
  -- the inverter blocks cover, every inverter's added, a part minute up; null sums: none.
  -- No search_path and no security definer, so the callers' queries take it in (it is planned once, there)
  select coalesce(ceil(sum(x.k)), 0)::bigint, sum(x.pv), sum(x.load), sum(x.imp), sum(x.exp), sum(x.chg), sum(x.dischg)
    from (select b.covered_s / 60.0 as k, b.pv_wh * 60.0 as pv, b.load_wh * 60.0 as load, null::double precision as imp,
                 null::double precision as exp, b.chg_wh * 60.0 as chg, b.dis_wh * 60.0 as dischg
            from plants.block_rows(p_plant, p_from, p_to) b
          union all
          select 0, null, null, g.bought_wh * 60.0, g.sold_wh * 60.0, null, null
            from plants.plant_5m g where g.plant_id = p_plant and g.ts >= p_from and g.ts < p_to
          union all
          select (p_kept->>'k')::float8, (p_kept->>'pv')::float8, (p_kept->>'load')::float8, (p_kept->>'imp')::float8,
                 (p_kept->>'exp')::float8, (p_kept->>'chg')::float8, (p_kept->>'dischg')::float8 where p_kept is not null) x
$function$;
