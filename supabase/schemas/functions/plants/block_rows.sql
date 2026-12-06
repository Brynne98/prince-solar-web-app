CREATE OR REPLACE FUNCTION plants.block_rows(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, sn text, covered_s smallint, pv_wh real, load_wh real, chg_wh real, dis_wh real, live_s smallint, soc_last real, rest boolean)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one read of a plant's inverter blocks that start in [p_from, p_to), as every figure
  -- counts them. A block of history stored summed (sn = '', not rest) stands for the plant's whole 5
  -- minutes while it is there; the inverters' own blocks at that time wait (plants.blocks_build drops the
  -- summed block once every inverter covers as much). A rest block (sn = '', rest: the plant feed's
  -- seconds no inverter covered, SOLAR-811) is added to them. Battery in (chg) and out (dis): an
  -- inverter's block by the plant's sign setting; a summed block is stored "+ = charging" whatever the
  -- setting. live_s: the seconds read live (the rest the brand's history); soc_last: the block's last charge.
  -- No search_path and no security definer, so the callers' queries take it in
  select b.ts, b.sn, b.covered_s, b.pv_wh, b.load_wh,
         case when b.sn <> '' and o.pos_out then b.batt_neg_wh else b.batt_pos_wh end,
         case when b.sn <> '' and o.pos_out then b.batt_pos_wh else b.batt_neg_wh end,
         b.live_s, b.soc_last, b.rest
    from plants.inverter_5m b,
         (select coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging' as pos_out) o
   where b.plant_id = p_plant and b.ts >= p_from and b.ts < p_to
     and (b.sn = '' or not exists (select 1 from plants.inverter_5m x where x.plant_id = p_plant and x.ts = b.ts and x.sn = '' and not x.rest))
$function$;
