CREATE OR REPLACE FUNCTION private.upload_hold(p_plant bigint, p_to bigint, p_source text DEFAULT 'live'::text)
 RETURNS TABLE(sn text, hold_s integer, gaps integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- How long a row of each inverter holds, for every reader that turns rows into time (SOLAR-785):
  -- loggers upload every 1, 2, 5, 10 minutes or other, and some jitter (a 1-minute logger with a
  -- 6-minute gap now and then, or one switching between ~1 and ~2 minutes). The 95th percentile of
  -- its gaps in the 24 h before p_to (gaps of 30 s to 1 h; a longer one is an outage, not the pace),
  -- times 1.25 for a late one, kept to 120-900 s (a 30-s logger still fills its own minute; no hold
  -- reaches past the readers' 15-minute look back). Until 50 gaps are seen it is not learned: 360 s
  -- (toMinutes' HOLD_S), or more when the 2 or more gaps seen so far say so (a new 10-minute logger is
  -- not late between its uploads; SOLAR-790).
  -- Copied rows (a skipped minute repeats the last upload) share its device time, so only fresh
  -- uploads count; past the hold, time is not known.
  -- p_source: 'live', the gaps between fresh uploads (the readings' device times), for rows the
  -- poller writes; 'history', the gaps between the brand's history samples. A row then holds to the
  -- next one, at most this long, so a real outage gap is not filled. gaps: how many it was measured on.
  with g as (
    select x.sn, x.t - lag(x.t) over (partition by x.sn order by x.t) as gap
      from (select distinct r.sn, extract(epoch from private.device_ts(r.device_time))::bigint as t
              from public.readings r
             where p_source = 'live'
               and r.plant_id = p_plant and r.ts >= p_to - 86400 and r.ts < p_to
               and private.device_ts(r.device_time) is not null) x
    union all
    select h.sn, h.ts - lag(h.ts) over (partition by h.sn order by h.ts)
      from public.inverter_history h
     where p_source = 'history'
       and h.plant_id = p_plant and h.ts >= p_to - 86400 and h.ts < p_to
       -- the samples the blocks hold (plants.blocks_build hr): a temperature-only row is not a sample
       and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null
            or h.grid_v is not null or h.grid_fac_hz is not null)
  ),
  m as (
    select g.sn, least(greatest(round(1.25 * percentile_cont(0.95) within group (order by g.gap)), 120), 900)::integer as hold_s,
           count(*)::integer as n
      from g where g.gap between 30 and 3600 group by g.sn
  )
  select s.sn,
         coalesce((select case when m.n >= 50 then m.hold_s else greatest(m.hold_s, 360) end from m where m.sn = s.sn and m.n >= 2), 360),
         coalesce((select m.n from m where m.sn = s.sn), 0)
    from (select i.sn from plants.inverter_info i where i.plant_id = p_plant union select m.sn from m) s
$function$;
