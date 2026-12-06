CREATE OR REPLACE FUNCTION plants.minute_blocks(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790, SOLAR-811: plant minutes the brand gives only summed (the plant feed's refill in
-- public.agg_minute) into the blocks of each 5-minute block [p_from, p_to) touches. plants.blocks_build
-- makes them, beside the inverters' own: a rest block (sn = '', rest) of the seconds no inverter of
-- the plant covers, and its grid in plants.plant_5m. One build per run of blocks with feed minutes, so
-- a day's refill of a few gaps does not rebuild the whole day. Returns the rest blocks there after it.
declare
  a bigint := p_from - p_from % 300;
  z bigint := p_to + (300 - p_to % 300) % 300;   -- whole blocks
  r record;
  n int;
begin
  if p_from is null or p_to is null or p_to <= p_from then return 0; end if;
  for r in
    select min(x.blk) as lo, max(x.blk) + 300 as hi
      from (select y.blk, y.blk - 300 * row_number() over (order by y.blk) as run
              from (select f.ts - f.ts % 300 as blk from public.agg_minute f
                     where f.plant_id = p_plant and f.ts >= a and f.ts < z and f.source = 'plantfeed'
                    -- and a rest block whose minutes went
                    union select o.ts from plants.inverter_5m o
                     where o.plant_id = p_plant and o.sn = '' and o.rest and o.ts >= a and o.ts < z) y) x
     group by x.run order by 1
  loop
    perform plants.blocks_build(p_plant, r.lo, r.hi);
  end loop;
  select count(*) into n from plants.inverter_5m o where o.plant_id = p_plant and o.sn = '' and o.rest and o.ts >= a and o.ts < z;
  return n;
end $function$;
