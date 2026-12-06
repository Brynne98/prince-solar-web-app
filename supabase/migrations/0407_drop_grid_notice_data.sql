-- SOLAR-838: since 0406 (SOLAR-835) the bell shows the outage times saved on each notice, so
-- nothing calls private.grid_notice_data. 0406 kept it for a bell call that began on the old
-- api_alerts during that release. outage_start again: only its comment changes (no bell caller).
-- Going back: grid_notice_data as 0389 left it, outage_start as 0400 did.

begin;
set local lock_timeout = '5s';

drop function private.grid_notice_data(bigint, text, jsonb);

CREATE OR REPLACE FUNCTION private.outage_start(p_plant bigint, p_seen bigint, p_after bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  -- One outage's start (SOLAR-816), for the Live tile (plants.now_build), the alert and email
  -- (email_plant_apply), which saves it on the notice the bell shows. p_seen: a minute the grid was seen Off.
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
  -- the first Off after it, a day a read too: grid_minutes reads old 5-minute rows only for a
  -- window of about a day (raw minutes are kept 8 days, SOLAR-790 step 4)
  lo := coalesce(on_ts + 1, hi);
  while off_ts is null and lo <= p_seen loop
    select min(g.ts) into off_ts
      from private.grid_minutes(p_plant, lo, least(lo + 86400, p_seen + 1)) g where not g.present;
    lo := lo + 86400;
  end loop;
  return jsonb_build_object('since', coalesce(off_ts, p_seen))
      || case when on_ts is not null and coalesce(off_ts, p_seen) - on_ts > 180
              then jsonb_build_object('from', on_ts) else '{}'::jsonb end;
end
$function$;

commit;
