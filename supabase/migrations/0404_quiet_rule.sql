-- SOLAR-806: one rule for a quiet plant, on one clock (the poll minute its newest upload first
-- reached us). plants.quiet: from 15 min with no new reading Delayed, from 60 min Offline and the
-- "No readings" alert. now_build: an inverter quiet 15 min makes the plant Delayed (late under that
-- stays Live), Offline only when every inverter is quiet 60 min; the answer adds detail (the newest
-- reading's time, or how many of how many are quiet) and faded (the live watts are old). The plant
-- menu's states carry both. email_sweep's "No readings" asks the same rule.

CREATE OR REPLACE FUNCTION plants.quiet(p_since bigint, p_at bigint, p_rhythm integer DEFAULT 0)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-806: the one rule for a plant or an inverter with no new reading since p_since (the poll
  -- minute its newest upload first reached us), at p_at: from 60 min 'offline' (the header's word
  -- and the "No readings" alert), from 15 min 'delayed' (a slow logger: its own pace plus 3 min),
  -- else null; null with no time to judge (now_build passes 0 for an inverter not seen: offline)
  select case when p_at - p_since >= 3600 then 'offline'
              when p_at - p_since >= greatest(900, p_rhythm + 180) then 'delayed' end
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
  due bigint := nxt;
  last_ts bigint;
  inv record;
  invs jsonb := '{}'::jsonb;
  n_inv int := 0; n_late int := 0; n_off int := 0; n_dead int := 0; last_dev bigint; q text; detail jsonb; faded boolean; by_step boolean; turn_ok boolean := false;
  st text; rh int; age bigint; holds jsonb;
  status text; reason text; login text;
  words text[]; n_links int; all_gone boolean; last_try timestamptz;
  g_ts bigint; g_on boolean; g_now text; kind text; uses boolean; ask boolean := false; ask_off boolean := false; since bigint;
  -- G3: the grid on this many days while "Uses the grid" is off asks to turn it back on (the app says it, SOLAR-808)
  back_days int := 7; lv jsonb;
  volt double precision;
  batt jsonb; to_empty int; to_full int; fresh bigint;
  live jsonb; l_ts bigint; l_w double precision; l_soc double precision; l_sign int;
  g_lo bigint; g3_lo bigint;
  t record; ic record; today jsonb; wait jsonb; hb boolean; kept jsonb; cut bigint; newday boolean; again boolean;
  m record;
  fl double precision[];
  fetching boolean; gaps jsonb;
  -- the plant's own second of each 5 minutes for the trends and flows, so the plants' 5-minute
  -- work spreads over the 5 minutes (SOLAR-715)
  slot bigint := ((now_s - p_plant % 300) / 300) * 300 + p_plant % 300;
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
    if st = 'not_reporting' then n_off := n_off + 1; elsif st = 'late' then n_late := n_late + 1; end if;
    if q = 'offline' then n_dead := n_dead + 1; end if;
    -- the alert step's upload when its clock rules, not the raw sample it set aside
    if by_step then inv.dev := inv.a_dev; end if;
    last_dev := greatest(last_dev, least(inv.dev, inv.seen));   -- a clock ahead: never a time to come
    -- some inverter not yet quiet at the plant's midnight: the app may show the new day's 0 then
    turn_ok := turn_ok or plants.quiet(coalesce(inv.seen, 0), nxt, rh) is null;
    -- the grid's voltage (SOLAR-804): the first reporting inverter whose newest reading, in the last
    -- 15 min, has the grid on (public.grid_live); one not reporting may repeat an old upload
    if volt is null and st <> 'not_reporting' and inv.ts > now_s - 900 and public.grid_live(inv.gv) then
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
    due := least(due, now_s + 60);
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
    if l_ts is not null and l_w is not null and fresh is not null
       and abs(l_w) >= 200 and c.battery_kwh > 0 and c.battery_reserve_pct is not null and l_soc is not null then
      if l_w < 0 then
        to_empty := round(greatest(l_soc - c.battery_reserve_pct, 0) / 100.0 * c.battery_kwh / (abs(l_w) / 1000.0) * 60);
      else
        to_full := round(greatest(100 - l_soc, 0) / 100.0 * c.battery_kwh / (l_w / 1000.0) * 60);
      end if;
    end if;
    batt := jsonb_build_object(
      'dir', case when l_sign is null then 'unknown' when l_sign > 0 then 'charging' when l_sign < 0 then 'discharging' else 'idle' end,
      'w', l_w, 'soc', l_soc, 'toEmpty', to_empty, 'toFull', to_full);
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
  -- D4: every 5 min, and at once on a new day, whoever builds it, so no minute shows today's figures
  -- with yesterday's trends; a reader's save leaves the 5-minute ones to the job (p_trends)
  tick := newday or o.trends_at is null or (p_trends and extract(epoch from o.trends_at) < slot);
  -- SOLAR-715: today's flows from the day's 5-minute blocks, with the trends and whenever the sums
  -- are made again, brought down to today's totals at each build as a past day's are (day_split)
  n.flows := case when again or tick then jsonb_build_object('f', coalesce(plants.day_flows_raw(p_plant, d), '{}')) else o.flows end;
  if t.k > 0 then
    fl := plants.day_split(array(select x::float8 from jsonb_array_elements_text(n.flows->'f') x),
                           array[round(t.pv::numeric, 2), round(t.load::numeric, 2), round(t.imp::numeric, 2),
                                 round(t.exp::numeric, 2), round(t.chg::numeric, 2), round(t.dischg::numeric, 2)]::float8[],
                           coalesce(c.has_battery, true), coalesce(kind, '') <> 'off_grid');
    -- from the kWh as sent below, so a figure printed from them agrees (SOLAR-729)
    select * into m from plants.day_ratios(round(t.load::numeric, 2)::float8, round(t.imp::numeric, 2)::float8, c.tariff_import);
    today := jsonb_build_object(
      'pv', round(coalesce(t.pv, 0)::numeric, 2), 'load', round(coalesce(t.load, 0)::numeric, 2),
      'imp', round(coalesce(t.imp, 0)::numeric, 2), 'exp', round(coalesce(t.exp, 0)::numeric, 2),
      'chg', round(coalesce(t.chg, 0)::numeric, 2), 'dischg', round(coalesce(t.dischg, 0)::numeric, 2),
      -- one formula (plants.day_ratios): what the house used that the grid did not supply, at the rate
      'saved', round(m.saved::numeric, 2),
      'independence', round(m.independence::numeric, 1),
      'flows', jsonb_build_object(
        'pvHome', round(fl[1]::numeric, 4), 'pvBatt', round(fl[2]::numeric, 4), 'pvGrid', round(fl[3]::numeric, 4),
        'battHome', round(fl[4]::numeric, 4), 'battGrid', round(fl[5]::numeric, 4),
        'gridHome', round(fl[6]::numeric, 4), 'gridBatt', round(fl[7]::numeric, 4)));
  end if;
  -- SOLAR-753: a sending plant's today before its first reading reads 0 (R0; Saved none with no
  -- rate), waiting: true, no reading behind it (SOLAR-799, was the app's). Sent as today then, and as
  -- figures.turn, what the app shows from the plant's midnight until the new day's answer, while the
  -- newest reading is not yet quiet at that midnight (faded, SOLAR-806). The build that fades the
  -- plant sends neither: a dash.
  if status in ('live', 'delayed') and not faded then
    select * into m from plants.day_ratios(0, 0, c.tariff_import);
    wait := jsonb_build_object('pv', 0, 'load', 0, 'imp', 0, 'exp', 0, 'chg', null, 'dischg', null,
      'saved', m.saved, 'independence', null, 'flows', null, 'trend', null, 'waiting', true);
  end if;
  today := coalesce(today, wait);

  -- SOLAR-715: every figure from one place (plants.now_figures). The finished days' part (n.base)
  -- is worked out once a day, in the build that turns the day, and again when its rows change
  -- (plants.base_version: a day row built again by plants.day_energy_run after a refill, the
  -- brand's finished row or a battery or grid setting; a brand month row synced)
  n.base := case when not p_full and not newday and o.base->'v' = plants.base_version(p_plant)
                 then o.base else plants.now_base(p_plant, d) end;
  -- today's trend from the kWh as sent in today (to 0.01), so its shown figure is the tile's (SOLAR-794)
  fig := plants.now_figures(p_plant, p_at, n.base, today, case when not tick then o.trends end,
                            case when t.k > 0 then array[round(t.pv::numeric, 2), round(t.load::numeric, 2), round(t.imp::numeric, 2)]::float8[] end, ic.life);
  n.trends := fig->'trends';
  -- D3: a plant with no grid shows nothing imported or exported today, its independence and saved
  -- from that (SOLAR-799, was the app's); the periods keep what was read, as the finished day will
  if kind = 'off_grid' and t.k > 0 then
    select * into m from plants.day_ratios(round(t.load::numeric, 2)::float8, 0, c.tariff_import);
    fig := jsonb_set(fig, '{today}', fig->'today' || jsonb_build_object('imp', 0, 'exp', 0,
      'saved', round(m.saved::numeric, 2), 'independence', round(m.independence::numeric, 1)));
  end if;
  -- SOLAR-794: whether the page shows a battery (was the app's): the owner's or detection's
  -- setting; not decided, once a charge reads (a home with none read as a dead battery at 0 W,
  -- SOLAR-348); null before any saved minute (the box stays, SOLAR-623)
  hb := case when c.has_battery is not null then c.has_battery
             when last_ts is null then null
             else coalesce((coalesce(live, o.answer->'live')->>'soc')::float8 > 0, false) end;
  -- SOLAR-800: today's Where it went as every card shows it, from today as shown (plants.day_shares)
  if jsonb_typeof(fig->'today'->'flows') = 'object' then
    -- today's totals as the cards show them: a kWh below 0 reads 0 (SOLAR-714)
    fig := jsonb_set(fig, '{today,split}', plants.day_shares(fig->'today'->'flows',
      (select jsonb_object_agg(x.key, case when jsonb_typeof(x.value) = 'number' then to_jsonb(greatest(x.value::text::numeric, 0)) else x.value end)
         from jsonb_each((fig->'today') - 'flows'::text - 'trend'::text) x),
      coalesce(hb, true), coalesce(kind, '') <> 'off_grid'));
  end if;
  n.trends_at := case when tick then p_at else o.trends_at end;
  -- trends left to the job by a reader's save are due now, not at the next slot
  due := least(due, case when tick or extract(epoch from n.trends_at) >= slot then slot + 300 else now_s end);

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
  if fetching then due := least(due, now_s + 60); end if;

  -- SOLAR-806: what the header adds: every inverter quiet, the newest reading's own time; some, how
  -- many of how many (faded: above).
  if status in ('delayed', 'offline') then
    detail := case when n_inv = 0 or n_off = n_inv then jsonb_build_object('lastAt', coalesce(last_dev, last_ts))
                   else jsonb_build_object('notReporting', n_off, 'total', n_inv) end;
  end if;
  n.due_at := to_timestamp(greatest(due, now_s + 1));
  lv := coalesce(live, o.answer->'live');
  n.answer := jsonb_build_object(
    'at', now_s, 'day', d, 'dayStart', lo, 'nextMidnight', nxt, 'tz', tz,
    'status', status, 'reason', reason, 'login', login, 'detail', detail, 'faded', faded,
    'brand', (select b2.display_name from plants.brands b2 where b2.code = plants.brand_of(p_plant)),
    'lastTs', last_ts,
    -- L1: live watts and charge; nothing read in 2 days keeps the last sample. SOLAR-808: with the
    -- share of the panels' size the solar is giving (pvPct) and of the home from solar (homeSolarPct).
    -- SOLAR-802: the kWh the battery holds at that charge, of the pack size the screens use
    -- (public.plant_cfg, as api_overview's battCapacity: the calibration plant's comes from config)
    'live', case when jsonb_typeof(lv) = 'object' then lv || jsonb_build_object(
      'battStoredKwh', (select (lv->>'soc')::numeric * k.battery_kwh::numeric / 100
                          from public.plant_cfg(p_plant) k where k.battery_kwh > 0 and lv->>'soc' is not null),
      'pvPct', case when c.system_kwp > 0 and lv->>'pv' is not null then round((lv->>'pv')::numeric / 10 / c.system_kwp::numeric) end,
      'homeSolarPct', case when (lv->>'load')::numeric > 50
                           then round(least((lv->>'load')::numeric, greatest(0, coalesce((lv->>'pv')::numeric, 0))) / (lv->>'load')::numeric * 100) end) else lv end,
    'inverters', invs, 'late', n_late, 'notReporting', n_off, 'total', n_inv,
    'grid', jsonb_build_object('now', g_now, 'at', g_ts, 'kind', kind, 'uses', uses, 'since', since, 'askBack', ask, 'askBackDays', back_days,
      -- SOLAR-804: the app reads these, not its own rules
      'askOff', ask_off, 'gridOff', kind = 'outage', 'usesGrid', uses is distinct from false,
      'volt', case when kind <> 'off_grid' then volt end,
      'exports', kind <> 'off_grid' and coalesce(c.tariff_export, 0) > 0),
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

CREATE OR REPLACE FUNCTION public.api_plant_states()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', pu.plant_id,
           -- the plant menu's status word only (plantStatus, StatusPill; Settings' zone and brand), not
           -- every plant's figures (SOLAR-794)
           'state', (select jsonb_object_agg(e.k, e.v) from jsonb_each(n.answer) e(k, v)
                      where e.k in ('at', 'day', 'tz', 'status', 'reason', 'login', 'brand', 'lastTs', 'inverters', 'total', 'late', 'notReporting', 'detail', 'faded')),
           'sync', history.progress(pu.plant_id))                              -- SOLAR-686 H16
         order by pu.linked_at, pu.plant_id), '[]'::jsonb)
    from plants.user_plants pu
    left join plants.now n on n.plant = pu.plant_id
   where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
$function$;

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
  rd_plant bigint[]; rd_at bigint[];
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

  -- No readings (SOLAR-772): 60 minutes with no newer upload saved (plants.quiet, SOLAR-806), for the plant or one inverter,
  -- the same for every upload pace. The 60 end at the last finished minute, never this run's clock:
  -- the plant's last alert step (stepped_ts), or the last good try of the login that reads it, one
  -- minute back as the mark can land in the next (a plant whose loggers answer without an upload
  -- time saves no row, so its step stops). The saved readings themselves are asked, so one whose step
  -- has not run counts. Only while the brand answers that login (poll_jobs_v2's pick), not during
  -- an outage of the brand (that has its own message), nor for 60 minutes after one or after the
  -- plant started again (0174).
  begin
    -- The reading logins are looked up only when a plant or inverter quiet 59 minutes by the clock
    -- (a step can be a minute ahead of it) could be told: an open seat and a login that may read it, answering now (SOLAR-774)
    if exists (
      select 1 from (
        select x.plant_id from private.plant_alert_state x
         where not x.stale and plants.quiet(coalesce(x.new_ts, x.last_dev), now_s + 60) = 'offline'
        union
        select i.plant_id from private.inverter_alert_state i join private.plant_alert_state x on x.plant_id = i.plant_id
         where not i.stale and plants.quiet(coalesce(i.new_ts, i.last_dev), now_s + 60) = 'offline'
           and not x.stale and x.stepped_ts > now_s - 180
           and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)) q
       where exists (select 1 from billing.seats se
                      where se.plant = q.plant_id and se.chosen_at <= now() and (se.closed_at is null or se.closed_at > now()))
         and exists (select 1 from plants.login_info a
                      where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes'
                        and (exists (select 1 from plants.list_info l where l.login = a.id and l.plant = q.plant_id and l.gone_at is null)
                             or a.kind = 'share' and exists (select 1 from plants.claim_info c where c.plant = q.plant_id)))) then
      select array_agg(k.plant), array_agg(extract(epoch from date_trunc('minute', a.last_try_at))::bigint - 60) into rd_plant, rd_at
        from (select distinct on (x.plant) x.plant, x.lane from billing.reading_routes_set(now()) x
               order by x.plant, x.via_share, x.since, x.lane) k
        join plants.login_info a on a.id = k.lane
       where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes';
    end if;
    -- planned only then: the checks read the day parts of readings, and planning them costs (SOLAR-774).
    -- w.since is never over 3,900 s back: the fixed bound only keeps the older days out of the plan
    if rd_plant is not null then
    for r in
      select s.plant_id, s.last_dev from private.plant_alert_state s
        join unnest(rd_plant, rd_at) as t(plant, at) on t.plant = s.plant_id
       cross join lateral (select greatest(t.at, s.stepped_ts) - 3600 as since) w   -- plants.quiet's 60 min
       where not s.stale and plants.quiet(coalesce(s.new_ts, s.last_dev), w.since + 3600) = 'offline'
         and not coalesce((select extract(epoch from max(private.device_ts(x.device_time)) at time zone plants.tz(s.plant_id)) > s.last_dev
                             from public.readings x where x.plant_id = s.plant_id and x.ts > w.since and x.ts > now_s - 4000
                              and private.device_ts(x.device_time) is not null), false)
         and not coalesce(s.started_at > w.since and s.started_at <= now_s, false)   -- 0174
         -- A6 (SOLAR-682): the stored reason has its own message, or the fault is ours
         and not private.readings_said_elsewhere(s.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(s.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at <= to_timestamp(w.since)))
       for update of s skip locked
    loop
      update private.plant_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.last_dev,
             stale_clear_at = null
       where plant_id = r.plant_id;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev));
      n_stale := n_stale + 1;
    end loop;
    -- One inverter quiet while another on the plant still reports (0119), so the plant's steps go on
    -- and stepped_ts is the clock. An inverter no longer on the plant is left alone.
    for r in
      select i.plant_id, i.sn, i.last_dev, coalesce(nullif(m.alias, ''), 'Inverter ' || i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        join unnest(rd_plant) as t(plant) on t.plant = i.plant_id
        left join plants.meta_info m on m.sn = i.sn
       cross join lateral (select s.stepped_ts - 3600 as since) w   -- plants.quiet's 60 min
       where not i.stale and plants.quiet(coalesce(i.new_ts, i.last_dev), s.stepped_ts) = 'offline'
         and s.stepped_ts > now_s - 180              -- poll not running is ours, not the inverter's
         and not coalesce((select extract(epoch from max(private.device_ts(x.device_time)) at time zone plants.tz(i.plant_id)) > i.last_dev
                             from public.readings x where x.sn = i.sn and x.plant_id = i.plant_id and x.ts > w.since and x.ts > now_s - 4000
                              and private.device_ts(x.device_time) is not null), false)
         and not coalesce(s.started_at > w.since and s.started_at <= now_s, false)   -- 0174
         and not private.readings_said_elsewhere(i.plant_id)
         and not s.stale and coalesce(s.new_ts, s.last_dev) is not null and plants.quiet(coalesce(s.new_ts, s.last_dev), s.stepped_ts) is null
         and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(i.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at <= to_timestamp(w.since)))
       for update of i skip locked
    loop
      update private.inverter_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
             clear_at = null
       where plant_id = r.plant_id and sn = r.sn;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev, 'inverter', r.inverter));
      n_stale := n_stale + 1;
    end loop;
    end if;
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

revoke all on function plants.quiet(bigint, bigint, integer) from public, anon, authenticated;

-- every stored answer built again on the next run: one saved before this has no detail or faded
update plants.now set due_at = now();
