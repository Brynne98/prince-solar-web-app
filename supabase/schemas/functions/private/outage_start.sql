CREATE OR REPLACE FUNCTION private.outage_start(p_plant bigint, p_seen bigint, p_after bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- One outage's start (SOLAR-816), for the Live tile (plants.now_build), the alert and email
  -- (email_plant_apply) and the bell (grid_notice_data). p_seen: a minute the grid was seen Off;
  -- p_after: a known On minute to read from (else 2 days back). since: the first Off minute after
  -- the last On; from: that last On, when it is over 3 min before since (the minutes between are
  -- not known: "went off between"). Null when no grid minute is known in the window.
  with m as (select g.ts, g.present from private.grid_minutes(p_plant, coalesce(p_after, p_seen - 172800), p_seen + 60) g),
  o as (select max(m.ts) filter (where m.present and m.ts <= p_seen) as on_ts, count(*) as n from m),
  f as (select min(m.ts) as off_ts from m, o where not m.present and m.ts > coalesce(o.on_ts, -1))
  select case when o.n > 0 then
    jsonb_build_object('since', coalesce(f.off_ts, p_seen))
    || case when o.on_ts is not null and coalesce(f.off_ts, p_seen) - o.on_ts > 180
            then jsonb_build_object('from', o.on_ts) else '{}'::jsonb end end
    from o, f
$function$;
