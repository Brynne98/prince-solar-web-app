CREATE OR REPLACE FUNCTION plants.spans_evidence(p_plant bigint DEFAULT NULL::bigint, p_since bigint DEFAULT NULL::bigint)
 RETURNS TABLE(plant_id bigint, sn text, from_ts bigint, last_ts bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-790: the evidence kept, per inverter, as stretches split where nothing came for over 2 days
  -- (one plant, or all when p_plant is null): its blocks with time covered, its readings dated as
  -- plants.blocks_build dates them (one per upload: a read whose upload time repeats the one before
  -- is no new evidence; the upload's time when within 30 min before the read or a minute after, else
  -- the read) and its samples with power or a grid vote. With p_since: readings from then only (the
  -- read before each, however old, still tells a repeated upload time), no blocks or samples (the migration's
  -- catch-up). The spans' first fill, and what the triggers would have written (tests)
  with ev as (
    select k.plant_id, k.sn, k.ts as b from plants.inverter_5m k
     where p_since is null and k.sn <> '' and k.covered_s > 0 and (p_plant is null or k.plant_id = p_plant)
    union
    select r.plant_id, r.sn, t - t % 300
      from (select r.plant_id, r.sn, r.ts, r.device_time,
                   -- the read before; the first in a catch-up's window looks it up, however old
                   case when p_since is not null and lag(r.ts) over (partition by r.plant_id, r.sn order by r.ts) is null
                        then (select p.device_time from public.readings p
                               where p.sn = r.sn and p.plant_id = r.plant_id and p.ts < r.ts order by p.ts desc limit 1)
                        else lag(r.device_time) over (partition by r.plant_id, r.sn order by r.ts) end as prev,
                   extract(epoch from (private.device_ts(r.device_time) at time zone plants.tz(r.plant_id)))::bigint as dev
              from public.readings r
             where r.plant_id is not null and coalesce(r.sn, '') <> '' and (p_plant is null or r.plant_id = p_plant)
               and (p_since is null or r.ts >= p_since - 2 * 86400)) r
     cross join lateral (select case when r.dev between r.ts - 1800 and r.ts + 60 then r.dev else r.ts end as t) x
     where (r.device_time is null or r.device_time is distinct from r.prev) and (p_since is null or r.ts >= p_since)
    union
    select h.plant_id, h.sn, h.ts - h.ts % 300
      from public.inverter_history h
     where p_since is null and h.plant_id is not null and coalesce(h.sn, '') <> '' and (p_plant is null or h.plant_id = p_plant)
       and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null
            or h.grid_v is not null or h.grid_fac_hz is not null)),
  isl as (
    select e.*, sum(e.brk) over (partition by e.plant_id, e.sn order by e.b) as n
      from (select ev.*, case when ev.b - lag(ev.b) over (partition by ev.plant_id, ev.sn order by ev.b) <= 2 * 86400 then 0 else 1 end as brk
              from ev) e)
  select isl.plant_id, isl.sn, min(isl.b), max(isl.b) from isl group by isl.plant_id, isl.sn, isl.n
$function$;
