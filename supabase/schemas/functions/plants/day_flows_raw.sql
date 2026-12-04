CREATE OR REPLACE FUNCTION plants.day_flows_raw(p_plant bigint, p_day date)
 RETURNS double precision[]
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- null: no minutes that day (plpgsql: the plan is kept between calls)
  return (select case when count(*) > 0 then array[coalesce(sum(f.pv_home), 0), coalesce(sum(f.pv_batt), 0), coalesce(sum(f.pv_grid), 0),
               coalesce(sum(f.batt_home), 0), coalesce(sum(f.batt_grid), 0), coalesce(sum(f.grid_home), 0),
               coalesce(sum(f.grid_batt), 0)]::double precision[] end
    from public.q_day_agg(p_plant, p_day, null) q
    cross join lateral (select greatest(0, coalesce(q.pv_w, 0))::float8 as pv, greatest(0, coalesce(q.load_w, 0))::float8 as load,
                               greatest(0, coalesce(q.batt_w, 0))::float8 as chg, greatest(0, -coalesce(q.batt_w, 0))::float8 as dis,
                               greatest(0, coalesce(q.grid_w, 0))::float8 as imp, greatest(0, -coalesce(q.grid_w, 0))::float8 as exp) v
    cross join lateral (select least(v.pv, v.load) as ph) a
    cross join lateral (select least(v.pv - a.ph, v.chg) as pb, least(v.load - a.ph, v.dis) as bh) b
    cross join lateral (select least(v.load - a.ph - b.bh, v.imp) as gh, least(v.pv - a.ph - b.pb, v.exp) as pg) c
    -- a slot's watts for the minutes it holds (row_n), not 5: a slot can hold fewer (SOLAR-785)
    cross join lateral (select q.row_n / 60000.0 as h) n
    cross join lateral (select a.ph * n.h as pv_home, b.pb * n.h as pv_batt, c.pg * n.h as pv_grid,
                               b.bh * n.h as batt_home, least(v.dis - b.bh, v.exp - c.pg) * n.h as batt_grid,
                               c.gh * n.h as grid_home, greatest(0, least(v.imp - c.gh, v.chg - b.pb)) * n.h as grid_batt) f);
end $function$;
