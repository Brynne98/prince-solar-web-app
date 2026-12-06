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
  -- a span counts from the first start within the 2 days before it that no span already covered:
  -- inverters linked together, or back after a plant-wide gap, often first read hours apart, and
  -- that is no change of set (a slave added while the plant reads, or new after a gap, keeps its own start)
  s0 as (select s.sn, s.from_ts, s.last_ts from plants.inverter_spans s where s.plant_id = p_plant),
  sp as (
    select s.sn, (to_timestamp(coalesce(
             (select min(o.from_ts) from s0 o
               where o.from_ts between s.from_ts - 2 * 86400 and s.from_ts
                 and not exists (select 1 from s0 c where c.from_ts < o.from_ts and c.last_ts + 2 * 86400 >= o.from_ts)
                 -- after a gap only an inverter the plant had before comes back early; a new one keeps its start
                 and (o.from_ts = (select min(f.from_ts) from s0 f)
                      or exists (select 1 from s0 b where b.sn = s.sn and b.from_ts < o.from_ts))),
             s.from_ts)) at time zone tz.z)::date as d0,
           (to_timestamp(s.last_ts + 2 * 86400) at time zone tz.z)::date as d1
      from s0 s, tz
  ),
  -- the counter as q_grid_feed_scale reads it (raw readings first: a fresh plant's blocks may not
  -- hold one yet), then the blocks
  ct as (
    select x.sn, coalesce(
             (select r.grid_import_total_kwh from public.readings r
               where r.plant_id = p_plant and r.sn = x.sn and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1),
             (select k.grid_in_total from plants.inverter_5m k
               where k.plant_id = p_plant and k.sn = x.sn and k.grid_in_total is not null
               order by k.ts desc limit 1), 0) > 0 as ct
      from (select distinct sp.sn from sp) x
  ),
  -- an inverter's end counts only when another inverter reads from it to 2 days on: inverters going
  -- quiet together (an outage) end hours apart, and that is a gap, no change of set
  edge as (
    select sp.d0 as d from sp
    union
    select e.d1 + 1 from sp e where exists (select 1 from sp o where o.d0 <= e.d1 + 1 and o.d1 >= e.d1 + 3)
  ),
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
