CREATE OR REPLACE FUNCTION history.missing(p_id bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(ts bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with d as (select x.plant, x.day, x.import, plants.tz(x.plant) tz from history.days x where x.id = p_id),
  b as (
    select d.plant,
           case when d.import is null then greatest(public.day_start_epoch_tz(d.day, d.tz), (ceil(history.floor_ts(d.plant) / 60.0) * 60)::bigint)
                else public.day_start_epoch_tz(d.day, d.tz) end as lo,
           least(public.day_start_epoch_tz(d.day + 1, d.tz), extract(epoch from p_at)::bigint - 600) as hi
      from d)
  select g from b, generate_series(b.lo, b.hi - 60, 60) g
   where b.hi > b.lo and b.lo is not null
     -- SOLAR-790 plan 3b: a minute is held when its 5-minute slot has a block of any inverter, or the
     -- plant's own (sn ''): the day step fills the rest. An inverter's holes in a slot others cover are
     -- history.block_gap's (history.check_queue)
     and not exists (select 1 from plants.inverter_5m k where k.plant_id = b.plant and k.ts = g - g % 300 and k.covered_s > 0)
   order by g
$function$;
