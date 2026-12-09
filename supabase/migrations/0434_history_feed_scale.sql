-- SOLAR-887: the history day step scales the plant feed against a day's own brand-history slots when
-- the day has no live ones (an offline plant's recent days gave up: "today's feed could not be read
-- to scale this day's").
--   public.q_day_agg   + p_source 'history': slots every inverter covers, read live or not, no plant block (sn '')
begin;

CREATE OR REPLACE FUNCTION public.q_day_agg(p_plant bigint, p_day date, p_source text DEFAULT NULL::text)
 RETURNS TABLE(hm text, pv_w numeric, load_w numeric, batt_w numeric, grid_w numeric, soc numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a day's 5-minute slots from the blocks (plants.block_slots; SOLAR-790 plan 3b), battery + = charging:
  -- the history day step scales the plant feed against them. p_source 'poller': only the slots read
  -- live (in part), not those of the brand's history alone, and only those where every inverter the
  -- plant has (plants.block_inverters) has a block: one inverter alone would scale the feed down.
  -- p_source 'history': the same, read live or not, without a plant block (sn '': the feed's rest,
  -- SOLAR-811, or minutes summed before): for a day not read live (SOLAR-887).
  -- The plant's day: 23 h at a clock change; a 25 h day keeps its first 24 (SOLAR-794)
  with z as (select plants.tz(p_plant) as tz),
  b as (select z.tz, x.lo, least(public.day_start_epoch_tz(p_day + 1, z.tz), x.lo + 86400) as hi
          from z, lateral (select public.day_start_epoch_tz(p_day, z.tz) as lo) x)
  select to_char(public.local_ts_tz(s.ts, b.tz), 'HH24:MI'),
         round(s.pv_w::numeric), round(s.load_w::numeric), round(s.batt_w::numeric),
         round(s.grid_w::numeric), round(s.soc::numeric)
    from b, plants.block_slots(p_plant, b.lo, b.hi) s
   where p_source is null or p_source not in ('poller', 'history')
      or ((case when p_source = 'poller' then not s.est
                else not exists (select 1 from plants.inverter_5m r where r.plant_id = p_plant and r.ts = s.ts and r.sn = '') end)
          and not exists (select 1 from plants.block_inverters(p_plant, s.ts, s.ts + 300) i
                           where not exists (select 1 from plants.inverter_5m k
                                              where k.plant_id = p_plant and k.ts = s.ts and k.sn = i.sn and k.covered_s > 0)))
   order by s.ts
$function$;


commit;
