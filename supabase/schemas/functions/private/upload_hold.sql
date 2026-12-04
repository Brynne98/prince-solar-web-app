CREATE OR REPLACE FUNCTION private.upload_hold(p_plant bigint, p_to bigint)
 RETURNS TABLE(sn text, hold_s integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- How long a row of each inverter holds (SOLAR-785): loggers upload every 1, 2, 5, 10 minutes
  -- or other. Its usual upload gap, the median gap between its fresh uploads (device time) in the
  -- 2 days before p_to, gaps of 30 s to 1 h only (a longer one is an outage, not the pace), times
  -- 1.5 for a late upload. A row then holds to the next one, at most this long, so a real outage
  -- gap is not filled. Null with under 5 gaps: the caller falls back to toMinutes' HOLD_S, 360 s.
  select d.sn, case when count(*) >= 5 then round(1.5 * percentile_cont(0.5) within group (order by d.gap))::integer end
    from (select x.sn, x.dt - lag(x.dt) over (partition by x.sn order by x.dt) as gap
            from (select distinct r.sn, extract(epoch from r.device_time::timestamp)::bigint as dt
                    from public.readings r
                   where r.plant_id = p_plant
                     and r.ts >= p_to - 172800 and r.ts < p_to
                     and r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$') x) d
   where d.gap between 30 and 3600
   group by d.sn
$function$;
