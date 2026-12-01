-- ============================================================================
-- 0312 — alerts at once: one notice when a thing stops, one when it is back (SOLAR-727).
--
-- Rule (Brynne, 1 Dec 2026): a notification is an event, sent without a wait. Each alert's
-- wait goes; levels stay (battery hot over 45 C, cooled at 43 C; uneven at 10 points, even
-- under 8).
--   grid off / back          3 / 5 known minutes  -> the first minute
--   panels stopped / back    12 samples / 15 min  -> the first sample / minute with voltage
--   battery hot / cooled     3 min / 15 min        -> the first minute
--   charge uneven / even     60 min / 15 min       -> the first minute
--   readings stop / back     30 min / 15 min       -> two uploads missed / the first new reading
--   SunSynk down / back      10 min / 15 min       -> two failed rounds in a row / the first run not down
-- "Readings stop" counts from new_ts, the minute the newest reading reached us, not the
-- inverter's own clock, and uses the inverter's upload pace (upload_s: the smaller of its last
-- two gaps under 15 min): 2 x pace + 1 min, 11 min while the pace is unknown.
-- poll steps each login's plants as soon as their minute is saved (public.alerts_now; was
-- private.alerts_minute, two minutes behind), any minute it missed first. alerts_minute stays
-- as the catch-up for a poll that never answered; stepped_ts keeps a minute from being
-- stepped twice. SunSynk down counts brand-fault tries in a row (plants.logins.vendor_n). A
-- string quiet in another string's open email dies again in it, with no email of its own.
-- Battery heat reads each inverter's newest reading of the last 2 minutes.
--
-- Bodies: the three functions as at 0311, each changed only where marked SOLAR-727.
-- ============================================================================

alter table private.plant_alert_state add column if not exists new_ts bigint;
alter table private.inverter_alert_state add column if not exists new_ts bigint,
  add column if not exists gap_s integer, add column if not exists upload_s integer;

-- SunSynk down needs two failed rounds in a row: each login's run of brand-fault tries.
alter table plants.logins add column if not exists vendor_n integer not null default 0;
create or replace view plants.login_info as
  select id, account, user_id, brand, kind, username, status, linked_at, last_ok_at, last_error, last_try_at, last_try,
         vendor_n
    from plants.logins;
create or replace function public.login_outcomes(p_outcomes jsonb)
 returns void
 language sql
 security definer
 set search_path to ''
as $function$
  update plants.logins a set last_try_at = now(), last_try = o.outcome,
         -- SOLAR-727: brand-fault tries in a row; a good one ends the run, ours leaves it
         vendor_n = case o.outcome when 'vendor' then a.vendor_n + 1 when 'ok' then 0 else a.vendor_n end
    from jsonb_to_recordset(coalesce(p_outcomes, '[]'::jsonb)) as o(account uuid, outcome text)
   where a.id = o.account and o.outcome in ('ok', 'vendor', 'ours')
$function$;

-- poll calls this as soon as a login's minute is saved. A minute of these plants that was
-- never stepped (a step that failed, a lost answer) is stepped first, oldest first and at most
-- 10 minutes back as alerts_minute does, so a later minute cannot pass over it.
create or replace function public.alerts_now(p_ts bigint, p_plants bigint[])
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  m bigint;
  r jsonb;
  failed jsonb := '[]'::jsonb;
begin
  for m in
    select distinct a.ts from public.agg_minute a join private.plant_alert_state s on s.plant_id = a.plant_id
     where a.plant_id = any (p_plants) and a.ts >= p_ts - 600 and a.ts < p_ts and a.ts > coalesce(s.stepped_ts, 0)
     order by 1
  loop
    r := public.email_poll_step(m, '[]'::jsonb, p_plants);
    failed := failed || coalesce(r->'failed', '[]'::jsonb);
  end loop;
  r := public.email_poll_step(p_ts, '[]'::jsonb, p_plants);
  return jsonb_build_object('plants', r->'plants', 'failed', failed || coalesce(r->'failed', '[]'::jsonb));
