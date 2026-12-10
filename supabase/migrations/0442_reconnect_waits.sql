-- SOLAR-899: right after a reconnect the plant read wrong for a few minutes.
-- A: one failed call of ours (a 504) in the first 3 minutes said "Couldn't refresh": plants.login_word
--    counted from the last good call before the sign-in stopped. Now from the reconnect too, for
--    "Couldn't refresh" (3 min) and SunSynk down (10 min).
-- B: a slave uploads every 5 min, so after a reconnect it read "not reporting" and the plant Delayed,
--    "1 of 2 inverters", until its first new upload (538820 on 10 Dec: +109 s). plants.now_build now
--    lets an inverter with nothing new since the plant's reconnect wait (state 'waiting', online),
--    its quiet clock from the reconnect (15 min, or its hold + 3 min), while another inverter has
--    read since. Nothing read since: as before (not reporting, Reconnected). The checks that read the
--    inverter's state (api_equipment's battery, api_string_health's silent list) leave a waiting one's
--    old reading unjudged, as one not reporting.

CREATE OR REPLACE FUNCTION plants.login_word(p_login uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- R4: ok | needs_reconnect | not_answering (10 min, as the brand-down alert) | couldnt_refresh
  -- (our side) | reconnected (until the first good reading); null for a removed login. Both clocks
  -- start again at a reconnect (SOLAR-899): the last good call is from before the sign-in stopped
  select case
    when l.status = 'disabled' then null
    when l.status = 'needs_reconnect' then 'needs_reconnect'
    when l.last_try = 'vendor' and greatest(l.last_ok_at, l.reconnected_at, l.linked_at) < p_at - interval '10 minutes' then 'not_answering'
    when l.last_try = 'ours' and greatest(l.last_ok_at, l.reconnected_at, l.linked_at) < p_at - interval '3 minutes' then 'couldnt_refresh'
    when l.reconnected_at is not null
     -- a minute read since (the raw readings of their 8 days, SOLAR-790 plan 3b)
     and not exists (select 1 from plants.login_plants lp join public.readings r
                        on r.plant_id = lp.plant and r.ts >= extract(epoch from l.reconnected_at)::bigint
                       and r.ts >= extract(epoch from p_at)::bigint - 8 * 86400
                      where lp.login = l.id)
     -- past the raw readings' 8 days: an inverter's block read live, ending after the reconnect
     and not exists (select 1 from plants.login_plants lp join plants.inverter_5m k
                        on k.plant_id = lp.plant and k.ts + 300 > extract(epoch from l.reconnected_at)::bigint
                       and k.sn <> '' and k.live_s > 0
                      where lp.login = l.id) then 'reconnected'
    else 'ok' end
    from plants.logins l where l.id = p_login
$function$;

CREATE OR REPLACE FUNCTION plants.now_build(p_plant bigint, p_old plants.now, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true, p_day date DEFAULT NULL::date)
 RETURNS plants.now
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  o plants.now := p_old;
  n plants.now;
  c public.plant_config;
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := coalesce(p_day, (p_at at time zone tz)::date);   -- plants.now_save's; worked out for a build outside a save
  lo bigint := public.day_start_epoch_tz(d, tz);
  nxt bigint := public.day_start_epoch_tz(d + 1, tz);
  -- SOLAR-742: the day turns at the plant's own second after its midnight (plants.trend_offset), so
  -- the plants' turns spread over the first 5 minutes, not all in the one 00:00 run (7.54 s)
  due bigint := nxt + plants.trend_offset(p_plant);
  look bigint;
  last_ts bigint;
  inv record;
  invs jsonb := '{}'::jsonb;
  n_inv int := 0; n_late int := 0; n_off int := 0; n_dead int := 0; last_dev bigint; q text; detail jsonb; faded boolean; by_step boolean; turn_ok boolean := false;
  st text; rh int; age bigint; holds jsonb;
  status text; reason text; login text;
  words text[]; n_links int; all_gone boolean; last_try timestamptz;
  -- SOLAR-899: the plant's newest reconnect in the last hour; inverters waiting for their first upload since
  rc bigint; rc_new boolean := false; w_n int := 0; w_dead int := 0; w_due bigint;
  g_ts bigint; g_on boolean; g_now text; kind text; uses boolean; ask boolean := false; ask_off boolean := false; since bigint;
  -- G3: the grid on this many days while "Uses the grid" is off asks to turn it back on (the app says it, SOLAR-808)
  back_days int := 7; lv jsonb;
  volt double precision;
  batt jsonb; to_empty int; to_full int; fresh bigint;
  live jsonb; l_ts bigint; l_w double precision; l_soc double precision; l_sign int; below boolean;
  g_lo bigint; g3_lo bigint;
  sh jsonb;
  t record; ic record; today jsonb; wait jsonb; hb boolean; kept jsonb; cut bigint; newday boolean; again boolean;
  m record;
  fl double precision[];
  fetching boolean; gaps jsonb;
  -- the plant's own second of each 5 minutes for the trends and flows, so the plants' 5-minute
  -- work spreads over the 5 minutes (SOLAR-715); plants.trend_offset, as ids made one after the
  -- other (plant % 300) all fell in the same two minutes: 49 plants' trends in two runs of 4 s (SOLAR-742)
  slot bigint := ((now_s - plants.trend_offset(p_plant)) / 300) * 300 + plants.trend_offset(p_plant);
  tick boolean;
  fig jsonb;
  sgn text;
begin
  select * into c from public.plant_config x where x.plant_id = p_plant;
  -- the battery sign decision, read before the minutes: kept sums and flows of another decision
  -- (it may have turned the minutes round) are summed again (SOLAR-737)
  sgn := extract(epoch from c.batt_sign_updated_at)::text;
  n.plant := p_plant;
  n.built_at := p_at;
  -- the newest saved minute (SOLAR-790: the readings; the minute rows go): in the last 2 days, from
  -- the (plant_id, ts) index's top (between and the order by on purpose, as plants.has_reading);
  -- none there: the last answer's, else the newest block's (readings are kept ~8 days, blocks for good)
  select r.ts into last_ts from public.readings r
   where r.plant_id between p_plant and p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
   order by r.plant_id, r.ts desc limit 1;
  last_ts := coalesce(last_ts, case when (o.answer->>'lastTs')::bigint <= now_s then (o.answer->>'lastTs')::bigint end,
                      (select max(k.ts) from plants.inverter_5m k where k.plant_id = p_plant and k.ts <= now_s and k.covered_s > 0));

  -- R1: each known inverter by its own uploads: when we first saw each new device time. One
  -- with no row in 2 days is a ghost (replaced, removed) and not listed (SOLAR-555).
  -- L1 (SOLAR-716): the live sample from the same newest rows: the inverters in the newest
  -- minute summed (one left out of it, SOLAR-296, adds nothing), each rounded first; one shared
  -- pack's charge from the first inverter by order (every one reads the same BMS), else the mean
  -- of the ones that read one. Carried rows count, as the poll keeps them (carry/skip).
  -- only when every login reading the plant reconnected in the last hour (one that kept reading has
  -- the inverters' real clock), from the first of them, to its poll minute (a reading's ts)
  select case when bool_and(coalesce(l.reconnected_at > p_at - interval '1 hour' and l.reconnected_at <= p_at, false))
              then extract(epoch from min(l.reconnected_at))::bigint / 60 * 60 end into rc
    from plants.login_plants lp join plants.logins l on l.id = lp.login
   where lp.plant = p_plant and lp.gone_at is null and l.status = 'ok';
  for inv in
    select y.*,
           sum(round(y.pv_w)) filter (where y.ts = y.top) over () as l_pv,
           sum(round(y.load_w)) filter (where y.ts = y.top) over () as l_load,
           sum(round(y.grid_w)) filter (where y.ts = y.top) over () as l_grid,
           sum(round(y.bw)) filter (where y.ts = y.top) over () as l_batt,
           -- the battery's direction from the watts as read, not rounded: no deadband
           sum(y.bw) filter (where y.ts = y.top) over () as l_braw,
           avg(y.soc) filter (where y.soc > 0 and y.ts = y.top) over () as l_avg,
           first_value(case when y.soc > 0 and y.ts = y.top then y.soc end)
             over (order by (y.soc > 0 and y.ts = y.top) desc nulls last, y.ord, y.sn
                   rows between unbounded preceding and unbounded following) as l_first
      from (select i.sn, coalesce(u.ndev, x.dev) as dev, x.batt_w, x.ts, x.pv_w, x.load_w, x.grid_w, x.bw, x.soc, x.gv, u.seen, u.k, u.first, a.new_ts as a_new, a.last_dev as a_dev,
                   coalesce(mi.ord, 9999) as ord, max(x.ts) over () as top
              from plants.inverter_info i
              left join lateral (
                select extract(epoch from (private.device_ts(r.device_time) at time zone tz))::bigint as dev,
                       case when r.ts > now_s - 900 then r.batt_w end as batt_w, r.ts,
                       r.pv_w, r.load_w, r.grid_w, r.batt_w as bw, r.batt_soc as soc, r.grid_volt_v as gv
                  from public.readings r
                 where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
                 order by r.ts desc limit 1) x on true
              left join plants.meta_info mi on mi.sn = i.sn
              left join private.inverter_alert_state a on a.plant_id = p_plant and a.sn = i.sn
              cross join lateral (
                -- the newest device time in the window and the minute it first reached us: a stale
                -- sample polled after it (an older device time) is not the inverter's newest upload
                select (array_agg(q.f order by q.dv desc))[1] as seen, max(q.dv) as ndev, min(q.f) as first, count(*) as k
                  from (select min(r.ts) as f,
                               extract(epoch from (private.device_ts(r.device_time) at time zone tz))::bigint as dv
                          from public.readings r
                         where r.sn = i.sn and r.plant_id = p_plant and r.ts <= now_s
                           -- half an hour; 65 min for one the alert step has not seen yet (below)
                           and r.ts > now_s - case when a.last_dev is null then 3900 else 1800 end
                           and private.device_ts(r.device_time) is not null   -- an impossible time is no upload
                         group by 2) q) u
             where i.plant_id = p_plant and x.ts is not null) y
     order by y.sn
  loop
    n_inv := n_inv + 1;
    if n_inv = 1 then
      live := jsonb_build_object('ts', inv.top, 'pv', inv.l_pv, 'load', inv.l_load, 'grid', inv.l_grid, 'batt', inv.l_batt,
        'battSign', sign(inv.l_braw),
        'soc', round(case when c.battery_banks = 'shared' then inv.l_first else inv.l_avg end));
    end if;
    -- the inverter's hold (the one rule, as stored: private.hold_s) and the poll's minute: an upload
    -- seen longer ago than that is late; quiet by plants.quiet (SOLAR-806: 15 min, or 3 minutes more
    -- than its hold if longer, then 60 min offline), not reporting
    if holds is null then
      holds := coalesce((select jsonb_object_agg(h.sn, h.hold_s) from private.hold_s(p_plant, now_s, 'live') h), '{}');
    end if;
    rh := coalesce((holds->>inv.sn)::int, 360) + 60;
    -- one device time across the whole window: that upload is older than the window
    -- An upload newer than the alert step's, alone in the window (the step stalled, the poll maybe
    -- gapped): its own first poll minute from the 2 days of readings, wherever in them it was, so it
    -- is judged by neither the window's edge nor the step's older clock. Rare: the step runs ~2 min
    -- behind, and a steady inverter has several uploads in the window.
    if inv.k = 1 and inv.a_dev is not null and inv.dev > inv.a_dev then
      select min(r.ts) into inv.seen from public.readings r
       where r.sn = inv.sn and r.plant_id = p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
         and extract(epoch from (private.device_ts(r.device_time) at time zone tz))::bigint = inv.dev;
    elsif inv.k = 1 and inv.first <= now_s - (case when inv.a_dev is null then 3840 else 1740 end) then
      inv.seen := null;
    end if;
    -- SOLAR-806, one clock with the "No readings" alert: the alert step's minute the newest upload
    -- reached us (inverter_alert_state, as email_sweep), so an old upload read again after a poll
    -- outage, or an older one (a clock set back, a stale sample) is not new here either; an upload
    -- newer than the step has seen yet (it runs ~2 min behind) by the readings' first sight above
    by_step := inv.a_dev is not null and (inv.dev is null or inv.dev <= inv.a_dev or inv.seen is null);
    if by_step then inv.seen := coalesce(inv.a_new, inv.a_dev); end if;
    age := now_s - inv.seen;
    q := plants.quiet(coalesce(inv.seen, 0), now_s, rh);
    st := case when q is not null then 'not_reporting' when age > rh then 'late' else 'on_time' end;
    -- SOLAR-899: right after a reconnect, an inverter with nothing new since it (a slave uploads every
    -- 5 min) waits, its quiet clock from the reconnect, while another has read since; decided after
    -- the loop. Its old upload is not "not reporting" yet; one that stays silent is, by the same rule.
    -- the one that read since must still be reporting: one that went quiet again waits for nobody
    rc_new := rc_new or (rc is not null and inv.seen >= rc and st <> 'not_reporting');
    if st = 'not_reporting' and rc is not null and coalesce(inv.seen, 0) < rc and plants.quiet(rc, now_s, rh) is null then
      st := 'waiting'; w_n := w_n + 1;
      if q = 'offline' then w_dead := w_dead + 1; end if;
      w_due := least(w_due, rc + greatest(900, rh + 180));
    end if;
    if st = 'not_reporting' then n_off := n_off + 1; elsif st = 'late' then n_late := n_late + 1; end if;
    if q = 'offline' and st <> 'waiting' then n_dead := n_dead + 1; end if;
    -- the alert step's upload when its clock rules, not the raw sample it set aside
    if by_step then inv.dev := inv.a_dev; end if;
    last_dev := greatest(last_dev, least(inv.dev, inv.seen));   -- a clock ahead: never a time to come
    -- some inverter not yet quiet at the plant's midnight: the app may show the new day's 0 then
    turn_ok := turn_ok or plants.quiet(coalesce(inv.seen, 0), nxt, rh) is null;
    -- the grid's voltage (SOLAR-804): the first reporting inverter whose newest reading, in the last
    -- 15 min, has the grid on (public.grid_live); one not reporting may repeat an old upload
    if volt is null and st not in ('not_reporting', 'waiting') and inv.ts > now_s - 900 and public.grid_live(inv.gv) then
      volt := round(inv.gv);
    end if;
    if st = 'on_time' then due := least(due, inv.seen + rh + 1);
    elsif st = 'late' then due := least(due, inv.seen + greatest(900, rh + 180));
    elsif q = 'delayed' and inv.seen is not null then due := least(due, inv.seen + 3600); end if;
    invs := invs || jsonb_build_object(inv.sn, jsonb_build_object('state', st, 'readAt', inv.dev, 'seenAt', inv.seen, 'rhythm', rh,
      -- B1 per inverter: the brand's sign, no threshold; none without a reading in 15 min
      'batt', case when inv.batt_w is null then 'unknown' when inv.batt_w > 0 then 'charging'
                   when inv.batt_w < 0 then 'discharging' else 'idle' end));
  end loop;
  -- SOLAR-899: nothing new read since the reconnect: the waiting ones are not reporting, as before
  -- (the login says Reconnected); else the answer is built again when their wait ends
  if w_n > 0 and rc_new then
    due := least(due, w_due);
  elsif w_n > 0 then
    n_off := n_off + w_n; n_dead := n_dead + w_dead;
    select jsonb_object_agg(e.key, case when e.value->>'state' = 'waiting'
                                        then jsonb_set(e.value, '{state}', '"not_reporting"') else e.value end)
      into invs from jsonb_each(invs) e;
  end if;

  -- R2
  n.first_read := coalesce(o.first_read, false) or plants.has_reading(p_plant, now_s);
  -- Paused: no paid (or free-week) place holds the plant; a refused login is a reason, not a pause
  if not exists (select 1 from billing.seats se
                   cross join lateral billing.accounts_live(array[se.account], p_at) al
                  where se.plant = p_plant and se.chosen_at <= p_at and (se.closed_at is null or se.closed_at > p_at)
                    and al.account = se.account and al.live and not al.must_choose) then status := 'paused';
  elsif not n.first_read then
    status := case when exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'open')
                   then 'setting_up' else 'no_reading' end;
  -- SOLAR-806, plants.quiet: Offline when every inverter is quiet 60 min, Delayed when one is quiet
  -- 15 min (a late one, under that, is still Live)
  elsif n_inv = 0 then
    status := coalesce(plants.quiet(coalesce(last_ts, 0), now_s), 'live');
    if status = 'live' then due := least(due, last_ts + 900);
    elsif status = 'delayed' then due := least(due, last_ts + 3600); end if;
  elsif n_dead = n_inv then status := 'offline';
  elsif n_off > 0 then status := 'delayed';
  else status := 'live';
  end if;

  -- R3, R4: the logins that can read the plant, worded once
  -- only the links that still reach the plant: a removed route's login says nothing (R3)
  select array_agg(plants.login_word(l.id, p_at) order by l.id) filter (where lp.gone_at is null),
         count(*), coalesce(bool_and(lp.gone_at is not null), false),
         max(l.last_try_at) filter (where lp.gone_at is null)
    into words, n_links, all_gone, last_try
    from plants.login_plants lp join plants.logins l on l.id = lp.login
   where lp.plant = p_plant and l.status <> 'disabled';
  login := case when n_links = 0 or words is null then null
                when 'ok' = any (words) then 'ok'
                when 'reconnected' = any (words) then 'reconnected'
                when 'not_answering' = any (words) then 'not_answering'
                when 'couldnt_refresh' = any (words) then 'couldnt_refresh'
                else 'needs_reconnect' end;
  -- every login refused: said at once, while its last readings are still fresh or its history
  -- still loading, as nothing more will come (SOLAR-736)
  if status in ('delayed', 'offline', 'no_reading')
     or (status in ('live', 'setting_up') and login = 'needs_reconnect' and not all_gone) then
    reason := case
      when n_links = 0 or all_gone then 'plant_gone'
      when login = 'needs_reconnect' then 'login_refused'
      when login = 'reconnected' then 'reconnected'
      when login = 'not_answering' then 'brand_down'
      when login = 'couldnt_refresh' or last_try < p_at - interval '3 minutes' then 'our_side'
      else 'not_uploading' end;
    -- reasons turn on the logins' clocks: look again each minute
    look := least(look, now_s + 60);
  end if;

  -- SOLAR-806: the live watts fade once every reading is quiet (plants.quiet), or the sign-in stopped
  faded := (n_inv > 0 and n_off = n_inv) or (n_inv = 0 and status in ('delayed', 'offline'))
           or reason is not distinct from 'login_refused';

  -- G1, G3: one read of the grid minutes (SOLAR-716): the last 20 min, or back to the last
  -- build's newest minute when that is older (at most a day)
  g3_lo := greatest(coalesce(o.grid_seen_ts, now_s - 600), now_s - 86400) + 1;
  g_lo := least(now_s - 1200, g3_lo);
  with g as materialized (select * from private.grid_minutes(p_plant, g_lo, now_s + 60)),
  g3 as (select max(g.ts) filter (where g.present) as on_ts, max(g.ts) as last_ts,
                count(*) filter (where not g.present) as off_all
           from g where g.ts >= g3_lo)
  select g1.ts as g1_ts, g1.present as g1_on, g1.until as g1_until, g3.on_ts, g3.last_ts, g3.off_all,
         (select count(*) from g where g.ts > g3.on_ts and not g.present) as off_after
    into m
    from g3 left join lateral (
      -- G1: the newest minute of the one grid rule whose evidence still holds (grid_minutes' until)
      select g.ts, g.present, g.until from g where g.ts >= now_s - 1200 and g.until >= now_s
       order by g.ts desc limit 1) g1 on true;
  g_ts := m.g1_ts; g_on := m.g1_on;
  g_now := case when g_ts is null then 'unknown' when g_on then 'on' else 'off' end;
  if g_ts is not null then due := least(due, m.g1_until + 1); end if;

  -- G3: every known minute since the last build is counted once: On ends the Off run, Off adds to it
  n.grid_on_at := coalesce(o.grid_on_at,
    (select coalesce(max(g.ts), 0) from private.grid_minutes(p_plant, now_s - 2 * 86400, now_s) g where g.present));
  -- the first build counts the Off minutes since the last On of the 2 days before
  n.grid_off_n := coalesce(o.grid_off_n,
    (select count(*) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s - 600) g where not g.present));
  n.grid_seen_ts := coalesce(o.grid_seen_ts, now_s - 600);
  n.grid_on_from := o.grid_on_from;
  if m.last_ts is not null then
    if m.on_ts is not null then
      n.grid_off_n := m.off_after;
      n.grid_on_at := greatest(n.grid_on_at, m.on_ts);
    else
      n.grid_off_n := n.grid_off_n + m.off_all;
    end if;
    n.grid_seen_ts := m.last_ts;
  end if;
  -- the 7-day run: On now, with no gap of over 10 min in its On minutes
  if g_now = 'on' then
    n.grid_on_from := case when o.grid_on_from is null or coalesce(o.grid_on_at, 0) < g_ts - 600 - 60 then g_ts else o.grid_on_from end;
    n.grid_on_at := greatest(n.grid_on_at, g_ts);
    n.grid_off_n := 0;
  elsif g_now = 'off' then
    n.grid_on_from := null;
  end if;
  uses := case when c.features_source = 'user' then c.has_grid end;
  -- off-grid only by the owner's answer (SOLAR-796): a long outage stays an outage
  kind := case when g_now = 'on' then 'grid'
               when uses is false then 'off_grid'
               when g_now = 'off' then 'outage'
               else 'grid' end;
  -- the outage's start: private.outage_start, the one start the alert, the email and the bell use
  -- (SOLAR-816). The last build's, the last On unchanged, until the plant's 5-minute slot, which
  -- reads again (a late brand-history minute can move the start).
  if kind = 'outage' then
    if not p_full and extract(epoch from o.built_at) >= slot and o.grid_on_at = n.grid_on_at
       and o.answer->'grid'->>'since' is not null then
      since := (o.answer->'grid'->>'since')::bigint;
    else
      since := (private.outage_start(p_plant, now_s, n.grid_on_at)->>'since')::bigint;
    end if;
  end if;
  ask := uses is false and g_now = 'on' and n.grid_on_from is not null and now_s - n.grid_on_from >= back_days * 86400
         and (c.grid_ask_at is null or c.grid_ask_at < to_timestamp(n.grid_on_from));
  -- SOLAR-796: off 24 h or more and not answered since the grid was last on: ask whether the owner
  -- switched it off or it is a power cut (once an outage; a later one asks again)
  ask_off := kind = 'outage' and n.grid_off_n >= 1440
             and (c.grid_ask_at is null or c.grid_ask_at < to_timestamp(n.grid_on_at));

  -- B1, B2: the live sample's battery (L1), by the brand's sign (+ = charging), no threshold; none
  -- when the sample is over 15 min old
  if coalesce(c.has_battery, true) then
    if (live->>'ts')::bigint > now_s - 900 then
      l_ts := (live->>'ts')::bigint; l_w := (live->>'batt')::float8; l_soc := (live->>'soc')::float8;
      l_sign := (live->>'battSign')::int;
    end if;
    -- fresh: a reading read this time, not carried from an older upload, in the last 3 min
    select max(r.ts) into fresh from public.readings r
     where r.plant_id = p_plant and r.ts > now_s - 180 and r.ts <= now_s and not r.carried;
    -- SOLAR-848: discharging at or below the reserve: below it, with no time to empty (never 0 min)
    below := l_sign is not null and l_sign < 0 and l_soc is not null and c.battery_reserve_pct is not null
             and l_soc <= c.battery_reserve_pct;
    if l_ts is not null and l_w is not null and fresh is not null and not below
       and abs(l_w) >= 200 and c.battery_kwh > 0 and c.battery_reserve_pct is not null and l_soc is not null then
      if l_w < 0 then
        -- at or below the reserve there is nothing left to the reserve: no time (SOLAR-848)
        if l_soc > c.battery_reserve_pct then to_empty := round(greatest(l_soc - c.battery_reserve_pct, 0) / 100.0 * c.battery_kwh / (abs(l_w) / 1000.0) * 60); end if;
      else
        to_full := round(greatest(100 - l_soc, 0) / 100.0 * c.battery_kwh / (l_w / 1000.0) * 60);
      end if;
    end if;
    batt := jsonb_build_object(
      'dir', case when l_sign is null then 'unknown' when l_sign > 0 then 'charging' when l_sign < 0 then 'discharging' else 'idle' end,
      'w', l_w, 'soc', l_soc, 'toEmpty', to_empty, 'toFull', to_full,
      'belowReserve', below);
    if l_ts is not null then due := least(due, l_ts + 901); end if;
    if to_empty is not null or to_full is not null then due := least(due, fresh + 181); end if;
  end if;

  -- D1, D2, D3: today from the 5-minute blocks (SOLAR-790), from the day's first; none before it.
  -- The sums of the blocks that start over 35 min ago are kept (n.sums) and grow by the blocks since;
  -- the newer ones are summed each time: the open block is the builder's, to the latest reading, and
  -- an upload can date its reading up to 30 min back (plants.blocks_build), changing the ones before. What sums the whole day again: a new day (or the
  -- same one in another time zone), another battery sign decision, or blocks that changed behind
  -- them (built again since the last build; p_full: plants.now_banked, a refill's end).
  newday := o.answer->>'day' is distinct from d::text or (o.answer->>'dayStart')::bigint is distinct from lo;
  cut := greatest(lo, (now_s / 300) * 300 - 2100);
  again := p_full or newday or o.sums->>'sign' is distinct from sgn or coalesce((o.sums->>'upto')::bigint > cut, true)
           -- a block behind the kept sums built again since the last build (a refill's day, the nightly
           -- rebuild, a late upload): whatever rebuilt it (SOLAR-790). A block's time is its build's
           -- start, and a build may commit after this one read: 2 minutes back covers a build (each
           -- commits within the minute), and stays under the 5 minutes between the poll's last build
           -- of a block (30 min back) and its kept sum (35 min back)
           or exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.ts >= lo
                         and k.ts < (o.sums->>'upto')::bigint and k.built_at > o.built_at - interval '2 minutes');
  kept := case when not again then o.sums end;
  select to_jsonb(s) || jsonb_build_object('day', d, 'upto', cut, 'sign', sgn) into n.sums
    from plants.block_sums(p_plant, coalesce((kept->>'upto')::bigint, lo), cut, kept) s;
  select s.k, coalesce(s.pv, 0) / 60000 as pv, coalesce(s.load, 0) / 60000 as load, coalesce(s.imp, 0) / 60000 as imp,
         coalesce(s.exp, 0) / 60000 as exp, coalesce(s.chg, 0) / 60000 as chg, coalesce(s.dischg, 0) / 60000 as dischg
    into t from plants.block_sums(p_plant, cut, nxt, n.sums) s;
  -- SOLAR-789: battery in and out today are the inverters' own day counters, summed per inverter as
  -- the finished days are; the minutes' plant sum nets two inverters charging and discharging at once
  select * into ic from plants.inverter_counters(p_plant, lo);
  if t.k > 0 and ic.chg is not null then t.chg := ic.chg; t.dischg := ic.dischg; end if;
  -- SOLAR-715: a kWh below 0 reads 0 (SOLAR-714), here, so every figure and trend worked out from today
  -- has it (was the app's periodFigs)
  t.pv := greatest(t.pv, 0); t.load := greatest(t.load, 0); t.imp := greatest(t.imp, 0);
  t.exp := greatest(t.exp, 0); t.chg := greatest(t.chg, 0); t.dischg := greatest(t.dischg, 0);
  -- D4: every 5 min, and at once on a new day, whoever builds it, so no minute shows today's figures
  -- with yesterday's trends; a reader's save leaves the 5-minute ones to the job (p_trends)
  tick := newday or o.trends_at is null or (p_trends and extract(epoch from o.trends_at) < slot);
  -- SOLAR-715: today's flows from the day's 5-minute blocks, with the trends and whenever the sums
  -- are made again, brought down to today's totals at each build as a past day's are (day_split)
  n.flows := case when again or tick then jsonb_build_object('f', coalesce(plants.day_flows_raw(p_plant, d), '{}')) else o.flows end;
  if t.k > 0 then
    fl := plants.day_split(array(select x::float8 from jsonb_array_elements_text(n.flows->'f') x),
                           array[round(t.pv::numeric, 4), round(t.load::numeric, 4), round(t.imp::numeric, 4),
                                 round(t.exp::numeric, 4), round(t.chg::numeric, 4), round(t.dischg::numeric, 4)]::float8[],
                           coalesce(c.has_battery, true), coalesce(kind, '') <> 'off_grid');
    -- from the kWh as sent below, so a figure printed from them agrees (SOLAR-729)
    select * into m from plants.day_ratios(round(t.load::numeric, 4)::float8, round(t.imp::numeric, 4)::float8, c.tariff_import);
    today := jsonb_build_object(
      'pv', round(coalesce(t.pv, 0)::numeric, 4), 'load', round(coalesce(t.load, 0)::numeric, 4),
      'imp', round(coalesce(t.imp, 0)::numeric, 4), 'exp', round(coalesce(t.exp, 0)::numeric, 4),
      'chg', round(coalesce(t.chg, 0)::numeric, 4), 'dischg', round(coalesce(t.dischg, 0)::numeric, 4),
      -- one formula (plants.day_ratios): what the house used that the grid did not supply, at the rate
      'saved', round(m.saved::numeric, 2),
      -- SOLAR-849: 100% until the first import shows, also while Home shows 0.0 (decided 29 Nov)
      'independence', round(coalesce(m.independence, case when plants.shown_kwh(round(t.imp::numeric, 4)::float8) = 0 then 100 end)::numeric, 1),
      'flows', jsonb_build_object(
        'pvHome', round(fl[1]::numeric, 4), 'pvBatt', round(fl[2]::numeric, 4), 'pvGrid', round(fl[3]::numeric, 4),
        'battHome', round(fl[4]::numeric, 4), 'battGrid', round(fl[5]::numeric, 4),
        'gridHome', round(fl[6]::numeric, 4), 'gridBatt', round(fl[7]::numeric, 4)));
  end if;
  -- SOLAR-753: a sending plant's today before its first reading reads 0 (R0; Saved none with no
  -- rate; independence 100%, SOLAR-849), waiting: true, no reading behind it (SOLAR-799, was the app's). Sent as today then, and as
  -- figures.turn, what the app shows from the plant's midnight until the new day's answer, while the
  -- newest reading is not yet quiet at that midnight (faded, SOLAR-806). The build that fades the
  -- plant sends neither: a dash.
  if status in ('live', 'delayed') and not faded then
    select * into m from plants.day_ratios(0, 0, c.tariff_import);
    wait := jsonb_build_object('pv', 0, 'load', 0, 'imp', 0, 'exp', 0, 'chg', null, 'dischg', null,
      'saved', m.saved, 'earned', case when c.tariff_export > 0 then 0 end,
      'independence', 100, 'flows', null, 'trend', null, 'waiting', true);
  end if;
  today := coalesce(today, wait);

  -- SOLAR-715: every figure from one place (plants.now_figures). The finished days' part (n.base)
  -- is worked out once a day, in the build that turns the day, and again when its rows change
  -- (plants.base_version: a day row built again by plants.day_energy_run after a refill, the
  -- brand's finished row or a battery or grid setting; a brand month row synced)
  n.base := case when not p_full and not newday and o.base->'v' = plants.base_version(p_plant)
                 then o.base else plants.now_base(p_plant, d) end;
  -- today's trend from the kWh as sent in today (to 0.0001, as a day row; SOLAR-840), so its shown figure is the tile's (SOLAR-794)
  fig := plants.now_figures(p_plant, p_at, n.base, today, case when not tick then o.trends end,
                            case when t.k > 0 then array[round(t.pv::numeric, 4), round(t.load::numeric, 4), round(t.imp::numeric, 4), round(t.exp::numeric, 4)]::float8[] end, ic.life);
  n.trends := fig->'trends';
  -- D3: a plant with no grid shows nothing imported or exported today, its independence and saved
  -- from that (SOLAR-799, was the app's); the periods keep what was read, as the finished day will
  if kind = 'off_grid' and t.k > 0 then
    select * into m from plants.day_ratios(round(t.load::numeric, 4)::float8, 0, c.tariff_import);
    fig := jsonb_set(fig, '{today}', fig->'today' || jsonb_build_object('imp', 0, 'exp', 0,
      'earned', case when c.tariff_export > 0 then 0 end,
      'saved', round(m.saved::numeric, 2), 'independence', round(coalesce(m.independence, 100)::numeric, 1)));
  end if;
  -- SOLAR-794: whether the page shows a battery (was the app's): the owner's or detection's
  -- setting; not decided, once a charge reads (a home with none read as a dead battery at 0 W,
  -- SOLAR-348); null before any saved minute (the box stays, SOLAR-623)
  hb := case when c.has_battery is not null then c.has_battery
             when last_ts is null then null
             else coalesce((coalesce(live, o.answer->'live')->>'soc')::float8 > 0, false) end;
  -- SOLAR-800: today's Where it went as every card shows it, from today as shown (plants.day_shares)
  if jsonb_typeof(fig->'today'->'flows') = 'object' then
    -- today's totals as the cards show them (none below 0, above)
    fig := jsonb_set(fig, '{today,split}', plants.day_shares(fig->'today'->'flows', (fig->'today') - 'flows'::text - 'trend'::text,
      coalesce(hb, true), coalesce(kind, '') <> 'off_grid'));
  end if;
  n.trends_at := case when tick then p_at else o.trends_at end;
  -- trends left to the job by a reader's save are due now, not at the next slot
  look := least(look, case when tick or extract(epoch from n.trends_at) >= slot then slot + 300 else now_s end);

  -- D5: a refill queued or running; today's gaps it is fetching, or that are lost for good
  fetching := exists (select 1 from history.days x where x.plant = p_plant and x.status = 'queued' and x.why = 'gap');
  select coalesce(jsonb_agg(jsonb_build_object('from', greatest(g.from_ts, lo), 'to', least(g.to_ts, nxt), 'state', s.state)
                            order by g.from_ts), '[]'::jsonb)
    into gaps
    from private.gaps g
    cross join lateral (select g.from_ts - g.from_ts % 60 + 60 as h_lo, g.to_ts - g.to_ts % 60 as h_hi) w
    cross join lateral (
      -- lost: the day's refill is over and the hole is still empty, so the brand had nothing for it
      select case when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.status = 'queued') then 'fetching'
                  when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.why = 'gap'
                                  and x.status in ('done', 'given_up'))
                   -- nothing inside the hole: no reading, no history sample, no summed block with more
                   -- seconds than its time outside the hole (an inverter block's would count the reading
                   -- before the hole held into it)
                   and not exists (select 1 from public.readings r where r.plant_id = p_plant and r.ts > g.from_ts and r.ts < g.to_ts)
                   and not exists (select 1 from public.inverter_history h where h.plant_id = p_plant and h.ts > g.from_ts and h.ts < g.to_ts
                                      and (h.pv_w is not null or h.load_w is not null or h.grid_w is not null or h.batt_w is not null))
                   -- (the hole's minutes: after the one read before it, up to the one read after it)
                   and not exists (select 1 from plants.inverter_5m k where k.plant_id = p_plant and k.sn = ''
                                      and k.ts > w.h_lo - 300 and k.ts < w.h_hi
                                      and k.covered_s > 300 - greatest(0, least(k.ts + 300, w.h_hi) - greatest(k.ts, w.h_lo)))
                  then 'lost' end as state) s
   where g.plant_id = p_plant and g.to_ts > lo and g.from_ts < nxt and s.state is not null;
  if fetching then look := least(look, now_s + 60); end if;

  -- SOLAR-806: what the header adds: every inverter quiet, the newest reading's own time; some, how
  -- many of how many (faded: above).
  if status in ('delayed', 'offline') then
    detail := case when n_inv = 0 or n_off = n_inv then jsonb_build_object('lastAt', coalesce(last_dev, last_ts))
                   else jsonb_build_object('notReporting', n_off, 'total', n_inv) end;
  end if;
  -- the looks again (the trends' slot, a reason's or a fetch's minute) that the job would take in its
  -- midnight run or after (it runs each minute on the minute) wait for the plant's turn too, so the
  -- plants' turns spread; an inverter's or the plant's own deadline (late, delayed) is kept to the second
  if look is not null then due := least(due, case when greatest(look, now_s + 1) > nxt - 60 then greatest(look, nxt + plants.trend_offset(p_plant)) else look end); end if;
  n.due_at := to_timestamp(greatest(due, now_s + 1));
  lv := coalesce(live, o.answer->'live');
  -- SOLAR-885: Power flow's share bars (was the app's), and the Home page's share from solar is the
  -- home bar's, so the two agree
  if jsonb_typeof(lv) = 'object' then
    sh := plants.flow_shares(lv, hb is distinct from false, coalesce(kind, '') <> 'off_grid', g_now = 'off', coalesce(batt->>'dir', 'unknown'));
  end if;
  n.answer := jsonb_build_object(
    'at', now_s, 'day', d, 'dayStart', lo, 'nextMidnight', nxt, 'tz', tz,
    'status', status, 'reason', reason, 'login', login, 'detail', detail, 'faded', faded,
    'brand', (select b2.display_name from plants.brands b2 where b2.code = plants.brand_of(p_plant)),
    'lastTs', last_ts,
    -- L1: live watts and charge; nothing read in 2 days keeps the last sample. SOLAR-808: with the
    -- share of the panels' size the solar is giving (pvPct) and of the home from solar (homeSolarPct:
    -- the home bar's solar part, over 50 W; SOLAR-885). SOLAR-885: Power flow's bars (shares).
    -- SOLAR-802: the kWh the battery holds at that charge, of the pack size the screens use
    -- (public.plant_cfg, as api_overview's battCapacity: the calibration plant's comes from config)
    'live', case when jsonb_typeof(lv) = 'object' then lv || jsonb_build_object(
      'battStoredKwh', (select (lv->>'soc')::numeric * k.battery_kwh::numeric / 100
                          from public.plant_cfg(p_plant) k where k.battery_kwh > 0 and lv->>'soc' is not null),
      'pvPct', case when c.system_kwp > 0 and lv->>'pv' is not null then round((lv->>'pv')::numeric / 10 / c.system_kwp::numeric) end,
      'homeSolarPct', case when (lv->>'load')::numeric > 50
                           then coalesce((select (e->>1)::int from jsonb_array_elements(sh->'home') e where e->>0 = 'solar'), 0) end,
      'shares', sh) else lv end,
    'inverters', invs, 'late', n_late, 'notReporting', n_off, 'total', n_inv,
    'grid', jsonb_build_object('now', g_now, 'at', g_ts, 'kind', kind, 'uses', uses, 'since', since, 'askBack', ask, 'askBackDays', back_days,
      -- SOLAR-804: the app reads these, not its own rules
      'askOff', ask_off, 'gridOff', kind = 'outage', 'usesGrid', uses is distinct from false,
      'volt', case when kind <> 'off_grid' then volt end,
      -- SOLAR-884: Exported and Earned on the overview: the owner's switch (Settings), off by default
      'exports', kind <> 'off_grid' and coalesce(c.show_export, false)),
    'battery', batt,
    -- whether the page shows a battery (hb above, SOLAR-794)
    'hasBattery', hb,
    -- night at the plant: 18:00 to 06:00 with no solar over 20 W; Equipment's words and the panels
    -- check read it (SOLAR-817)
    'night', extract(hour from to_timestamp(now_s) at time zone tz) not between 6 and 17
             and not coalesce((coalesce(live, o.answer->'live')->>'pv')::numeric > 20, false),
    -- every period's figures and trends in one set, read by every screen (SOLAR-795)
    'figures', (fig - 'trends') || jsonb_build_object('turn', case when (n_inv > 0 and turn_ok) or (n_inv = 0 and last_ts > nxt - 900) then wait end),
    -- the past days' stamp: it changes when a day row is built again (a refill, a rebuild) or the
    -- battery's sign is turned on the stored minutes, so a day graph kept in the browser is asked
    -- for again (SOLAR-717)
    -- (SOLAR-800: and when the page's battery or grid turns on or off, as a past day's Where it went
    -- shows their rows by them)
    'dayRev', left(md5((n.base->'v')::text || coalesce(c.batt_sign_updated_at::text, '')
                       || coalesce(hb, true)::text || (coalesce(kind, '') = 'off_grid')::text), 8),
    'fetching', fetching, 'gaps', gaps);
  return n;
end $function$;

CREATE OR REPLACE FUNCTION public.api_string_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  z as (select public.plant_tz((select id from pl)) as tz),
  t as (
    select public.day_start_epoch_tz(public.today_tz((select tz from z)), (select tz from z)) as t0,
           extract(epoch from now())::bigint as nw
  ),
  w as (select greatest((select nw from t) - (select t0 from t), 60) as len),
  days as (
    select g as k, public.day_start_epoch_tz(public.today_tz((select tz from z)) - g, (select tz from z)) as d0
      from generate_series(0, 14) g
  ),
  used as (
    select b.sn, b.no
      from plants.string_5m b
     where b.plant_id = (select id from pl)
       and b.ts >= (select d0 from days where k = 14)
       and b.max_w >= 50
     group by b.sn, b.no
  ),
  s as (
    -- each day's kWh to the same time of day as now, from the 5-minute blocks (SOLAR-790): a past
    -- day's block that time falls in counts for its part up to it, as today's open block does.
    -- Each day reads its own blocks by the key (offset 0 keeps the lateral a per-day read): one read
    -- of all 15 days held for every day spilled to disk on a big plant, 2.2 s cold (SOLAR-852)
    -- summed as numeric (exact in any order, so the read's plan can never move the last digits), then
    -- rounded to a millionth of a Wh: a block's leftover float digits can't tip 0.05 kWh below the check's floor
    select d.k, b.sn, b.no, trim_scale(round(sum((b.wh * case when d.k = 0 then 1.0 else least(1.0, (d.d0 + (select len from w) - b.ts) / 300.0) end)::numeric) * 0.001, 9)) as kwh
      from days d
      cross join lateral (select x.sn, x.no, x.ts, x.wh from plants.string_5m x
                           where x.plant_id = (select id from pl) and x.ts >= d.d0 and x.ts < d.d0 + (select len from w)
                          offset 0) b
      join used u on u.sn = b.sn and u.no = b.no
     group by d.k, b.sn, b.no
  ),
  tot as (
    select k, sn, kwh,
           sum(kwh) over (partition by k, sn) as inv_kwh,
           sum(kwh) over (partition by k) as plant_kwh,
           no
      from s
  ),
  shares as (
    select k, sn, no, kwh, plant_kwh,
           case when inv_kwh > 0 then kwh / inv_kwh end as inv_share,
           case when plant_kwh > 0 then kwh / plant_kwh end as plant_share
      from tot
  ),
  usual as (
    select sn, no, avg(inv_share) as inv_share, avg(plant_share) as plant_share
      from shares
     where k between 1 and 14 and plant_kwh > 1
     group by sn, no
  ),
  hist as (
    select count(distinct k) as n from shares where k between 1 and 14 and plant_kwh > 1
  ),
  batt as (
    select r.sn, max(r.batt_soc) >= 98 as full
      from public.readings r
     where r.plant_id = (select id from pl) and r.ts >= (select t0 from t)
     group by r.sn
  ),
  last as (
    select st.sn, max(st.ts) as ts
      from public.strings st
     where st.plant_id = (select id from pl) and st.ts >= (select t0 from t)
     group by st.sn
  ),
  inv as (
    select u.sn,
           jsonb_agg(jsonb_build_object(
             'no', u.no,
             'todayKwh', coalesce(td.kwh, 0)::numeric,   -- whole, rounded once where shown (SOLAR-802)
             'todayInvShare', round(td.inv_share::numeric, 4),
             'todayPlantShare', round(td.plant_share::numeric, 4),
             'usualInvShare', round(us.inv_share::numeric, 4),
             'usualPlantShare', round(us.plant_share::numeric, 4),
             -- stopped right now: the alert step's dead string (the "Panels stopped" mail), since when;
             -- one back while the rest of its group is still out (clear_at) is not
             'deadSince', da.dead_since) order by u.no) as strings
      from used u
      left join shares td on td.k = 0 and td.sn = u.sn and td.no = u.no
      left join usual us on us.sn = u.sn and us.no = u.no
      left join private.string_alert_state da on da.plant_id = (select id from pl) and da.sn = u.sn and da.no = u.no and da.dead and da.clear_at is null
     group by u.sn
  ),
  -- a string still stopped with no power in the 15 days: shown, added after the check so it never
  -- changes what the others are compared with (SOLAR-805)
  gone as (
    select da.sn, jsonb_agg(jsonb_build_object('no', da.no, 'todayKwh', 0, 'deadSince', da.dead_since) order by da.no) as strings
      from private.string_alert_state da
     where da.plant_id = (select id from pl) and da.dead and da.clear_at is null
       and not exists (select 1 from used u where u.sn = da.sn and u.no = da.no)
     group by da.sn
  ),
  chk as (
  -- the check itself: plants.string_check (SOLAR-794); the inverters not reporting and night are
  -- the plant's answer's, as the page shows them (SOLAR-817): of the inverters the page lists (a
  -- reading in 2 days, api_inverters), one the answer does not name yet is not reporting, as on the page
  select plants.string_check(jsonb_build_object(
    -- the plant's day the figures are for: a page past midnight does not show yesterday's (SOLAR-802)
    'day', public.today_tz((select tz from z))::text,
    'silent', coalesce((select jsonb_agg(i.sn order by i.sn) from plants.inverter_info i
                         left join plants.now n on n.plant = i.plant_id
                        where i.plant_id = (select id from pl)
                          -- one waiting for its first upload since a reconnect (SOLAR-899): its strings are not today's
                          and coalesce(n.answer->'inverters'->i.sn->>'state', 'not_reporting') in ('not_reporting', 'waiting')
                          and exists (select 1 from public.readings r where r.sn = i.sn and r.plant_id = i.plant_id
                                         and r.ts > (select nw from t) - 2 * 86400)), '[]'::jsonb),
    'night', (select (n.answer->>'night')::boolean from plants.now n where n.plant = (select id from pl)),
    'historyDays', (select n from hist),
    'todayKwh', coalesce((select max(plant_kwh) from shares where k = 0), 0)::numeric,   -- unrounded: usualKwh is a share of it (SOLAR-802)
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', i.sn,
        'battFull', coalesce(b.full, false),
        'lastTs', l.ts,
        'strings', i.strings) order by i.sn)
      from inv i left join batt b on b.sn = i.sn left join last l on l.sn = i.sn), '[]'::jsonb))) as r
  )
  select case when not exists (select 1 from gone) then c.r
              else c.r || jsonb_build_object('inverters', (
                select jsonb_agg(case when e.v is null then jsonb_build_object('sn', g.sn, 'strings', g.strings)
                                      when g.sn is null then e.v
                                      else e.v || jsonb_build_object('strings', (e.v->'strings') || g.strings) end
                                 order by coalesce(e.v->>'sn', g.sn))
                  from (select v from jsonb_array_elements(c.r->'inverters') v) e
                  full join gone g on g.sn = e.v->>'sn')) end
    from chk c
