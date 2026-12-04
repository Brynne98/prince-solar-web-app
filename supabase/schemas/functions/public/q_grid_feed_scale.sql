CREATE OR REPLACE FUNCTION public.q_grid_feed_scale(p_plant bigint)
 RETURNS double precision
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- the plant's inverters from its inverter list, each by its newest reading, however old:
  -- a slave quiet for days still counts, and a new link waits for the first reading (null)
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  n as (
    select count(*) as inv,
           count(*) filter (where x.imp > 0) as ct,
           count(x.imp) as seen
      from inv
      left join lateral (
        select r.grid_import_total_kwh as imp from public.readings r
         where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
         order by r.ts desc limit 1) x on true
  )
  select case when inv <= 1 then 1
              when ct > 0 then inv::double precision / ct
              when seen < inv then null   -- the unread one may hold the CT
              else 1 end
    from n
$function$;
