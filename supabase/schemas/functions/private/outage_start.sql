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
  -- no grid minute is known. The last On is looked for from p_after (now_build's last On), else the
  -- plant's last On before p_seen (plants.now), at most a day back; with none there, a day further
  -- back each time (grid_minutes reads old 5-minute rows a day at a time), until a day with no minute.
  hint bigint := coalesce(nullif(p_after, 0), (select n.grid_on_at from plants.now n
                                                 where n.plant = p_plant and n.grid_on_at between 1 and p_seen));
  lo bigint := greatest(coalesce(hint, 0), p_seen - 86400);   -- at most a day a read
  hi bigint := p_seen + 1;
  on_ts bigint; off_ts bigint; k bigint; any_k boolean := false;
begin
  loop
    select max(g.ts) filter (where g.present), count(*) into on_ts, k
      from private.grid_minutes(p_plant, lo, hi) g;
    any_k := any_k or k > 0;
    exit when on_ts is not null or k = 0;
    hi := lo; lo := lo - 86400;
  end loop;
  if not any_k then return null; end if;
  select min(g.ts) into off_ts
    from private.grid_minutes(p_plant, coalesce(on_ts + 1, hi), p_seen + 1) g where not g.present;
  return jsonb_build_object('since', coalesce(off_ts, p_seen))
      || case when on_ts is not null and coalesce(off_ts, p_seen) - on_ts > 180
              then jsonb_build_object('from', on_ts) else '{}'::jsonb end;
end
$function$;
