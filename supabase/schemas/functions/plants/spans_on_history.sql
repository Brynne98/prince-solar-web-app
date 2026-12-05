CREATE OR REPLACE FUNCTION plants.spans_on_history()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-790: the day step's samples (public.inverter_history, after each insert or update statement)
-- as evidence of their inverters (plants.spans_seen): samples with power or a grid vote only (a
-- failed inverter-day banks temperatures, which say nothing). Samples more than 2 days apart are
-- separate evidence. A day imported for a serial with no span reaching into that day starts at the
-- day's start (the plant's time), so a new plant's import, newest day first, counts the serial for
-- the whole day and the plant feed fills what it missed. On a day a span already reaches (an install
-- day, a refill, the hourly grid votes) samples count from their own time, so an inverter added at
-- noon does not count from midnight (re-check 10).
begin
  perform plants.spans_seen(z.plant_id, z.sn,
                            case when exists (select 1 from plants.inverter_spans s
                                               where s.plant_id = z.plant_id and s.sn = z.sn and s.from_ts < z.d1
                                                 and s.last_ts + 2 * 86400 >= z.d0)
                                 then z.t0 else z.d0 end,
                            z.t1)
     from (select y.plant_id, y.sn, y.isl, min(y.ts) as t0, max(y.ts) as t1,
                  public.day_start_epoch_tz(y.day, plants.tz(y.plant_id)) as d0,
                  public.day_start_epoch_tz(y.day + 1, plants.tz(y.plant_id)) as d1
             from (select x.*, (to_timestamp(min(x.ts) over (partition by x.plant_id, x.sn, x.isl)) at time zone plants.tz(x.plant_id))::date as day
                     from (select w.*, sum(w.brk) over (partition by w.plant_id, w.sn order by w.ts) as isl
                             from (select v.plant_id, v.sn, v.ts,
                                          case when v.prev is not null and v.ts - v.prev <= 2 * 86400 then 0 else 1 end as brk
                                     from (select n.plant_id, n.sn, n.ts, lag(n.ts) over (partition by n.plant_id, n.sn order by n.ts) as prev
                                             from new_rows n
                                            where n.plant_id is not null and coalesce(n.sn, '') <> ''
                                              and (n.pv_w is not null or n.load_w is not null or n.grid_w is not null or n.batt_w is not null
                                                   or n.grid_v is not null or n.grid_fac_hz is not null)) v) w) x) y
            group by y.plant_id, y.sn, y.isl, y.day) z
    order by z.plant_id, z.sn, z.isl;
  return null;
end $function$;
