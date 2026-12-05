CREATE OR REPLACE FUNCTION private.outage_start(p_plant bigint, p_seen bigint, p_after bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  -- One outage's start (SOLAR-816), for the Live tile (plants.now_build), the alert and email
  -- (email_plant_apply) and the bell (grid_notice_data). p_seen: a minute the grid was seen Off.
  -- since: the first Off minute after the last On, at or before p_seen; from: that last On, when it
  -- is over 3 min before since (the minutes between are not known: "went off between"). Null when
  -- no grid minute is known. Read from p_after (now_build's last On), else the plant's last On
  -- before p_seen (plants.now), else 2 days back; when no On is found there (late Off minutes
  -- covered it), read again from 2 days back.
  back bigint := p_seen - 172800;
  lo bigint := coalesce(p_after, (select n.grid_on_at from plants.now n
                                    where n.plant = p_plant and n.grid_on_at between 1 and p_seen), back);
  on_ts bigint; off_ts bigint; k bigint;
begin
  loop
    with m as (select g.ts, g.present from private.grid_minutes(p_plant, lo, p_seen) g),
    o as (select max(m.ts) filter (where m.present) as on_ts, count(*) as k from m)
    select o.on_ts, o.k, (select min(m.ts) from m where not m.present and m.ts > coalesce(o.on_ts, -1))
      into on_ts, k, off_ts from o;
    exit when on_ts is not null or lo <= back;
    lo := back;
  end loop;
  if k = 0 then return null; end if;
  return jsonb_build_object('since', coalesce(off_ts, p_seen))
      || case when on_ts is not null and coalesce(off_ts, p_seen) - on_ts > 180
              then jsonb_build_object('from', on_ts) else '{}'::jsonb end;
end
$function$;