end $function$;
revoke all on function public.alerts_now(bigint, bigint[]) from public, anon, authenticated;
grant execute on function public.alerts_now(bigint, bigint[]) to service_role;

CREATE OR REPLACE FUNCTION public.email_poll_step(p_ts bigint, p_outcomes jsonb, p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  todo bigint[];
  r record;
  failed jsonb := '[]'::jsonb;
begin
  perform public.login_outcomes(p_outcomes);   -- the reader records outcomes itself now (R18)

  -- Plants with config (purged ones have none) not already stepped for this minute.
  -- The rows stay locked to the end, so a link kick polling the same account in the
  -- same minute waits here and then finds them stepped: strings are counted once.
  insert into private.plant_alert_state (plant_id)
  select c.plant_id from plants.settings c where c.plant_id = any (coalesce(p_plants, '{}')) order by 1
  on conflict do nothing;
  select coalesce(array_agg(x.plant_id), '{}') into todo
    from (select s.plant_id from private.plant_alert_state s
           where s.plant_id = any (coalesce(p_plants, '{}')) and (s.stepped_ts is null or s.stepped_ts < p_ts)
           order by s.plant_id for update) x;

  -- Strings, all plants at once: a string with voltage is alive; one under 1.5 V and
  -- 5 W while another string on the plant makes over 200 W counts a dead sample, but
  -- only once the string itself has made over 200 W (an input with no panels never
  -- has; SOLAR-188). A string on another inverter counts only when both inverters
  -- reported in the last 10 min (poll carries an inverter's strings for 5 runs), so an
  -- inverter's only used string can stop and be seen (0231, SOLAR-613). A dead string
  -- is back on its first minute with voltage (clear_at; SOLAR-727, was 15 min).
  insert into private.string_alert_state as st (plant_id, sn, no, last_alive, dead_n, made_power)
  with fresh as (
    select x.plant_id, x.sn
      from public.readings x join plants.settings c on c.plant_id = x.plant_id
     where x.plant_id = any (todo) and x.ts = p_ts and x.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
     group by x.plant_id, x.sn
    having max(extract(epoch from (x.device_time::timestamp at time zone plants.tz(c.plant_id)))::bigint) >= p_ts - 600
  )
  select x.plant_id, x.sn, x.no, case when x.alive then p_ts end, 0, x.made
    from (select s.plant_id, s.sn, s.no, coalesce(s.volt_v, 0) >= 1.5 as alive,
                 coalesce(s.power_w, 0) > 200 as made,
                 coalesce(s.volt_v, 0) < 1.5 and coalesce(s.power_w, 0) < 5
                   and exists (select 1 from public.strings o where o.plant_id = s.plant_id and o.ts = p_ts
                                  and (o.sn, o.no) <> (s.sn, s.no) and coalesce(o.power_w, 0) > 200
                                  and (o.sn = s.sn
                                       or (exists (select 1 from fresh f where f.plant_id = s.plant_id and f.sn = s.sn)
                                           and exists (select 1 from fresh f where f.plant_id = o.plant_id and f.sn = o.sn)))) as dead_in_sun
            from public.strings s
           where s.plant_id = any (todo) and s.ts = p_ts) x
   where x.alive or x.dead_in_sun
  on conflict (plant_id, sn, no) do update set
    last_alive = coalesce(excluded.last_alive, st.last_alive),
    made_power = st.made_power or excluded.made_power,
    dead_n     = case when excluded.last_alive is not null or not st.made_power then 0
                      when st.dead then st.dead_n else st.dead_n + 1 end,
    clear_at   = case when st.dead and excluded.last_alive is not null then coalesce(st.clear_at, excluded.last_alive) end;
  -- A string dead in the sun on one sample: one email each (SOLAR-727, was 12 samples). When every string that has
  -- made power on an inverter stops in the same minute, that is one email for the
  -- inverter ("Strings 1 and 2"), kept on its lowest string; the others are marked with
  -- group_no and come back without an email of their own (0231).
  for r in
    with due as (
      select a.plant_id, a.sn, a.no, coalesce(a.last_alive + 60, p_ts - 900) as since,
             -- SOLAR-727: back quietly in another string's email that is still open: dies again
             -- in it, with no email of its own
             (a.group_no is not null and a.group_no <> a.no and exists (
                select 1 from private.string_alert_state h
                 where h.plant_id = a.plant_id and h.sn = a.sn and h.no = a.group_no and h.dead)) as in_open
        from private.string_alert_state a
       where a.plant_id = any (todo) and not a.dead and a.dead_n >= 1
    ), inv as (
      select d.plant_id, d.sn, min(d.no) as first_no, count(*) as n,
             array_agg(d.no order by d.no) as nos
        from due d where not d.in_open group by d.plant_id, d.sn
    ), whole as (
      select i.* from inv i
       where i.n >= 2
         and i.n = (select count(*) from private.string_alert_state a
                     where a.plant_id = i.plant_id and a.sn = i.sn and a.made_power and not a.dead)
    )
    select d.plant_id, d.sn, d.no, d.since, d.in_open, w.first_no, w.nos,
           coalesce(nullif(m.alias, ''), 'Inverter ' || d.sn) as inverter
      from due d left join whole w on w.plant_id = d.plant_id and w.sn = d.sn
      left join plants.meta_info m on m.sn = d.sn
     order by d.plant_id, m.ord nulls last, d.sn, d.no
  loop
    if r.in_open then
      update private.string_alert_state set dead = true, dead_since = r.since, clear_at = null
       where plant_id = r.plant_id and sn = r.sn and no = r.no;
      continue;
    end if;
    if r.first_no is null or r.first_no = r.no then
      -- strings left pointing here by an older email are free of it now
      update private.string_alert_state set group_no = null
       where plant_id = r.plant_id and sn = r.sn and group_no = r.no and no <> r.no and not dead;
    end if;
    update private.string_alert_state set dead = true, dead_since = r.since, sent_at = now(), n = 1, clear_at = null,
                                          group_no = r.first_no
     where plant_id = r.plant_id and sn = r.sn and no = r.no;
    if r.first_no is null or r.first_no = r.no then
      perform private.email_enqueue_plant(r.plant_id, 'string_dead',
        'string_dead:' || r.plant_id || ':' || r.sn || ':' || r.no || ':' || r.since || ':1',
        jsonb_build_object('string', private.string_names(coalesce(r.nos, array[r.no])), 'inverter', r.inverter, 'since', r.since));
    end if;
  end loop;
  -- Dead strings with voltage again: one "back" each, on that minute (SOLAR-727, was 15 min). It goes on a minute with
  -- voltage, so one stray sample before nightfall cannot send it overnight. A string
  -- that went in another string's email comes back quietly; the one that held the
  -- email waits for all of them, then names every one (0231).
  for r in
    select a.plant_id, a.sn, a.no, a.dead_since, a.clear_at, a.group_no,
           (select array_agg(g.no order by g.no) from private.string_alert_state g
             where g.plant_id = a.plant_id and g.sn = a.sn and g.group_no = a.no) as nos,
           coalesce(nullif(m.alias, ''), 'Inverter ' || a.sn) as inverter
      from private.string_alert_state a left join plants.meta_info m on m.sn = a.sn
     where a.plant_id = any (todo) and a.dead and a.clear_at is not null and a.last_alive = p_ts
       -- an email's holder waits until every string in it is back (0231)
       and not exists (select 1 from private.string_alert_state g
                        where g.plant_id = a.plant_id and g.sn = a.sn and g.group_no = a.no and g.no <> a.no and g.dead
                          and not (g.clear_at is not null and g.last_alive = p_ts))
     order by a.plant_id, m.ord nulls last, a.sn, a.no
  loop
    -- a string that went in another's email keeps group_no while that one is still
    -- off, so its "back" names this string too
    update private.string_alert_state a
       set dead = false, dead_n = 0, clear_at = null,
           group_no = case when a.group_no <> a.no and exists (
                             select 1 from private.string_alert_state h
                              where h.plant_id = a.plant_id and h.sn = a.sn and h.no = a.group_no and h.dead)
                           then a.group_no end
     where a.plant_id = r.plant_id and a.sn = r.sn and a.no = r.no;
    if r.group_no is null or r.group_no = r.no then
      update private.string_alert_state set group_no = null
       where plant_id = r.plant_id and sn = r.sn and group_no = r.no and not dead;
      perform private.email_enqueue_plant(r.plant_id, 'string_back',
        'string_back:' || r.plant_id || ':' || r.sn || ':' || r.no || ':' || r.dead_since,
        jsonb_build_object('string', private.string_names(coalesce(r.nos, array[r.no])), 'inverter', r.inverter,
                           'since', r.dead_since, 'at', r.clear_at),
        'string_dead:' || r.plant_id || ':' || r.sn || ':' || r.no || ':' || r.dead_since || ':1');
    end if;
  end loop;

  -- Each inverter's own newest reading (0119). One that was quiet gets its Readings
  -- back on its first new reading (SOLAR-727).
  for r in
    with d as (
      select x.plant_id, x.sn,
             max(extract(epoch from (x.device_time::timestamp at time zone plants.tz(c.plant_id)))::bigint) as dev
        from public.readings x join plants.settings c on c.plant_id = x.plant_id
       where x.plant_id = any (todo) and x.ts = p_ts and x.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
       group by x.plant_id, x.sn
    )
    select d.plant_id, d.sn, d.dev, s.last_dev as prev, s.stale, s.stale_key, s.clear_at
      from d left join private.inverter_alert_state s on s.plant_id = d.plant_id and s.sn = d.sn
  loop
    if r.prev is null then
      insert into private.inverter_alert_state as s (plant_id, sn, last_dev, new_ts) values (r.plant_id, r.sn, r.dev, p_ts)
      on conflict (plant_id, sn) do update set last_dev = greatest(s.last_dev, excluded.last_dev), new_ts = excluded.new_ts;
    elsif r.dev > r.prev then
      -- the row as it is now, locked: a sweep may have marked it quiet since the read above
      select a.stale, a.stale_key into r.stale, r.stale_key from private.inverter_alert_state a
       where a.plant_id = r.plant_id and a.sn = r.sn for update;
      -- SOLAR-727: back on the first new reading (was 15 min of steady readings). new_ts: the
      -- minute it reached us, which the sweep's "No readings" counts from (the inverter's own
      -- clock can be off). upload_s: the smaller of the last two gaps of 45 s to 15 min, its upload
      -- pace (a shorter gap is a clock fix).
      if r.stale then
        perform private.email_enqueue_plant(r.plant_id, 'logger_back', 'logger_back:' || substr(r.stale_key, 14),
          jsonb_build_object('since', regexp_replace(r.stale_key, '^.*:', '')::bigint, 'at', r.dev,
                             'inverter', coalesce((select nullif(m.alias, '') from plants.meta_info m where m.sn = r.sn), 'Inverter ' || r.sn)),
          r.stale_key);
      end if;
      update private.inverter_alert_state a
         set last_dev = r.dev, new_ts = p_ts, stale = false, stale_key = null, clear_at = null,
             upload_s = case when r.dev - r.prev between 45 and 900 then least(r.dev - r.prev, coalesce(a.gap_s, r.dev - r.prev)) else a.upload_s end,
             gap_s = case when r.dev - r.prev between 45 and 900 then r.dev - r.prev else a.gap_s end
       where a.plant_id = r.plant_id and a.sn = r.sn;
    end if;
  end loop;

  -- Everything else from one read of the minute's readings. Grid present is the one
  -- grid rule's minute (private.grid_minutes, SOLAR-705 G2); null when it says nothing.
  for r in
    with rd as (
      select x.plant_id, x.sn, x.device_time, x.grid_volt_v, x.batt_temp_c, x.batt_soc
        from public.readings x where x.plant_id = any (todo) and x.ts = p_ts
    )
    select c.plant_id, jsonb_build_object(
             'present', (select g.present from private.grid_minutes(c.plant_id, p_ts, p_ts + 60) g where g.ts = p_ts),
             'dev', max(case when rd.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                             then extract(epoch from (rd.device_time::timestamp at time zone plants.tz(c.plant_id)))::bigint end),
             -- SOLAR-727: each inverter's newest reading of the last 2 minutes, so one missing from
             -- a part-failed minute does not read as the battery cooling
             'temp', (select max(t.batt_temp_c) from (
                        select distinct on (x.sn) x.batt_temp_c from public.readings x
                         where x.plant_id = c.plant_id and x.ts between p_ts - 120 and p_ts
                         order by x.sn, x.ts desc) t where t.batt_temp_c > 0 and t.batt_temp_c < 80),
             'spread', case when count(distinct rd.sn) filter (where rd.batt_soc between 1 and 100) >= 2
                            then max(rd.batt_soc) filter (where rd.batt_soc between 1 and 100)
                               - min(rd.batt_soc) filter (where rd.batt_soc between 1 and 100) end,
             'has_batt', coalesce(c.has_battery, true),
             'shared', coalesce(c.battery_banks = 'shared', false)) as f
      from plants.settings c
      join rd on rd.plant_id = c.plant_id
     where c.plant_id = any (todo)
     group by c.plant_id, c.has_battery, c.battery_banks
  loop
    begin
      perform private.email_plant_apply(r.plant_id, p_ts, r.f);
    exception when others then
      failed := failed || jsonb_build_object('plant', r.plant_id, 'error', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('plants', coalesce(array_length(todo, 1), 0), 'failed', failed);
end $function$;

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
          off := private.grid_off_start(p_plant, s.grid_run_start);                    -- 0164
          perform private.email_enqueue_plant(p_plant, 'grid_down', k, off || jsonb_build_object(   -- 0164
            'chargePct', (select round(a.soc)::int from public.agg_minute a
                           where a.plant_id = p_plant and a.ts between p_ts - 600 and p_ts and a.soc is not null
                           order by a.ts desc limit 1)));
          s.grid_off_key := k;
          s.grid_run_start := (off->>'since')::bigint;                                 -- 0164: grid back counts from here
        end if;
      elsif s.grid_off_key is not null then
        perform private.email_enqueue_plant(p_plant, 'grid_back', 'grid_back:' || p_plant || ':' || s.grid_since,
          jsonb_build_object('since', s.grid_since, 'at', s.grid_run_start), s.grid_off_key);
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

  -- Battery temperature: the hottest inverter this minute, over 45 C (unrounded, as the
  -- app judges it), on the first such minute. Ends on the first minute at 43 C or below
  -- (SOLAR-727; was 3 minutes in a row, and 15 min at 43 C).
  if (f->>'has_batt')::boolean and temp is not null then
    s.hot_run_n := case when temp <= 45 then 0
                        when p_ts - coalesce(s.hot_at, 0) <= 120 then s.hot_run_n + 1 else 1 end;
    s.hot_temp := round(temp); s.hot_at := p_ts;
    if not s.hot and s.hot_run_n >= 1 then
      s.hot := true; s.hot_since := p_ts; s.hot_n := 1; s.hot_sent_at := now(); s.hot_clear_at := null;
      perform private.email_enqueue_plant(p_plant, 'batt_hot', 'batt_hot:' || p_plant || ':' || s.hot_since || ':1',
        jsonb_build_object('at', p_ts, 'tempC', round(temp)));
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
        s.drift_banks := (select jsonb_agg(jsonb_build_object('name', coalesce(nullif(m.alias, ''), 'Inverter ' || r.sn),
                                                              'chargePct', round(r.batt_soc)::int) order by m.ord nulls last, r.sn)
                            from public.readings r left join plants.meta_info m on m.sn = r.sn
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
                'banks', (select jsonb_agg(jsonb_build_object('name', coalesce(nullif(m.alias, ''), 'Inverter ' || r.sn),
                                                              'chargePct', round(r.batt_soc)::int) order by m.ord nulls last, r.sn)
                            from public.readings r left join plants.meta_info m on m.sn = r.sn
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

  s.stepped_ts := p_ts;
  update private.plant_alert_state set
    grid_on = s.grid_on, grid_since = s.grid_since, grid_off_key = s.grid_off_key,
    grid_run_on = s.grid_run_on, grid_run_n = s.grid_run_n, grid_run_start = s.grid_run_start,
    last_dev = s.last_dev, new_ts = s.new_ts, stale = s.stale, stale_key = s.stale_key, stale_clear_at = s.stale_clear_at,
    hot = s.hot, hot_since = s.hot_since, hot_temp = s.hot_temp, hot_at = s.hot_at, hot_sent_at = s.hot_sent_at, hot_n = s.hot_n,
    hot_run_n = s.hot_run_n, hot_clear_at = s.hot_clear_at,
    drift = s.drift, drift_run_start = s.drift_run_start, drift_since = s.drift_since, drift_banks = s.drift_banks,
    drift_sent_at = s.drift_sent_at, drift_n = s.drift_n, drift_clear_at = s.drift_clear_at, stepped_ts = s.stepped_ts
  where plant_id = p_plant;
end $function$;

CREATE OR REPLACE FUNCTION public.email_sweep()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  now_s bigint := extract(epoch from now())::bigint;
  b plants.brand_state;
  tried int;
  failing int;
  t_all int := 0;
  f_all int := 0;
  down boolean;
  r record;
  n_stale int := 0;
  n_rep int := 0;
begin
  -- Each brand's cloud on its own (R17): one brand's outage never mutes another's alerts. A
  -- login counts when poll tried it in the last 10 minutes; it is failing when its last try
  -- was the brand's fault two rounds in a row (vendor_n; SOLAR-727, was nothing good for 10 min).
  -- Down: over half failing, and at least 3 of them, or all of them when fewer than 3 were
  -- tried (0119). Back on the first run it is not down (SOLAR-727, was 15 min). Outage ids come from one sequence, so mail keys never meet across brands.
  for b in select * from plants.brand_state order by brand for update loop
    select count(*) filter (where a.last_try_at > now() - interval '10 minutes'),
           count(*) filter (where a.last_try_at > now() - interval '3 minutes' and a.last_try = 'vendor'
                              and a.vendor_n >= 2)
      into tried, failing
      from plants.login_info a where a.status = 'ok' and a.brand = b.brand;
    t_all := t_all + tried; f_all := f_all + failing;
    down := failing >= least(3, tried) and failing > 0 and failing * 2 > tried;

    if down and not b.down then
      b.down := true; b.outage_id := nextval('plants.outage_id_seq'); b.clear_since := null;
      b.down_since := (select extract(epoch from min(coalesce(a.last_ok_at, a.linked_at)))::bigint
                         from plants.login_info a
                        where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor'
                          and a.last_try_at > now() - interval '3 minutes'
                          and a.vendor_n >= 2);
    elsif down then
      b.clear_since := null;
    elsif b.down then
      b.clear_since := coalesce(b.clear_since, now());
      if b.clear_since <= now() then                -- SOLAR-727: back at once (was 15 min)
        -- Back: everyone told it was down hears it is back.
        insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
        select q.user_id, q.plant_id, 'sunsynk_back', 'sunsynk_back:' || b.outage_id, q.key,
               jsonb_build_object('since', b.down_since, 'at', extract(epoch from b.clear_since)::bigint, 'brand', b.brand), 0
          from public.email_queue q
         where q.key = 'sunsynk_down:' || b.outage_id
        on conflict do nothing;
        b.down := false; b.up_at := now(); b.clear_since := null;
      end if;
    end if;
    if b.down then
      -- Users on a failing login; one email each, about their first plant on it.
      -- Run every minute of the outage, so a login that fails later is told too.
      insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
      select distinct on (pu.user_id) pu.user_id, pu.plant_id, 'sunsynk_down', 'sunsynk_down:' || b.outage_id,
             jsonb_build_object('since', b.down_since, 'brand', b.brand), 0
        from plants.login_info a join plants.user_plants pu on pu.account_id = a.id
       where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor' and a.last_try_at > now() - interval '3 minutes'
         and a.vendor_n >= 2
         and private.plant_live(pu.user_id, pu.plant_id)                          -- 0256
       order by pu.user_id, pu.linked_at
      on conflict do nothing;
    end if;
    update plants.brand_state set down = b.down, outage_id = b.outage_id, down_since = b.down_since,
           up_at = b.up_at, clear_since = b.clear_since
     where brand = b.brand;
  end loop;

  -- 1A (SOLAR-682): "reconnected" once the first plant on the login reads again: its first
  -- reader minute at or after the reconnect, when the app's "Reconnected" ends (plants.login_word).
  -- It names the login and that plant; a login with no plant sends it at once. Everyone told
  -- "stopped" hears it once: it pairs with each plant's newest "stopped" not yet answered, however
  -- many deaths came between (a quick fail again, a copy's own death), and is one per login as that
  -- was ('one email per login'). "since": the login's last reader minute before the reconnect, else
  -- that "stopped"'s death's last good reading (R28).
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority, status, last_error)
  select l.user_id, d.plant_id, 'relinked',
         'relinked:' || l.login || ':' || coalesce(d.plant_id::text, '-') || ':' || extract(epoch from l.reconnected_at)::bigint, d.key,
         jsonb_build_object('account', l.login, 'login', l.username, 'plant', rd.name,
                            'since', coalesce(lr.ts, extract(epoch from (plants.last_death(l.login, d.created_at)).last_ok_at)::bigint,
                                              (d.data->>'since')::bigint),
                            'at', coalesce(rd.ts, extract(epoch from l.reconnected_at)::bigint), 'plants', d.data->'plants'), 0,
         case when d.status = 'skipped' then 'skipped' else 'queued' end,
         case when d.status = 'skipped' then 'one email per login' end
    from plants.logins_back(now() - interval '7 days') l
    cross join lateral (
      select z.* from (
        select distinct on (q.plant_id) q.* from public.email_queue q
         where q.user_id = l.user_id and q.kind = 'needs_relink' and q.data->>'account' = l.login::text
           -- a plant still on the login; the no-plant "stopped" only while the login has none
           and case when q.plant_id is null
                    then not exists (select 1 from plants.user_plants pu where pu.user_id = l.user_id and pu.account_id = l.login)
                    else exists (select 1 from plants.user_plants pu
                                  where pu.user_id = l.user_id and pu.plant_id = q.plant_id and pu.account_id = l.login) end
           -- one the owner got or still may get: never one dropped at send
           and not exists (select 1 from msg.outbox o where o.event_id = q.id and o.channel = 'email' and o.status in ('dropped', 'failed'))
         order by q.plant_id, q.id desc) z
       where not exists (select 1 from public.email_queue x where x.user_id = l.user_id and x.pair_key = z.key)) d
    left join lateral (select a.ts, coalesce(pu.plant_name, 'Plant ' || pu.plant_id) name
                         from plants.user_plants pu
                         join public.agg_minute a on a.plant_id = pu.plant_id and a.ts >= extract(epoch from l.reconnected_at)::bigint
                                                 and coalesce(a.source, 'poller') in ('poller', 'poller_partial')
                        where pu.account_id = l.login and pu.user_id = l.user_id
                        order by a.ts limit 1) rd on true
    left join lateral (select max(m.ts) ts
                         from plants.user_plants pu
                         cross join lateral (select a.ts from public.agg_minute a
                                              where a.plant_id = pu.plant_id and a.ts < extract(epoch from l.reconnected_at)::bigint
                                                and coalesce(a.source, 'poller') in ('poller', 'poller_partial')
                                              order by a.ts desc limit 1) m
                        where pu.account_id = l.login and pu.user_id = l.user_id) lr on true
   where (rd.ts is not null or d.plant_id is null)
  on conflict do nothing;

  -- No readings (SOLAR-727): two uploads missed, counted from the minute the newest reading
  -- reached us (new_ts): 2 x the upload pace + 1 min for the poll (3 min for a 1-minute
  -- logger, 11 for a 5-minute one, 11 while the pace is unknown). The whole plant goes by its
  -- slowest logger; one logger quiet beside the others by its own pace, below. Was 30 min. Only
  -- while poll still tries a login on it (ours not running is not the inverter going quiet),
  -- and not during an outage of the plant's brand (that has its own message) nor for that
  -- long after one. A plant started again gets that long from the start (0174).
  begin
    for r in
      select s.plant_id, s.last_dev from private.plant_alert_state s
       cross join lateral (select 2 * coalesce(max(i.upload_s), 300) + 60 as lim
                             from private.inverter_alert_state i where i.plant_id = s.plant_id) w
       where not s.stale and coalesce(s.new_ts, s.last_dev) < now_s - w.lim
         and not coalesce(s.started_at between now_s - w.lim and now_s, false)   -- 0174
         -- A6 (SOLAR-682): the stored reason has its own message, or the fault is ours
         and not private.readings_said_elsewhere(s.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(s.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at < now() - make_interval(secs => w.lim)))
         and exists (select 1 from plants.user_plants pu join plants.login_info a on a.id = pu.account_id
                      where pu.plant_id = s.plant_id and a.status = 'ok' and a.last_try in ('ok', 'vendor')
                        and a.last_try_at > now() - interval '3 minutes')
       for update of s skip locked
    loop
      update private.plant_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.last_dev,
             stale_clear_at = null
       where plant_id = r.plant_id;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev));
      n_stale := n_stale + 1;
    end loop;
    -- One inverter quiet (same count, its own pace) while another on the plant still reports (0119).
    -- An inverter no longer on the plant is left alone.
    for r in
      select i.plant_id, i.sn, i.last_dev, coalesce(nullif(m.alias, ''), 'Inverter ' || i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        left join plants.meta_info m on m.sn = i.sn
       where not i.stale and coalesce(i.new_ts, i.last_dev) < now_s - (2 * coalesce(i.upload_s, 300) + 60)
         and not coalesce(s.started_at between now_s - (2 * coalesce(i.upload_s, 300) + 60) and now_s, false)   -- 0174
         and not private.readings_said_elsewhere(i.plant_id)
         and not s.stale and coalesce(s.new_ts, s.last_dev) >= now_s - 900
         and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(i.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at < now() - make_interval(secs => 2 * coalesce(i.upload_s, 300) + 60)))
         and exists (select 1 from plants.user_plants pu join plants.login_info a on a.id = pu.account_id
                      where pu.plant_id = i.plant_id and a.status = 'ok' and a.last_try in ('ok', 'vendor')
                        and a.last_try_at > now() - interval '3 minutes')
       for update of i skip locked
    loop
      update private.inverter_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
             clear_at = null
       where plant_id = r.plant_id and sn = r.sn;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev, 'inverter', r.inverter));
      n_stale := n_stale + 1;
    end loop;
  end;

  -- No once-a-day repeat while battery hot, uneven charge or panels stopped last: each
  -- has its "back" note now (0151).

  -- Reports from 07:00 local: weekly on Monday, monthly on the 1st, yearly on 1 January,
  -- for plants linked by the first day of the period they cover (private.reports_due).
  with ins as (
    insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
    select user_id, plant_id, 'report_' || period, 'report_' || period || ':' || plant_id || ':' || d,
           jsonb_build_object('today', d), 2
      from private.reports_due(now())
    on conflict do nothing
    returning 1
  )
  select count(*) into n_rep from ins;

  return jsonb_build_object('down', (select coalesce(jsonb_agg(x.brand order by x.brand), '[]') from plants.brand_state x where x.down),
                            'tried', t_all, 'failing', f_all,
                            'stale', n_stale, 'reports', n_rep);
end $function$;