$function$;

CREATE OR REPLACE FUNCTION public.api_equipment(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
-- Equipment's inverter list (SOLAR-716): each inverter's newest row with its strings. Only the
-- Equipment tab shows it, so the overview no longer sends it every minute. SOLAR-802: the figures
-- Equipment shows, worked out here: { inverters, battery }. A string's today is its 5-minute blocks'
-- kWh (plants.string_5m, the string check's source); temperatures whole degrees; battery: modules,
-- packs (packSns: the inverters whose pack rows are shown), Ah, the hottest pack read now and
-- whether a temperature sensor is not reading (sensorOff), from the same rows. api_inverters is its
-- inverters, for an older app.
declare
  v_plant bigint := public.my_plant(p_plant);
  -- a variable, not now() in the query, so the planner cuts to the last 2 days
  v_floor bigint := extract(epoch from now())::bigint - 2 * 86400;
  v_ts    bigint;
  v_lo    bigint;  -- start of v_ts's local day: day counters count from here
  v_from  bigint;  -- the inverter list's window: the 2-day floor, or v_ts's day if older
  v_glo   bigint;  -- start of the plant's local today: a counter from before it is not today's (D1)
  v_out   jsonb;
  v_5m    boolean := false;  -- no raw minute left (silent past 8 days): the newest blocks (SOLAR-790 step 4, plan 2)
  -- a block keeps the inverter's own battery sign; the raw readings' batt_w is + = charging (plants.block_rows)
  v_pos_out boolean := coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = v_plant), 'discharging') = 'discharging';
