CREATE OR REPLACE FUNCTION plants.minute_sums(p_plant bigint, p_from bigint, p_to bigint, p_kept jsonb DEFAULT NULL::jsonb)
 RETURNS TABLE(k bigint, pv double precision, load double precision, imp double precision, exp double precision, chg double precision, dischg double precision)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-747: the one sum of a plant's minutes, p_from up to p_to, on top of sums kept before
  -- (p_kept, the same names). Watt-minutes: / 60000 for kWh. k: how many minutes; null sums: none.
  -- No search_path and no security definer, so the callers' queries take it in (it is planned once, there)
  select coalesce(sum(x.k), 0)::bigint, sum(x.pv), sum(x.load), sum(x.imp), sum(x.exp), sum(x.chg), sum(x.dischg)
    from (select 1 as k, a.pv_w::double precision as pv, a.load_w::double precision as load, greatest(a.grid_w, 0)::double precision as imp,
                 greatest(-a.grid_w, 0)::double precision as exp, greatest(a.batt_w, 0)::double precision as chg, greatest(-a.batt_w, 0)::double precision as dischg
            from public.agg_minute a where a.plant_id = p_plant and a.ts >= p_from and a.ts < p_to
          union all
          select (p_kept->>'k')::int, (p_kept->>'pv')::float8, (p_kept->>'load')::float8, (p_kept->>'imp')::float8,
                 (p_kept->>'exp')::float8, (p_kept->>'chg')::float8, (p_kept->>'dischg')::float8 where p_kept is not null) x
$function$;
