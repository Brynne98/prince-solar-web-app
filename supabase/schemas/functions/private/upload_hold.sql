CREATE OR REPLACE FUNCTION private.upload_hold(p_plant bigint, p_to bigint)
 RETURNS TABLE(sn text, hold_s integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- How long a row of each inverter holds, for every reader that turns rows into time (SOLAR-785):
  -- loggers upload every 1, 2, 5, 10 minutes or other, and some jitter (a 1-minute logger with a
  -- 6-minute gap now and then, or one switching between ~1 and ~2 minutes). The 95th percentile of
  -- its gaps between fresh uploads in the 6 h before p_to (gaps of 30 s to 1 h; a longer one is an
  -- outage, not the pace), times 1.25 for a late upload, kept to 120-900 s (a 30-s logger still fills
  -- its own minute; no hold reaches past the readers' 15-minute look back).
  -- Fresh uploads: the readings' device times; with under 5 such gaps, the brand's history samples
  -- (a plant read only from history); with neither, 360 s (toMinutes' HOLD_S). A row then holds to
  -- the next one, at most this long, so a real outage gap is not filled.
  with g as (
    select 1 as src, x.sn, x.t - lag(x.t) over (partition by x.sn order by x.t) as gap
      from (select distinct r.sn, extract(epoch from r.device_time::timestamp)::bigint as t
              from public.readings r
             where r.plant_id = p_plant and r.ts >= p_to - 21600 and r.ts < p_to
               and r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$') x
    union all
    select 2, h.sn, h.ts - lag(h.ts) over (partition by h.sn order by h.ts)
      from public.inverter_history h
     where h.plant_id = p_plant and h.ts >= p_to - 21600 and h.ts < p_to
  ),
  m as (
    select g.sn, g.src, count(*) as n, percentile_cont(0.95) within group (order by g.gap) as p95
      from g where g.gap between 30 and 3600 group by g.sn, g.src
  )
  select s.sn, coalesce((select least(greatest(round(1.25 * m.p95), 120), 900)::integer from m
                          where m.sn = s.sn and m.n >= 5 order by m.src limit 1), 360)
    from (select i.sn from plants.inverter_info i where i.plant_id = p_plant union select m.sn from m) s
$function$;