begin
  select max(ts) into v_ts from public.readings where plant_id = v_plant and ts > v_floor;
  if v_ts is null then
    -- nothing in 2 days (outage, or a plant that stopped): look further back
    select max(ts) into v_ts from public.readings where plant_id = v_plant;
  end if;
  if v_ts is null then
    -- past the 8 days of raw minutes: each inverter's newest block read live and its strings, the block's
    -- time (SOLAR-790 plan 2: plants.inverter_5m, plants.string_5m)
    select max(f.ts) into v_ts from plants.inverter_5m f where f.plant_id = v_plant and f.sn <> '' and f.live_s > 0;
    v_5m := v_ts is not null;
  end if;
  v_lo := public.day_start_epoch_tz((to_timestamp(v_ts) at time zone public.plant_tz(v_plant))::date, public.plant_tz(v_plant));
  v_from := least(v_floor, v_lo);
  -- a variable, not a CTE join: joined, the bound is unknown at plan time and the
  -- scan ran 18 ms instead of 2 (measured 2026-11-24)
  v_glo := public.day_start_epoch_tz(public.today_tz(public.plant_tz(v_plant)), public.plant_tz(v_plant));

  -- each known inverter's own last row in the window (SOLAR-555). An inverter the poller
  -- left out of the newest minute (SOLAR-296) keeps its day totals and its readAt. A row from
  -- before the plant's today (silent since yesterday) lists the inverter with no today counters
  -- (D1). Bounds are variables, not a join to a CTE, so each probe opens only the window's
  -- partitions (sn_ts index).
  with r as (
    select x.*, x.ts >= v_glo as is_today from plants.inverter_info i
      cross join lateral ((select rd.sn, rd.ts, rd.status, rd.pv_w, rd.pv_today_kwh, rd.pv_total_kwh, rd.batt_w, rd.batt_soc, rd.batt_voltage_v, rd.batt_current_a, rd.batt_temp_c,
                                  rd.batt_chg_today_kwh, rd.batt_dischg_today_kwh, rd.batt_chg_total_kwh, rd.batt_dischg_total_kwh,
                                  rd.batt2_soc, rd.batt2_voltage_v, rd.batt2_current_a, rd.batt2_power_w, rd.batt2_temp_c,
                                  rd.grid_w, rd.grid_import_today_kwh, rd.grid_export_today_kwh, rd.grid_import_total_kwh, rd.grid_export_total_kwh,
                                  rd.grid_freq_hz, rd.grid_pf, rd.grid_volt_v, rd.grid_volt_l2_v, rd.grid_volt_l3_v, rd.grid_relay_status,
                                  rd.load_w, rd.load_today_kwh, rd.load_total_kwh, rd.load_freq_hz,
                                  rd.output_w, rd.output_volt_v, rd.output_volt_l2_v, rd.output_volt_l3_v, rd.output_freq_hz, rd.device_time, false as from5
                             from public.readings rd
                            where not v_5m and rd.sn = i.sn and rd.plant_id = v_plant and rd.ts >= v_from and rd.ts <= v_ts
                            order by rd.ts desc limit 1)
                          union all
                          -- the same figures from the block: its average watts over the seconds it covers, the
                          -- battery's last charge, the volts' and hertz' mid-range, the lifetime counters at its
                          -- last live reading; what a block does not keep (status, relay, phases L2/L3, day
                          -- counters, the second bank) is none
                          (select f.sn, f.ts, null::integer, f.pv_wh * 3600 / nullif(f.covered_s, 0), null::float8, f.pv_total,
                                  (case when v_pos_out then f.batt_neg_wh - f.batt_pos_wh else f.batt_pos_wh - f.batt_neg_wh end) * 3600 / nullif(f.covered_s, 0), f.soc_last,
                                  f.batt_v_avg, null::float8, f.batt_c_max,
                                  null::float8, null::float8, f.batt_chg_total, f.batt_dis_total,
                                  null::float8, null::float8, null::float8, null::float8, null::float8,
                                  (f.grid_pos_wh - f.grid_neg_wh) * 3600 / nullif(f.covered_s, 0), null::float8, null::float8, f.grid_in_total, f.grid_out_total,
                                  (f.grid_hz_min + f.grid_hz_max) / 2, null::float8, f.grid_v_avg, null::float8,
                                  null::float8, null::text,
                                  f.load_wh * 3600 / nullif(f.covered_s, 0), null::float8, f.load_total, null::float8,
                                  null::float8, (f.out_v_min + f.out_v_max) / 2, null::float8, null::float8,
                                  (f.out_hz_min + f.out_hz_max) / 2, null::text, true
                             from plants.inverter_5m f
                            -- any age, so an inverter silent a day before the rest is still listed; a block
                            -- with no live reading (the brand's history only) is no new reading
                            where v_5m and f.sn = i.sn and f.plant_id = v_plant and f.ts <= v_ts
                              and f.live_s > 0
                            order by f.ts desc limit 1)) x
     where i.plant_id = v_plant
  ),
  -- the hold as stored (the pace it last had), even when the newest reading is old: a page view never
  -- works it out (SOLAR-790)
  hold as materialized (select h.sn, h.hold_s from private.hold_s(v_plant, extract(epoch from now())::bigint, 'live') h),   -- once, not per inverter
  st as (
    select s.sn, jsonb_agg(jsonb_build_object('id', null, 'no', s.no, 'power', s.power_w, 'voltage', s.volt_v, 'current', s.current_a,
             'today', case when r.is_today and s.ts >= v_glo then
                        (select coalesce(sum(b.wh), 0)::numeric / 1000 from plants.string_5m b
                          where b.plant_id = v_plant and b.sn = s.sn and b.no = s.no and b.ts >= v_glo) end) order by s.no) as strings
      -- the inverter's newest strings at or before its row, at most its usual upload gap older
      -- (upload_hold): a slow logger's skipped minutes have a reading but no strings row (SOLAR-785)
      from r cross join lateral (select max(x.ts) as ts from public.strings x
                                  where x.plant_id = v_plant and x.sn = r.sn and x.ts >= v_from and x.ts <= v_ts
                                    and x.ts <= r.ts
                                    and x.ts >= r.ts - coalesce((select h.hold_s from hold h where h.sn = r.sn), 360)) l
      join public.strings s on s.plant_id = v_plant and s.sn = r.sn and s.ts = l.ts
     where s.ts >= v_from and s.ts <= v_ts
     group by s.sn
  ),
  -- a block's strings: the inverter's newest string blocks at or before it, at most 15 min older (the
  -- longest upload hold): their average watts over the seconds covered, average volts, and amps from the
  -- two (a block keeps no amps; SOLAR-790 plan 2: plants.string_5m)
  st5 as (
    select y.sn, jsonb_agg(jsonb_build_object('id', null, 'no', y.no, 'power', y.w, 'voltage', y.v,
             'current', y.w / nullif(y.v, 0), 'today', null) order by y.no) as strings
      from (select r.sn, f.no, f.ts, f.wh * 3600 / nullif(f.covered_s, 0) as w, f.volt_avg as v,
                   max(f.ts) over (partition by r.sn) as top
              from r join plants.string_5m f on f.plant_id = v_plant and f.sn = r.sn
                                            and f.ts <= r.ts and f.ts >= r.ts - 900
             where r.from5) y
     where y.ts = y.top
     group by y.sn
  ),
  -- SOLAR-715: each inverter's solar and home use today, the page's figures (the plant's answer,
  -- figures.today, plants.now_build) shared out by the inverter's own 5-minute blocks on the answer's
  -- day (plants.shown_parts), so the rows as shown add up to them; one inverter's is the plant's. Its own
  -- blocks, also where history stored summed stands for the plant (plants.block_rows hides them there).
  -- Only the inverters with a row on the answer's day share it; the others have none (D1)
  -- (the answer's inverter states too: plants.now read once, SOLAR-842)
  a as (select x.answer->'figures'->'today' as t, (x.answer->>'dayStart')::bigint as lo, (x.answer->>'nextMidnight')::bigint as hi,
               x.answer->'inverters' as st
          from plants.now x where x.plant = v_plant),
  td as (
    select array_agg(r.sn order by r.sn) as sns, array_agg(o.pv order by r.sn) as pv, array_agg(o.ld order by r.sn) as ld
      from a, r left join (select b.sn, sum(b.pv_wh)::float8 as pv, sum(b.load_wh)::float8 as ld
                             from a, plants.inverter_5m b where b.plant_id = v_plant and b.ts >= a.lo and b.ts < a.hi and b.sn <> '' group by b.sn) o on o.sn = r.sn
     where r.ts >= a.lo
  ),
  tp as (
    select u.sn, u.pv, u.ld, a.lo
      from td, a, unnest(td.sns, plants.shown_parts((a.t->>'pv')::float8, td.pv), plants.shown_parts((a.t->>'load')::float8, td.ld)) u(sn, pv, ld)
  ),
  inv as (
    select r.sn,
           jsonb_build_object(
             'sn', r.sn, 'alias', coalesce(m.alias, r.sn), 'model', m.model, 'status', r.status, 'gsn', m.gsn,
             -- on_time, late, waiting (SOLAR-899) or not_reporting, from the plant's answer the battery checks below read (SOLAR-802)
             'state', coalesce((select a.st->r.sn->>'state' from a), 'not_reporting'),
             'soft', m.soft_ver, 'hmi', m.hmi_ver, 'commType', m.comm_type,
             -- when the inverter took this reading, epoch seconds; a 5-minute logger can be minutes behind (0075)
             -- guarded: one malformed device_time must not take the whole snapshot down with a cast error
             -- from a 5-minute row: its slot's start
             'readAt', case when r.from5 then r.ts
                            else extract(epoch from (private.device_ts(r.device_time) at time zone public.plant_tz(v_plant)))::bigint end,
             'pv', jsonb_build_object('power', round(r.pv_w), 'today', case when r.ts >= tp.lo then tp.pv end, 'total', r.pv_total_kwh, 'strings', coalesce(st.strings, st5.strings, '[]'::jsonb),
                     -- inputs the inverter reports, wired or not (0061); the page shows the rest as unused
                     'stringSlots', m.string_slots),
             'battery', jsonb_build_object(
               'power', round(abs(r.batt_w)), 'signedPower', round(r.batt_w),
               'soc', r.batt_soc, 'voltage', r.batt_voltage_v, 'current', r.batt_current_a, 'temperature', round(plants.batt_temp(r.batt_temp_c)::numeric), 'tempWord', plants.batt_temp_word(r.batt_temp_c),
               'capacity', m.capacity_ah, 'numberOfBatteries', m.number_of_batteries,
               'todayCharged', case when r.is_today then r.batt_chg_today_kwh end,
               'todayDischarged', case when r.is_today then r.batt_dischg_today_kwh end,
               'totalCharged', r.batt_chg_total_kwh, 'totalDischarged', r.batt_dischg_total_kwh,
               -- second bank (the API's *2 fields), only when the firmware reports one (0042)
               'bank2', case when r.batt2_soc is not null then jsonb_build_object(
                 'soc', r.batt2_soc, 'voltage', r.batt2_voltage_v, 'current', r.batt2_current_a,
                 'power', r.batt2_power_w, 'temperature', round(plants.batt_temp(r.batt2_temp_c)::numeric)) end),
             'grid', jsonb_build_object(
               'power', round(r.grid_w), 'direction', case when r.grid_w >= 0 then 'importing' else 'exporting' end,
               'todayImport', case when r.is_today then r.grid_import_today_kwh end,
               'todayExport', case when r.is_today then r.grid_export_today_kwh end,
               'totalImport', r.grid_import_total_kwh, 'totalExport', r.grid_export_total_kwh,
               'frequency', r.grid_freq_hz, 'powerFactor', r.grid_pf,
               'voltage', r.grid_volt_v, 'relay', r.grid_relay_status,
               -- one entry per phase this inverter reports (L1 [, L2, L3])
               'voltages', (select jsonb_agg(v) from unnest(array[r.grid_volt_v, r.grid_volt_l2_v, r.grid_volt_l3_v]) v where v is not null)),
             'load', jsonb_build_object('power', round(r.load_w), 'today', case when r.ts >= tp.lo then tp.ld end, 'total', r.load_total_kwh, 'frequency', r.load_freq_hz),
             'output', jsonb_build_object('power', round(r.output_w), 'voltage', r.output_volt_v, 'frequency', r.output_freq_hz,
               'voltages', (select jsonb_agg(v) from unnest(array[r.output_volt_v, r.output_volt_l2_v, r.output_volt_l3_v]) v where v is not null))) as snap,
           coalesce(m.ord, 9999) as ord
      from r left join plants.meta_info m on m.sn = r.sn left join st on st.sn = r.sn left join st5 on st5.sn = r.sn left join tp on tp.sn = r.sn
  ),
  -- the inverters with a battery (a module count, else a charge read), in list order; reading: not
  -- "not reporting" by the plant's answer (plants.now, SOLAR-705 R1)
  bi as (
    select r.sn, coalesce(m.ord, 9999) as ord, coalesce(m.number_of_batteries, 1) as nb, coalesce(m.capacity_ah, 0) as ah,
           r.batt_soc as soc, plants.batt_temp(r.batt_temp_c) as t, plants.batt_temp_word(r.batt_temp_c) as word,
           plants.batt_temp(r.batt2_temp_c) as t2, plants.batt_temp_word(r.batt2_temp_c) as word2,
           r.batt2_soc is not null as two, r.batt2_soc as soc2,
           -- reports a second bank at all (a charge, volts or a temperature): it takes part in that bank's sensor check
           coalesce(r.batt2_soc, r.batt2_voltage_v, r.batt2_temp_c) is not null as has2,
           -- one waiting since a reconnect (SOLAR-899) holds its old reading: not judged
           coalesce((select a.st->r.sn->>'state' from a), 'not_reporting') not in ('not_reporting', 'waiting') as reading
      from r left join plants.meta_info m on m.sn = r.sn
     where coalesce(m.number_of_batteries, 1) > 0 or r.batt_soc > 0
  ),
  sh as (select coalesce((select c.battery_banks = 'shared' from public.plant_cfg(v_plant) c), false) as shared),
  -- each bank an inverter reports (a second one only when it reads its charge), for its sensor (SOLAR-828)
  bk as (select bi.reading, b.no, b.soc, b.t from bi cross join lateral (values (1, bi.soc, bi.t), (2, bi.soc2, bi.t2)) b(no, soc, t)
          where b.no = 1 or bi.has2),
  -- a shared pack's rows under the inverter that reads its sensor (the slaves read -100); one whose
  -- answer came back empty this minute is likely it; else the first
  pk as (
    select bi.* from bi, sh where not sh.shared
    union all
    (select bi.* from bi, sh where sh.shared order by bi.t is null, bi.t is null and bi.soc is not null, bi.ord, bi.sn limit 1)
  ),
  -- the hottest pack read now (SOLAR-794's word), a second bank's too
  -- (each bank only with its own charge read)
  hp as (select x.t, x.word from bi cross join lateral (values (case when bi.soc is not null then bi.t end, bi.word),
                                                               (case when bi.two then bi.t2 end, bi.word2)) x(t, word)
          where bi.reading and x.t is not null order by x.t desc limit 1)
  select jsonb_build_object(
    'inverters', coalesce((select jsonb_agg(snap order by ord, sn) from inv), '[]'::jsonb),
    'battery', jsonb_build_object(
      'modules', coalesce((select case when sh.shared then max(bi.nb) else sum(bi.nb) end from bi, sh group by sh.shared), 0),
      'ah', round(coalesce((select case when sh.shared then max(bi.ah) else sum(bi.ah) end from bi, sh group by sh.shared), 0)::numeric),
      'packs', coalesce((select sum(case when pk.two then 2 else 1 end) from pk), 0),
      'packSns', coalesce((select jsonb_agg(pk.sn order by pk.ord, pk.sn) from pk), '[]'::jsonb),
      'temp', (select round(hp.t::numeric) from hp), 'tempWord', (select hp.word from hp),
      -- a sensor not reading, judged bank by bank on the inverters reading now with that bank's charge
      -- read: a shared pack has one sensor (its slaves read -100), so it is judged only when every one
      -- of them answered
      'sensorOff', coalesce((select bool_or(x.off) from (
                               select count(*) filter (where bk.soc is not null) > 0
                                      and case when sh.shared
                                               then count(*) filter (where bk.soc is not null) = count(*)
                                                    and count(*) filter (where bk.soc is not null and bk.t is not null) = 0
                                               else count(*) filter (where bk.soc is not null and bk.t is null) > 0 end as off
                                 from bk, sh where bk.reading group by sh.shared, bk.no) x), false)))
    into v_out;
  return v_out;
end $function$;
