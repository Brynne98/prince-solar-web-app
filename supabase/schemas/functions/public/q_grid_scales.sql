CREATE OR REPLACE FUNCTION public.q_grid_scales(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- {parts: [{from, scale}] by plant-local date, oldest first, now: q_grid_feed_scale (null while it
  -- does not know)}. A part's scale: its inverters over those of them with a CT (an inverter's newest
  -- grid import counter above 0, as q_grid_feed_scale tells one), 1 with none. A day no span covers
  -- starts no part. No span at all: one part, now's scale (1 while now is null).
  with tz as (select plants.tz(p_plant) as z),
  f as (select public.q_grid_feed_scale(p_plant) as s),
  sp as (
    select s.sn, (to_timestamp(s.from_ts) at time zone tz.z)::date as d0,
           (to_timestamp(s.last_ts + 2 * 86400) at time zone tz.z)::date as d1
      from plants.inverter_spans s, tz where s.plant_id = p_plant
  ),
  ct as (
    select x.sn, coalesce((select k.grid_in_total from plants.inverter_5m k
                            where k.plant_id = p_plant and k.sn = x.sn and k.grid_in_total is not null
                            order by k.ts desc limit 1), 0) > 0 as ct
      from (select distinct sp.sn from sp) x
  ),
  edge as (select sp.d0 as d from sp union select sp.d1 + 1 from sp),
  part as (
    select e.d, coalesce(count(distinct sp.sn)::double precision / nullif(count(distinct sp.sn) filter (where ct.ct), 0), 1) as scale
      from edge e join sp on sp.d0 <= e.d and sp.d1 >= e.d join ct on ct.sn = sp.sn, tz
     where e.d <= (now() at time zone tz.z)::date
     group by e.d
  ),
  -- a part only where the scale changes
  ch as (select p.d, p.scale, lag(p.scale) over (order by p.d) as prev from part p)
  select jsonb_build_object(
           'parts', coalesce((select jsonb_agg(jsonb_build_object('from', c.d, 'scale', c.scale) order by c.d)
                                from ch c where c.prev is distinct from c.scale),
                             jsonb_build_array(jsonb_build_object('from', null, 'scale', coalesce(f.s, 1)))),
           'now', f.s)
    from f
$function$;
