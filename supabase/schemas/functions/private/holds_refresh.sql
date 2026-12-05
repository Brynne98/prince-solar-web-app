CREATE OR REPLACE FUNCTION private.holds_refresh(p_plant bigint, p_to bigint DEFAULT (EXTRACT(epoch FROM now()))::bigint)
 RETURNS integer
 LANGUAGE sql
 SET search_path TO ''
 SET lock_timeout TO '2s'
AS $function$
  -- SOLAR-790: a plant's holds worked out by the one rule (private.upload_hold, over the 24 h before
  -- p_to) and stored, so the readers of now do not work them out on every read. live_n: the live
  -- gaps it was measured on (under 50: not learned yet, so the poll refreshes it again in 10 minutes).
  -- Under 2 gaps in the 24 h (back after a silence, or no history samples) says nothing new: the hold
  -- it had is kept. Returns the rows written.
  with x as (
    select coalesce(l.sn, h.sn) as sn, l.hold_s as lh, coalesce(l.gaps, 0) as ln, h.hold_s as hh, coalesce(h.gaps, 0) as hn
      from private.upload_hold(p_plant, p_to, 'live') l
      full join private.upload_hold(p_plant, p_to, 'history') h on h.sn = l.sn
  ),
  u as (
    select x.sn,
           case when x.ln >= 2 or c.live_s is null then coalesce(x.lh, 360) else c.live_s end as live_s,
           case when x.hn >= 2 or c.history_s is null then coalesce(x.hh, 360) else c.history_s end as history_s,
           case when x.ln >= 2 or c.live_n is null then least(x.ln, 32767) else c.live_n end as live_n
      from x left join plants.inverter_holds c on c.plant_id = p_plant and c.sn = x.sn
  ),
  ins as (
    insert into plants.inverter_holds as o (plant_id, sn, live_s, history_s, live_n, at)
    select p_plant, u.sn, u.live_s, u.history_s, u.live_n, now() from u
    on conflict (plant_id, sn) do update
      set live_s = excluded.live_s, history_s = excluded.history_s, live_n = excluded.live_n, at = excluded.at
    returning 1)
  select count(*)::integer from ins
$function$;
