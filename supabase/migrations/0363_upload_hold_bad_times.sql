-- SOLAR-785 follow-up: private.upload_hold cast readings.device_time to a timestamp after only a
-- pattern check, so an impossible time that fits the pattern ('2026-02-30 10:00:00',
-- '0000-00-00 00:00:00') threw 22008 and broke every caller (string kWh, live strings, grid
-- minutes, the battery sign check). Such rows are now skipped (pg_input_is_valid). Production had
-- none in 8 days (5 Dec 2026). Going back: upload_hold in 0360.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION private.upload_hold(p_plant bigint, p_to bigint, p_source text DEFAULT 'live'::text)
 RETURNS TABLE(sn text, hold_s integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- How long a row of each inverter holds, for every reader that turns rows into time (SOLAR-785):
  -- loggers upload every 1, 2, 5, 10 minutes or other, and some jitter (a 1-minute logger with a
  -- 6-minute gap now and then, or one switching between ~1 and ~2 minutes). The 95th percentile of
  -- its gaps in the 6 h before p_to (gaps of 30 s to 1 h; a longer one is an outage, not the pace),
  -- times 1.25 for a late one, kept to 120-900 s (a 30-s logger still fills its own minute; no hold
  -- reaches past the readers' 15-minute look back). 360 s (toMinutes' HOLD_S) with under 5 gaps.
  -- p_source: 'live', the gaps between fresh uploads (the readings' device times), for rows the
  -- poller writes; 'history', the gaps between the brand's history samples. A row then holds to the
  -- next one, at most this long, so a real outage gap is not filled.
  with g as (
    select x.sn, x.t - lag(x.t) over (partition by x.sn order by x.t) as gap
      from (select distinct r.sn, extract(epoch from r.device_time::timestamp)::bigint as t
              from public.readings r
             where p_source = 'live'
               and r.plant_id = p_plant and r.ts >= p_to - 21600 and r.ts < p_to
               and r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
               and pg_input_is_valid(r.device_time, 'timestamp')) x   -- '2026-02-30 ...' fits the pattern and would throw
    union all
    select h.sn, h.ts - lag(h.ts) over (partition by h.sn order by h.ts)
      from public.inverter_history h
     where p_source = 'history'
       and h.plant_id = p_plant and h.ts >= p_to - 21600 and h.ts < p_to
  ),
  m as (
    select g.sn, least(greatest(round(1.25 * percentile_cont(0.95) within group (order by g.gap)), 120), 900)::integer as hold_s
      from g where g.gap between 30 and 3600 group by g.sn having count(*) >= 5
  )
  select s.sn, coalesce((select m.hold_s from m where m.sn = s.sn), 360)
    from (select i.sn from plants.inverter_info i where i.plant_id = p_plant union select m.sn from m) s
$function$;

commit;
