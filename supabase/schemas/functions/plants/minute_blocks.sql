CREATE OR REPLACE FUNCTION plants.minute_blocks(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: plant minutes the brand gives only summed (the plant feed's refill in public.agg_minute)
-- as blocks of history stored summed (sn = '') and the plant's grid (plants.plant_5m), for each
-- 5-minute block [p_from, p_to) touches that the inverters' own blocks do not all cover as fully
-- (those are plants.blocks_build's, and win). As 2b converted the old tables: covered = the minutes,
-- energy = the minutes' watts / 60, the battery stored as the minutes have it, "+ = charging"
-- (plants.block_rows reads a summed block so, whatever the sign setting). A partial plant minute
-- counts for nothing. A summed block already there is never dropped here (converted history has no
-- minutes; the builder drops one once the inverters and the grid cover it). Returns the blocks written.
declare
  a bigint := p_from - p_from % 300;
  z bigint := p_to + (300 - p_to % 300) % 300;   -- whole blocks
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from then return 0; end if;
  -- the builder's lock: each would miss the other's uncommitted blocks
  perform pg_advisory_xact_lock(hashtext('plants.blocks'), hashtext(p_plant::text));
  with m as (
    -- a minute with no power reading covers nothing (left out below)
    select x.ts - x.ts % 300 as b, least(count(*), 5) * 60 as cov,
           least(count(x.grid_w), 5) * 60 as gcov,
           sum(x.pv_w) / 60.0 as pv, sum(x.load_w) / 60.0 as load,
           sum(greatest(x.grid_w, 0)) / 60.0 as gpos, sum(greatest(-x.grid_w, 0)) / 60.0 as gneg,
           sum(greatest(x.batt_w, 0)) / 60.0 as bpos, sum(greatest(-x.batt_w, 0)) / 60.0 as bneg,
           (array_agg(x.soc order by x.ts desc) filter (where x.soc is not null))[1] as soc
      from public.agg_minute x
     where x.plant_id = p_plant and x.ts >= a and x.ts < z and x.source is distinct from 'poller_partial'
       and (x.pv_w is not null or x.load_w is not null or x.grid_w is not null or x.batt_w is not null)
     group by 1),
  -- the plant's inverters per block (the one rule)
  inv as materialized (select x.blk, x.sn from plants.block_inverters(p_plant, a, z) x),
  own as (
    -- no summed block there, every one of the plant's inverters has its own block covering as much as
    -- the plant's minutes, and the builder's grid is known as long as the minutes' grid (plants.blocks_build's rule)
    select m.b as ts from m
     where not exists (select 1 from plants.inverter_5m o where o.plant_id = p_plant and o.ts = m.b and o.sn = '')
       and (select count(*) from inv i
             where i.blk = m.b
               and exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.ts = m.b and k.sn = i.sn and k.covered_s >= m.cov))
           >= greatest((select count(*) from inv i where i.blk = m.b), 1)
       and (m.gcov = 0 or exists (select 1 from plants.plant_5m g where g.plant_id = p_plant and g.ts = m.b and g.covered_s >= m.gcov))),
  ins as (
    insert into plants.inverter_5m as o (plant_id, ts, sn, covered_s, live_s, pv_wh, load_wh, grid_pos_wh, grid_neg_wh,
                                         batt_pos_wh, batt_neg_wh, soc_last, voted_s, grid_off_s)
    select p_plant, m.b, '', m.cov, 0, m.pv, m.load, m.gpos, m.gneg, m.bpos, m.bneg, m.soc, 0, 0
      from m where m.b not in (select ts from own)
    on conflict (plant_id, ts, sn) do update set
      covered_s = excluded.covered_s, pv_wh = excluded.pv_wh, load_wh = excluded.load_wh, grid_pos_wh = excluded.grid_pos_wh,
      grid_neg_wh = excluded.grid_neg_wh, batt_pos_wh = excluded.batt_pos_wh, batt_neg_wh = excluded.batt_neg_wh,
      soc_last = excluded.soc_last, built_at = now()
     -- fewer minutes than the block holds (a part refill over converted history) change nothing
     where excluded.covered_s >= o.covered_s
    returning o.ts),
  pins as (
    -- the grid of the summed blocks written, for the minutes with a grid reading
    insert into plants.plant_5m as o (plant_id, ts, covered_s, bought_wh, sold_wh, voted_s, grid_off_s)
    select p_plant, m.b, m.gcov, m.gpos, m.gneg, 0, 0
      from m join ins on ins.ts = m.b where m.gcov > 0
    on conflict (plant_id, ts) do update set
      covered_s = excluded.covered_s, bought_wh = excluded.bought_wh, sold_wh = excluded.sold_wh
     where excluded.covered_s >= o.covered_s)
  select count(*) into n from ins;
  return n;
end $function$;
