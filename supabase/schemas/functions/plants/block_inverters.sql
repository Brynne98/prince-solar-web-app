CREATE OR REPLACE FUNCTION plants.block_inverters(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(blk bigint, sn text)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one rule for which inverters a plant has, per 5-minute block in [p_from, p_to)
  -- (plants.blocks_build, plants.minute_blocks): an inverter counts for a block inside one of its
  -- spans (plants.inverter_spans): from its first evidence's block to 2 days after its last (a
  -- silent one still holds the plant's grid open; one removed or replaced the same, then a ghost,
  -- SOLAR-555). The spans are written where the facts arise (plants.spans_seen: the poll's
  -- readings, the day step's samples), so a live build, a nightly rebuild and an import get the same
  -- answer. No search_path and no security definer, so the callers' queries take it in
  select distinct g.blk, s.sn
    from plants.inverter_spans s
   cross join lateral generate_series(greatest(s.from_ts, p_from - p_from % 300),
                                      least(s.last_ts + 2 * 86400, p_to - 1), 300) g(blk)
   where s.plant_id = p_plant
     and s.from_ts < p_to
     and s.last_ts + 2 * 86400 >= p_from - p_from % 300
$function$;
