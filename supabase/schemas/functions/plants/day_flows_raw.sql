CREATE OR REPLACE FUNCTION plants.day_flows_raw(p_plant bigint, p_day date)
 RETURNS double precision[]
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  lo bigint := public.day_start_epoch_tz(p_day, plants.tz(p_plant));
  hi bigint := public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
begin
  -- the day's flows, split per 5-minute block (SOLAR-790: the blocks; each inverter's battery in and
  -- out kept apart, the plant's net grid). kWh. null: no blocks that day (plpgsql: the plan is kept
  -- between calls). A rest block (SOLAR-811) counts with no seconds of its own: its energy is the share
  -- of inverters that did not read while others did
  return (select case when count(*) > 0 then array[coalesce(sum(f.pv_home), 0), coalesce(sum(f.pv_batt), 0), coalesce(sum(f.pv_grid), 0),
               coalesce(sum(f.batt_home), 0), coalesce(sum(f.batt_grid), 0), coalesce(sum(f.grid_home), 0),
               coalesce(sum(f.grid_batt), 0)]::double precision[] end
    from (select q.ts, sum(q.pv) as pv, sum(q.load) as load, sum(q.chg) as chg, sum(q.dis) as dis, sum(q.imp) as imp, sum(q.exp) as exp
            from (select b.ts, b.pv_wh as pv, b.load_wh as load, b.chg_wh as chg, b.dis_wh as dis, null::real as imp, null::real as exp
                    from plants.block_rows(p_plant, lo, hi) b where b.covered_s > 0 or b.rest
                  union all
                  select g.ts, null, null, null, null, g.bought_wh, g.sold_wh
                    from plants.plant_5m g where g.plant_id = p_plant and g.ts >= lo and g.ts < hi and g.covered_s > 0) q
           group by q.ts) s
    cross join lateral (select greatest(0, coalesce(s.pv, 0)) / 1000.0 as pv, greatest(0, coalesce(s.load, 0)) / 1000.0 as load,
                               greatest(0, coalesce(s.chg, 0)) / 1000.0 as chg, greatest(0, coalesce(s.dis, 0)) / 1000.0 as dis,
                               greatest(0, coalesce(s.imp, 0)) / 1000.0 as imp, greatest(0, coalesce(s.exp, 0)) / 1000.0 as exp) v
    cross join lateral (select least(v.pv, v.load) as ph) a
    cross join lateral (select least(v.pv - a.ph, v.chg) as pb, least(v.load - a.ph, v.dis) as bh) b
    cross join lateral (select least(v.load - a.ph - b.bh, v.imp) as gh, least(v.pv - a.ph - b.pb, v.exp) as pg) c
    cross join lateral (select a.ph as pv_home, b.pb as pv_batt, c.pg as pv_grid,
                               b.bh as batt_home, greatest(0, least(v.dis - b.bh, v.exp - c.pg)) as batt_grid,
                               c.gh as grid_home, greatest(0, least(v.imp - c.gh, v.chg - b.pb)) as grid_batt) f);
end $function$;
