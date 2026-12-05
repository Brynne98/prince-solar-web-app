CREATE OR REPLACE FUNCTION public.q_grid_feed_scale(p_plant bigint)
 RETURNS double precision
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
               order by r.ts desc limit 1)) as imp
      from inv
  ),
  n as (select count(*) as inv, count(x.imp) filter (where x.imp > 0) as ct, count(x.imp) as seen from x)
  select case when inv <= 1 then 1
              when seen < inv and not exists (select 1 from public.readings r where r.plant_id = p_plant
                                               and r.ts < extract(epoch from now())::bigint - 2 * 86400) then null
              when ct > 0 then seen::double precision / ct
              when seen < inv then null   -- the unread one may hold the CT
              else 1 end
    from n
$function$;
