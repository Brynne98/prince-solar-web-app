CREATE OR REPLACE FUNCTION history.block_gap(p_plant bigint, p_day date, p_at timestamp with time zone DEFAULT now())
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-790: a day whose blocks miss over 5% of its time on any of the plant's inverters (the
  -- daily self-check's bar), up to 10 minutes ago. Time before the plant's first block is not
  -- judged (none yet: nothing is; converted plant-level blocks, sn = '', don't count): its history is
  -- converted from the old tables, not fetched again.
  -- Only inverters with a block within 2 days either side of the day: a replaced one is no hole; one
  -- back the morning after a dead day is.
  with b as (select greatest(public.day_start_epoch_tz(p_day, plants.tz(p_plant)),
                             -- from the plant's first span (plants.inverter_spans): the search skips the summed
                             -- history before it, which took ~250 ms a call and timed the check out (SOLAR-813)
                             least(coalesce((select min(k.ts) from plants.inverter_5m k where k.plant_id = p_plant and k.sn <> '' and k.covered_s > 0
                                               and k.ts >= coalesce((select min(s.from_ts) from plants.inverter_spans s where s.plant_id = p_plant), 0)), 9e18::bigint),
                                   -- a day step's samples with no blocks yet (its rebuild failed) are judged too
                                   coalesce((select min(h.ts) from public.inverter_history h
                                              where h.plant_id = p_plant and h.pv_w is not null
                                                and h.ts >= public.day_start_epoch_tz(p_day, plants.tz(p_plant))
                                                and h.ts < public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant))), 9e18::bigint))) as lo,
                    least(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)), extract(epoch from p_at)::bigint - 600) as hi)
  select exists (
    select 1 from b, plants.inverter_info i
     where i.plant_id = p_plant and b.hi - b.lo >= 1800
       and (exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.sn = i.sn
                      and k.ts >= b.lo - 2 * 86400 and k.ts < b.hi + 2 * 86400 and k.covered_s > 0)
            or exists (select 1 from public.inverter_history h where h.plant_id = p_plant and h.sn = i.sn
                        and h.ts >= b.lo and h.ts < b.hi and h.pv_w is not null))
       and coalesce((select sum(k.covered_s) from plants.inverter_5m k
                      where k.plant_id = p_plant and k.sn = i.sn and k.ts >= b.lo and k.ts < b.hi), 0) < 0.95 * (b.hi - b.lo))
$function$;
