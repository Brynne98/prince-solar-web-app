CREATE OR REPLACE FUNCTION plants.spans_on_readings()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: the poll's readings (public.readings, after each insert statement) as evidence of their
-- inverters (plants.spans_seen), dated as plants.blocks_build dates them: one per upload, so a read
-- whose upload time repeats the inverter's newest read kept, however old (a logger stuck on one
-- upload, Neon re-check 9; one back after days with its last upload cached, Sol re-check 10) is no
-- new evidence; the upload's time when within 30 min before the read or a minute after,
-- else the read (a wrong clock: re-check 10). Serials in sorted order, so two saves lock their spans
-- in the same order.
begin
  perform plants.spans_seen(x.plant_id, x.sn, min(x.t), max(x.t))
     from (select n.plant_id, n.sn,
                  case when d.dev between n.ts - 1800 and n.ts + 60 then d.dev else n.ts end as t
             from (select r.*, lag(r.ts) over w as prev_ts, lag(r.device_time) over w as prev_dt
                     from new_rows r
                    where r.plant_id is not null and coalesce(r.sn, '') <> ''
                   window w as (partition by r.plant_id, r.sn order by r.ts)) n
            cross join lateral (select extract(epoch from (private.device_ts(n.device_time) at time zone plants.tz(n.plant_id)))::bigint as dev) d
            where n.device_time is null
               or n.device_time is distinct from
                  -- the read before: in this save, else in the 2 days before (one partition or two),
                  -- else the newest kept (a bulk load looks up only each inverter's first row)
                  case when n.prev_ts is not null then n.prev_dt
                       else coalesce(
                              (select p.device_time from public.readings p
                                where p.sn = n.sn and p.plant_id = n.plant_id and p.ts < n.ts and p.ts >= n.ts - 2 * 86400
                                order by p.ts desc limit 1),
                              (select p.device_time from public.readings p
                                where p.sn = n.sn and p.plant_id = n.plant_id and p.ts < n.ts - 2 * 86400
                                order by p.ts desc limit 1)) end) x
    group by x.plant_id, x.sn
    order by x.plant_id, x.sn;
  return null;
end $function$;
