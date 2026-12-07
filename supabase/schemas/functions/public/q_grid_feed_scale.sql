CREATE OR REPLACE FUNCTION public.q_grid_feed_scale(p_plant bigint)
 RETURNS double precision
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
begin
  -- definer (SOLAR-790 plan 2): the history function calls it as service_role, which cannot read plants.inverter_5m
  -- SOLAR-742: plpgsql with one generic plan, so a run of builds plans it once: a SQL function's
  -- queries are planned at every call (Postgres 17), ~45 ms over the 39 day tables for 2 ms of work.
  -- The day tables are cut at run time (the bounds are parameters and now())
  return (
  -- the plant's inverters from its inverter list, each by its newest reading, however old (the last
  -- 2 days first, so the usual call opens 2 days of rows): a slave quiet for days still counts.
  -- Scale = inverters read / those with a grid counter. Null (the totals step waits) while a listed
  -- inverter has not read and the plant is new (no reading over 2 days old): on a fresh link the CT
  -- inverter often reads first, and x1 would bank a parallel plant's grid at half. Past 2 days an
  -- inverter that never reads (gone) no longer holds the totals up
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select coalesce(
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
                 and r.ts > extract(epoch from now())::bigint - 2 * 86400 order by r.ts desc limit 1),
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1),
             -- past the 8 days of minutes, its newest block with a counter (SOLAR-790 plan 2)
             (select r.grid_in_total from plants.inverter_5m r
               where r.plant_id = p_plant and r.sn = inv.sn and r.grid_in_total is not null
               order by r.ts desc limit 1)) as imp
      from inv
  ),
  n as (select count(*) as inv, count(x.imp) filter (where x.imp > 0) as ct, count(x.imp) as seen from x)
  -- SOLAR-742: the new-plant test only where it decides (an inverter unread and a CT seen), and as
  -- the plant's newest reading over 2 days old through its (plant_id, ts) index: as an exists, the
  -- function's generic plan read every old partition whole for a plant with none (~1.3 s a build,
  -- 40% of the minute builds over 3.5 s)
  select case when inv <= 1 then 1
              when seen < inv and ct > 0
                   and (select r.ts from public.readings r where r.plant_id = p_plant
                         and r.ts < extract(epoch from now())::bigint - 2 * 86400
                         order by r.plant_id, r.ts desc limit 1) is null
                   -- a plant back after 8+ silent days has its old readings in its blocks only: a block
                   -- read live over 2 days old (history's blocks are no reading of ours; SOLAR-790 plan 2)
                   and not exists (select 1 from plants.inverter_5m f where f.plant_id = p_plant and f.live_s > 0
                                      and f.ts < extract(epoch from now())::bigint - 2 * 86400) then null
              when ct > 0 then seen::double precision / ct
              when seen < inv then null   -- the unread one may hold the CT
              else 1 end
    from n);
end
$function$;
