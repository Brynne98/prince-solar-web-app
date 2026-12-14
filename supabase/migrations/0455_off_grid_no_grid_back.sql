-- SOLAR-1009: a plant marked off-grid (or "Uses the grid" off) after its Grid off went out still got
-- Grid back (email, push, bell) when the grid returned: the back branch had no off-grid check, and
-- nothing cleared grid_off_key. Now the back branch drops the key and sends nothing when the owner's
-- saved answer says off-grid (plant_config: features_source 'user', has_grid false; read there, not
-- from plants.now, which a save can leave due for a while). Normal plants unchanged.
-- Going back: email_plant_apply as 0448 left it.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION private.email_plant_apply(p_plant bigint, p_ts bigint, f jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  s private.plant_alert_state;
  present boolean := (f->>'present')::boolean;
  dev bigint := (f->>'dev')::bigint;
  temp numeric := (f->>'temp')::numeric;
  spread numeric := (f->>'spread')::numeric;
  k text;
  off jsonb;                                                                     -- 0164
  lvl int;                                                                       -- SOLAR-862
  reserve double precision;
  soc int;
begin
  insert into private.plant_alert_state (plant_id) values (p_plant) on conflict do nothing;
  select * into s from private.plant_alert_state where plant_id = p_plant for update;
  if s.stepped_ts is not null and p_ts <= s.stepped_ts then return; end if;

  -- Grid. Unknown minutes (no voltage reported) are skipped. Off and back each on the first
  -- known minute that says so (SOLAR-727; was 3 minutes off, 5 back).
  if present is not null then
    if present is distinct from s.grid_run_on then
      s.grid_run_on := present; s.grid_run_n := 1; s.grid_run_start := p_ts;
    else
      s.grid_run_n := s.grid_run_n + 1;
    end if;
    if s.grid_on is distinct from s.grid_run_on
       and s.grid_run_n >= 1 then
      if s.grid_on is null then
        null;                                       -- first state seen: taken silently
      elsif not s.grid_run_on then
        -- G4 (SOLAR-705): never for an off-grid plant, or one with "Uses the grid" off
        if not exists (select 1 from plants.now n where n.plant = p_plant
                        and (n.answer->'grid'->>'kind' = 'off_grid' or n.answer->'grid'->>'uses' = 'false')) then
          k := 'grid_down:' || p_plant || ':' || s.grid_run_start;
          off := coalesce(private.outage_start(p_plant, s.grid_run_start),          -- SOLAR-816
                        jsonb_build_object('since', s.grid_run_start));
          perform private.email_enqueue_plant(p_plant, 'grid_down', k, off || jsonb_build_object(   -- 0164
            'chargePct', public.soc_at(p_plant, p_ts)));
          s.grid_off_key := k;
          s.grid_run_start := (off->>'since')::bigint;                                 -- 0164: grid back counts from here
        end if;
      elsif s.grid_off_key is not null and exists (select 1 from public.plant_config c where c.plant_id = p_plant
                        and c.features_source = 'user' and c.has_grid is false) then
        -- SOLAR-1009: the owner said off-grid since its Grid off: no Grid back. The saved answer itself
        -- (plants.now_build's "uses"), not plants.now, which a save can leave due for a while
        s.grid_off_key := null;
      elsif s.grid_off_key is not null then
        -- SOLAR-835: since and from saved here, so the bell shows them as sent (it worked them out on every
        -- read); the bell shows its Grid off with these too, so Off minutes that landed late move both,
        -- from the minute the outage was seen (the number in its Grid off's key), as 0406 did for older ones
        off := private.outage_start(p_plant, coalesce(substring(s.grid_off_key from '^grid_down:[0-9]+:([0-9]+)$')::bigint, s.grid_since));  -- SOLAR-816
        -- with no grid minute known: the start its Grid off saved, else the one seen then
        perform private.email_enqueue_plant(p_plant, 'grid_back', 'grid_back:' || p_plant || ':' || split_part(s.grid_off_key, ':', 3),  -- SOLAR-816: its own outage's
          coalesce(off,
                   (select jsonb_strip_nulls(jsonb_build_object('since', d.data->'since', 'from', d.data->'from'))
                      from public.email_queue d where d.key = s.grid_off_key and d.kind = 'grid_down' and d.data ? 'since'
                     order by d.id limit 1),
                   jsonb_build_object('since', s.grid_since)) || jsonb_build_object('at', s.grid_run_start), s.grid_off_key);
        s.grid_off_key := null;
      end if;
      s.grid_on := s.grid_run_on; s.grid_since := s.grid_run_start;
    end if;
  end if;

  -- Readings: SunSynk's own clock, the newest device_time on the plant this minute.
  -- While stale, back on the first new reading (SOLAR-727, was 15 min of steady readings).
  -- new_ts: the minute it reached us, which the sweep counts from.
  if dev is not null and dev > coalesce(s.last_dev, 0) then
    if s.stale then
      if s.stale_key is not null then
        perform private.email_enqueue_plant(p_plant, 'logger_back', 'logger_back:' || substr(s.stale_key, 14),
          jsonb_build_object('since', split_part(s.stale_key, ':', 3)::bigint, 'at', dev), s.stale_key);
      end if;
      s.stale := false; s.stale_key := null; s.stale_clear_at := null;
    end if;
    s.last_dev := dev;
    s.new_ts := p_ts;
  end if;

  -- Battery temperature: the hottest inverter this minute, hot by plants.batt_temp_word (over 45 C,
  -- unrounded, as the app shows it), on the first such minute. Ends on the first minute at 43 C or below
  -- (SOLAR-727; was 3 minutes in a row, and 15 min at 43 C).
  if (f->>'has_batt')::boolean and temp is not null then
    s.hot_run_n := case when plants.batt_temp_word(temp::float8) is distinct from 'hot' then 0
                        when p_ts - coalesce(s.hot_at, 0) <= 120 then s.hot_run_n + 1 else 1 end;
    s.hot_temp := round(temp); s.hot_at := p_ts;
    if not s.hot and s.hot_run_n >= 1 then
      s.hot := true; s.hot_since := p_ts; s.hot_n := 1; s.hot_sent_at := now(); s.hot_clear_at := null;
      perform private.email_enqueue_plant(p_plant, 'batt_hot', 'batt_hot:' || p_plant || ':' || s.hot_since || ':1',
        jsonb_build_object('at', p_ts, 'tempC', round(temp), 'limitC', plants.batt_hot_c()));
    elsif s.hot and temp <= 43 then
      s.hot_clear_at := coalesce(s.hot_clear_at, p_ts);
      if true then                                -- SOLAR-727: no 15 min wait
        perform private.email_enqueue_plant(p_plant, 'batt_hot_back', 'batt_hot_back:' || p_plant || ':' || s.hot_since,
          jsonb_build_object('since', s.hot_since, 'at', s.hot_clear_at, 'tempC', round(temp)),
          'batt_hot:' || p_plant || ':' || s.hot_since || ':1');
        s.hot := false; s.hot_clear_at := null;
      end if;
    elsif s.hot then
      s.hot_clear_at := null;
    end if;
  end if;

  -- Charge spread between inverters' own batteries: uneven on the first minute 10 points
  -- apart, even on the first under 8 (SOLAR-727; was 60 min and 15 min).
  if (f->>'has_batt')::boolean and not (f->>'shared')::boolean then
    if spread is not null then
      if spread >= 10 then
        s.drift_run_start := coalesce(s.drift_run_start, p_ts);
        s.drift_clear_at := null;
        s.drift_banks := (select jsonb_agg(jsonb_build_object('name', coalesce(l.name, private.inv_name(p_plant, r.sn)),
                                                              'chargePct', round(r.batt_soc)::int) order by l.k nulls last, r.sn)
                            from public.readings r left join private.inv_list(p_plant) l on l.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100);
        if not s.drift then
          s.drift := true; s.drift_since := s.drift_run_start; s.drift_n := 1; s.drift_sent_at := now();
          perform private.email_enqueue_plant(p_plant, 'bank_drift', 'bank_drift:' || p_plant || ':' || s.drift_since || ':1',
            jsonb_build_object('since', s.drift_since, 'banks', s.drift_banks));
        end if;
      else
        s.drift_run_start := null;
        if s.drift and spread < 8 then
          s.drift_clear_at := coalesce(s.drift_clear_at, p_ts);
          if true then                            -- SOLAR-727: no 15 min wait
            perform private.email_enqueue_plant(p_plant, 'bank_drift_back', 'bank_drift_back:' || p_plant || ':' || s.drift_since,
              jsonb_build_object('since', s.drift_since, 'at', s.drift_clear_at,
                'banks', (select jsonb_agg(jsonb_build_object('name', coalesce(l.name, private.inv_name(p_plant, r.sn)),
                                                              'chargePct', round(r.batt_soc)::int) order by l.k nulls last, r.sn)
                            from public.readings r left join private.inv_list(p_plant) l on l.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100)),
              'bank_drift:' || p_plant || ':' || s.drift_since || ':1');
            s.drift := false; s.drift_clear_at := null;
          end if;
        elsif s.drift then
          s.drift_clear_at := null;
        end if;
      end if;
    end if;
  elsif s.drift or s.drift_run_start is not null then
    s.drift := false; s.drift_run_start := null; s.drift_clear_at := null;
  end if;

  -- SOLAR-862: low battery at the owner's level (plant_config.battery_alert_pct; null: off). Sent once
  -- when the charge drops below it, again only after it climbs back to the level + 5, so a charge
  -- hovering at the line sends once. Read only from this minute's own readings that were read this
  -- time (not carried) from an upload made in the last 15 min (the poller re-reads an old upload
  -- uncarried during an outage), only for a minute in the last 15 and with the logger not stale: an
  -- older minute (a catch-up) or a quiet logger neither sends nor moves the state. Time left: Live's,
  -- to the reserve, when Live was built within 3 min of this minute at the same charge and above the
  -- reserve (plants.now_build); none is guessed here.
  select c.battery_alert_pct, c.battery_reserve_pct into lvl, reserve from plants.settings c where c.plant_id = p_plant;
  if lvl is null or not coalesce((f->>'has_batt')::boolean, false) then
    s.batt_low := false;
  elsif p_ts > extract(epoch from now()) - 900 and not s.stale then
    select round(avg(r.batt_soc)::numeric)::int into soc
      from public.readings r
     where r.plant_id = p_plant and r.ts = p_ts and not r.carried and r.batt_soc > 0
       and private.device_ts(r.device_time) at time zone plants.tz(p_plant) > to_timestamp(p_ts - 900);
    if soc is not null and not s.batt_low and soc < lvl then
      s.batt_low := true;
      perform private.email_enqueue_plant(p_plant, 'battery_low', 'battery_low:' || p_plant || ':' || p_ts,
        jsonb_build_object('at', p_ts, 'chargePct', soc, 'levelPct', lvl, 'reservePct', reserve,
          'toEmpty', (select (n.answer->'battery'->>'toEmpty')::int from plants.now n
                       where n.plant = p_plant and abs(extract(epoch from n.built_at) - p_ts) <= 180
                         and (n.answer->'battery'->>'toEmpty')::int > 0 and soc > coalesce(reserve, 0)
                         and abs((n.answer->'battery'->>'soc')::numeric - soc) <= 1)));
    elsif soc is not null and s.batt_low and soc >= lvl + 5 then
      s.batt_low := false;
    end if;
  end if;

  s.stepped_ts := p_ts;
  update private.plant_alert_state set
    grid_on = s.grid_on, grid_since = s.grid_since, grid_off_key = s.grid_off_key,
    grid_run_on = s.grid_run_on, grid_run_n = s.grid_run_n, grid_run_start = s.grid_run_start,
    last_dev = s.last_dev, new_ts = s.new_ts, stale = s.stale, stale_key = s.stale_key, stale_clear_at = s.stale_clear_at,
    hot = s.hot, hot_since = s.hot_since, hot_temp = s.hot_temp, hot_at = s.hot_at, hot_sent_at = s.hot_sent_at, hot_n = s.hot_n,
    hot_run_n = s.hot_run_n, hot_clear_at = s.hot_clear_at,
    drift = s.drift, drift_run_start = s.drift_run_start, drift_since = s.drift_since, drift_banks = s.drift_banks,
    drift_sent_at = s.drift_sent_at, drift_n = s.drift_n, drift_clear_at = s.drift_clear_at, stepped_ts = s.stepped_ts,
    batt_low = s.batt_low
  where plant_id = p_plant;
end $function$;

commit;
