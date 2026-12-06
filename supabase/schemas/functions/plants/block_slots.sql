CREATE OR REPLACE FUNCTION plants.block_slots(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, pv_w double precision, load_w double precision, batt_w double precision, grid_w double precision, soc double precision, est boolean, pv_max real, pv_max_ts bigint, load_max real, load_max_ts bigint, grid_max real, grid_max_ts bigint)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790 step 3: a plant's 5-minute slots that start in [p_from, p_to), as the day graph and the
  -- CSV show them, from the blocks (plants.block_rows, the one read). Each inverter's watts are its
  -- average over the seconds its block covers, the plant's their sum; battery + = charging. The grid
  -- from the plant's net grid (plants.plant_5m), as the figures. soc: the inverters' last charges'
  -- mean. est: no second of the slot read live (the brand's history only). The peaks: the slot's top
  -- moment with every inverter known, and when (plants.plant_5m); a slot without one (history summed
  -- into blocks) its average, at its start. A slot with nothing covered is not returned.
  -- No search_path and no security definer, so the callers' queries take it in
  -- A rest block (the plant feed's seconds no inverter covered, SOLAR-811) is time beside the
  -- inverters', not more power at once: the slot's watts are the inverters' (over the longest any of
  -- them covers) and the rest's, each by its seconds. soc: the inverters' when there are any
  with r as (
    select b.*, case when b.rest then b.covered_s else b.inv_s end::double precision as w,
           (coalesce(b.inv_s, 0) + coalesce(b.rest_s, 0))::double precision as d
      from (select b.*, max(b.covered_s) filter (where not b.rest) over (partition by b.ts) as inv_s,
                   sum(b.covered_s) filter (where b.rest) over (partition by b.ts) as rest_s
              from plants.block_rows(p_plant, p_from, p_to) b
             where b.covered_s > 0) b
  ),
  b as (
    select r.ts, sum(r.pv_wh * 3600.0 / r.covered_s * r.w / r.d) as pv_w, sum(r.load_wh * 3600.0 / r.covered_s * r.w / r.d) as load_w,
           sum((coalesce(r.chg_wh, 0) - coalesce(r.dis_wh, 0)) * 3600.0 / r.covered_s * r.w / r.d)
             filter (where r.chg_wh is not null or r.dis_wh is not null) as batt_w,
           coalesce(avg(r.soc_last) filter (where not r.rest), avg(r.soc_last)) as soc, coalesce(sum(r.live_s), 0) = 0 as est
      from r
     group by r.ts
  )
  select b.ts, b.pv_w, b.load_w, b.batt_w,
         (g.bought_wh - g.sold_wh) * 3600.0 / nullif(g.covered_s, 0), b.soc, b.est,
         coalesce(g.pv_max_w, b.pv_w::real), b.ts + case when g.pv_max_w is not null then g.pv_max_s else 0 end,
         coalesce(g.load_max_w, b.load_w::real), b.ts + case when g.load_max_w is not null then g.load_max_s else 0 end,
         coalesce(g.grid_max_w, ((g.bought_wh - g.sold_wh) * 3600.0 / nullif(g.covered_s, 0))::real),
         b.ts + case when g.grid_max_w is not null then g.grid_max_s else 0 end
    from b left join plants.plant_5m g on g.plant_id = p_plant and g.ts = b.ts
$function$;
