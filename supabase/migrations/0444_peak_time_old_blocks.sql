-- SOLAR-932: a day past the minute rows (~31 days) gave its peak W with no time. Blocks made from the
-- old 5-minute rows (every plant_5m row before 2026-10-11, the last on 2026-12-01) hold the slot's top
-- watts but not its second (pv_max_s, load_max_s, grid_max_s null), and block_slots added that null
-- to the slot's start. The one reader of those seconds now puts such a top at its slot's start, as
-- it already did for a slot with no top: the peak W and its time come from the same slot.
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
  -- into blocks) its average, at its start. A top stored with no time (blocks made from the old
  -- 5-minute rows, the last on 2026-12-01) is at its slot's start too (SOLAR-932). A slot with nothing
  -- covered is not returned.
  -- No search_path and no security definer, so the callers' queries take it in
  -- A slot with a rest block (the plant feed's share where not every inverter read, SOLAR-811): its
  -- energy over the time it covers, the longest inverter's and the seconds no inverter read (the rest's)
  with r as (
    select b.*, nullif(b.covered_s, 0) as cs from plants.block_rows(p_plant, p_from, p_to) b where b.covered_s > 0 or b.rest
  ),
  x as (
    select r.ts, case when bool_or(r.rest)
                      then nullif(least(300, coalesce(max(r.covered_s) filter (where not r.rest), 0)
                                             + coalesce(sum(r.covered_s) filter (where r.rest), 0)), 0) end as u
      from r group by r.ts
  ),
  b as (
    select r.ts,
           case when x.u is null then sum(r.pv_wh * 3600.0 / r.cs) else sum(r.pv_wh) * 3600.0 / x.u end as pv_w,
           case when x.u is null then sum(r.load_wh * 3600.0 / r.cs) else sum(r.load_wh) * 3600.0 / x.u end as load_w,
           case when x.u is null
                then sum((coalesce(r.chg_wh, 0) - coalesce(r.dis_wh, 0)) * 3600.0 / r.cs) filter (where r.chg_wh is not null or r.dis_wh is not null)
                else sum(coalesce(r.chg_wh, 0) - coalesce(r.dis_wh, 0)) filter (where r.chg_wh is not null or r.dis_wh is not null) * 3600.0 / x.u end as batt_w,
           coalesce(avg(r.soc_last) filter (where not r.rest), avg(r.soc_last)) as soc, coalesce(sum(r.live_s), 0) = 0 as est,
           x.u is not null as has_rest
      from r join x on x.ts = r.ts
     group by r.ts, x.u
  )
  -- (a slot with a rest block: its peak is never below its average, which the feed's minutes raise)
  select b.ts, b.pv_w, b.load_w, b.batt_w, y.grid_w, b.soc, b.est,
         coalesce(case when b.has_rest then greatest(g.pv_max_w, b.pv_w::real) else g.pv_max_w end, b.pv_w::real),
         b.ts + case when g.pv_max_w is not null and not (b.has_rest and coalesce(b.pv_w > g.pv_max_w, false)) then coalesce(g.pv_max_s, 0) else 0 end,
         coalesce(case when b.has_rest then greatest(g.load_max_w, b.load_w::real) else g.load_max_w end, b.load_w::real),
         b.ts + case when g.load_max_w is not null and not (b.has_rest and coalesce(b.load_w > g.load_max_w, false)) then coalesce(g.load_max_s, 0) else 0 end,
         coalesce(case when b.has_rest then greatest(g.grid_max_w, y.grid_w::real) else g.grid_max_w end, y.grid_w::real),
         b.ts + case when g.grid_max_w is not null and not (b.has_rest and coalesce(y.grid_w > g.grid_max_w, false)) then coalesce(g.grid_max_s, 0) else 0 end
    from b left join plants.plant_5m g on g.plant_id = p_plant and g.ts = b.ts
    cross join lateral (select (g.bought_wh - g.sold_wh) * 3600.0 / nullif(g.covered_s, 0) as grid_w) y
$function$;
