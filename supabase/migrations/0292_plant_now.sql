-- SOLAR-705: one server answer per plant, built to reports/rework-plant-state.md (signed 29 Nov).
-- plants.now holds it, one row per plant. plants.now_save() builds it when its data changes: a
-- reading saved (poll_commit_batch), a refill day closed (history.step_done), a setting changed,
-- a login's status changed, and, every minute, each row whose due_at has passed (midnight, an
-- inverter turning late, grid evidence going old, trends every 5 min). Screens, alerts and emails
-- read the row; reads are one primary-key lookup per plant.
--
-- The copies it replaces: q_grid_present and email_plant_events (no callers but tests), the
-- per-minute grid vote in email_poll_step, api_overview's grid, battery and phase words, and the
-- grid half of plant_features_detect (the 24 h rule is the server's now, G3).

-- ---------------------------------------------------------------------------------------------
-- 1. Inputs
-- ---------------------------------------------------------------------------------------------

-- R4: "Reconnected" lasts from the reconnect to the first good reading
alter table plants.logins add column if not exists reconnected_at timestamptz;

CREATE OR REPLACE FUNCTION plants.logins_reconnected()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if old.status = 'needs_reconnect' and new.status = 'ok' then new.reconnected_at := now(); end if;
  return new;
end $function$;
create trigger logins_reconnected before update of status on plants.logins
  for each row execute function plants.logins_reconnected();

-- G3: "Uses the grid" is has_grid with features_source = 'user' (the guard trigger sets it).
-- grid_ask_at: when the owner answered "grid on for 7 days, turn it back on?".
alter table public.plant_config add column if not exists grid_ask_at timestamptz;
grant update (has_grid, grid_ask_at) on public.plant_config to authenticated;

-- D5: the refill's days of one plant, without a scan of every plant's
create index if not exists days_plant on history.days (plant, day);

-- ---------------------------------------------------------------------------------------------
-- 2. The stored answer
-- ---------------------------------------------------------------------------------------------
create table plants.now (
  plant        bigint primary key references plants.plants (id) on delete cascade,
  answer       jsonb not null,
  due_at       timestamptz not null,           -- when the answer next changes with no new data
  built_at     timestamptz not null,
  first_read   boolean not null default false,  -- R2: a reading has landed once
  grid_on_at   bigint,                         -- G3: the newest minute grid now read On
  grid_on_from bigint,                         -- G3: when the current On run began (the 7-day ask)
  grid_off_n   integer not null default 0,     -- G3: known-Off minutes since the last On
  grid_seen_ts bigint,                         -- G3: the last minute counted into grid_off_n
  trends       jsonb,                          -- D4, every 5 min
  trends_at    timestamptz,
  sums         jsonb                           -- D3: today's minute sums up to 10 min ago {day, upto, k, pv, ...}
);
create index now_due on plants.now (due_at);
alter table plants.now enable row level security;
revoke all on plants.now from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- 3. Grid: the one rule (G1, G2)
-- ---------------------------------------------------------------------------------------------
-- the evidence's own time joins each minute (G1: under 10 min old means now)
drop function private.grid_minutes(bigint, bigint, bigint);
CREATE OR REPLACE FUNCTION private.grid_minutes(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, present boolean, at bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- G1/G2 (SOLAR-705), per minute: only the rows with the newest device time vote; L1 over 100 V
  -- is On, a dated 0 V or a low voltage is Off, an undated 0 V does not vote, and a minute whose
  -- newest vote is over 10 min old says nothing. A minute with no stored voltage takes the
  -- brand's history: 40 Hz or more is On.
  with voters as (
    select r.ts, r.grid_volt_v, r.device_time
      from public.readings r
     where r.plant_id = p_plant
       and r.ts >= p_from and r.ts < p_to
       and r.grid_volt_v is not null
       and (r.grid_volt_v <> 0 or r.device_time is not null)
  ),
  newest as (
    select v.ts, max(v.device_time) as dt,
           case when max(v.device_time) ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                then extract(epoch from (max(v.device_time)::timestamp at time zone plants.tz(p_plant)))::bigint end as at
      from voters v group by v.ts
  ),
  ours as (
    select v.ts, bool_or(public.grid_live(v.grid_volt_v)) as present, coalesce(min(n.at), v.ts) as at
      from voters v join newest n on n.ts = v.ts
     where v.device_time is not distinct from n.dt
       and (n.at is null or n.at >= v.ts - 600)
     group by v.ts
  ),
  hist as (
    select (h.ts / 60) * 60 as ts, bool_or(h.grid_fac_hz >= 40) as present
      from public.inverter_history h
     where h.plant_id = p_plant
       and h.ts >= p_from and h.ts < p_to
       and h.grid_fac_hz is not null
       -- an owner who said "no grid": the brand's frequency is the inverter's own (G3)
       and not coalesce((select c.features_source = 'user' and c.has_grid = false
                           from plants.settings c where c.plant_id = p_plant), false)
     group by 1
  )
  select o.ts, o.present, o.at from ours o
  union all
  select h.ts, h.present, h.ts from hist h where not exists (select 1 from voters v where v.ts = h.ts)
$function$;

drop function if exists public.q_grid_present(bigint, bigint);
drop function if exists public.email_plant_events(bigint);
-- the trends are the answer's now (D4)
drop function if exists public.api_trends_compare(bigint);

-- the 24 h rule decides off-grid now (G3); detection keeps the battery only
CREATE OR REPLACE FUNCTION public.plant_features_detect(p_plant bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  cur record;
  hb boolean;
  n  bigint;
  v_floor bigint := extract(epoch from now())::bigint - 86400;
begin
  select has_battery, features_source, features_checked_at into cur from public.plant_config where plant_id = p_plant;
  -- features_source = 'user' is the owner's "Uses the grid" answer (SOLAR-705); no screen sets the
  -- battery, so it is still detected then. The battery rarely changes: a day between checks.
  if cur.features_source <> 'default' and cur.features_checked_at > now() - interval '1 day' then
    return jsonb_build_object('plant', p_plant, 'skipped', 'checked today');
  end if;
  select count(*), bool_or((batt_soc between 1 and 100) or coalesce(batt_voltage_v, 0) > 10)
    into n, hb
    from public.readings
   where plant_id = p_plant and ts > v_floor and not carried;
  if n < 30 then
    return jsonb_build_object('plant', p_plant, 'decided', false, 'rows', n);
  end if;
  update public.plant_config
     set has_battery = hb, features_source = case when features_source = 'user' then 'user' else 'detected' end,
         features_updated_at = now()
   where plant_id = p_plant
     and (has_battery is distinct from hb or features_source = 'default');
  update public.plant_config set features_checked_at = now() where plant_id = p_plant;
  return jsonb_build_object('plant', p_plant, 'decided', true, 'hasBattery', hb, 'rows', n);
end $function$;

-- ---------------------------------------------------------------------------------------------
-- 4. Logins (R4)
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION plants.login_word(p_login uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- R4: ok | needs_reconnect | not_answering (10 min, as the brand-down alert) | couldnt_refresh
  -- (our side) | reconnected (until the first good reading); null for a removed login
  select case
    when l.status = 'disabled' then null
    when l.status = 'needs_reconnect' then 'needs_reconnect'
    when l.last_try = 'vendor' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '10 minutes' then 'not_answering'
    when l.last_try = 'ours' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '3 minutes' then 'couldnt_refresh'
    when l.reconnected_at is not null
     and not exists (select 1 from plants.login_plants lp join public.agg_minute a
                        on a.plant_id = lp.plant and a.ts >= extract(epoch from l.reconnected_at)::bigint
                       and coalesce(a.source, 'poller') in ('poller', 'poller_partial')
                      where lp.login = l.id) then 'reconnected'
    else 'ok' end
    from plants.logins l where l.id = p_login
$function$;

-- ---------------------------------------------------------------------------------------------
-- 5. Trends (D4)
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION plants.now_trends(p_plant bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- D4: so far this period against the same slice of the one before, up to the same plant minute.
-- Shown only when the matching day has 90% of its minutes up to now from every inverter (and the
-- finished days before it have figures); else "none". kWh in place of % at 200% or more.
declare
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := (p_at at time zone tz)::date;
  lo bigint := public.day_start_epoch_tz(d, tz);
  cut_s bigint := now_s - lo;
  rate double precision := (select c.tariff_import from public.plant_config c where c.plant_id = p_plant);
  k text;
  cs date; ps date; pa date;
  a_lo bigint; a_cut bigint; w int;
  cur record; prv record; ok boolean;
  out jsonb := '{}'::jsonb;
  fig jsonb;
begin
  foreach k in array array['today', 'week', 'month', 'year'] loop
    cs := case k when 'today' then d when 'week' then date_trunc('week', d)::date
                 when 'month' then date_trunc('month', d)::date else date_trunc('year', d)::date end;
    -- the matching day, and the start of the period before
    pa := case k when 'today' then d - 1 when 'week' then d - 7
                 when 'month' then case when extract(day from (d - interval '1 month'))::int = extract(day from d)::int
                                        then (d - interval '1 month')::date end
                 else case when extract(day from (d - interval '1 year'))::int = extract(day from d)::int
                           then (d - interval '1 year')::date end end;
    ps := case k when 'today' then d - 1 when 'week' then cs - 7
                 when 'month' then (cs - interval '1 month')::date else (cs - interval '1 year')::date end;
    if pa is null then out := out || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
    a_lo := public.day_start_epoch_tz(pa, tz);
    a_cut := a_lo + cut_s;
    w := (cut_s / 60)::int + 1;

    -- coverage of the matching day: every known inverter's minutes plus the brand's refilled ones
    select coalesce(bool_and(n.n + rec.n >= 0.9 * w), false) into ok
      from plants.inverter_info i
      cross join lateral (select count(*) as n from public.readings r
                           where r.sn = i.sn and r.plant_id = p_plant and r.ts >= a_lo and r.ts <= a_cut) n
      cross join lateral (select count(*) as n from public.agg_minute a
                           where a.plant_id = p_plant and a.ts >= a_lo and a.ts <= a_cut and a.source in ('plantfeed', 'invhistory')) rec
     where i.plant_id = p_plant;
    -- the finished days before it need figures too
    if ok and pa > ps then
      ok := (select count(*) from public._plant_day_energy(p_plant, ps, pa - 1) e where e.pv_kwh is not null) >= pa - ps;
    end if;
    if not ok then out := out || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;

    select coalesce(sum(e.pv_kwh), 0) as pv, coalesce(sum(e.load_kwh), 0) as load, coalesce(sum(e.imp_kwh), 0) as imp
      into cur from (
        select e.pv_kwh, e.load_kwh, e.imp_kwh from public._plant_day_energy(p_plant, cs, d - 1) e where cs < d
        union all
        select sum(a.pv_w) / 60000.0, sum(a.load_w) / 60000.0, sum(greatest(a.grid_w, 0)) / 60000.0
          from public.agg_minute a where a.plant_id = p_plant and a.ts >= lo and a.ts <= now_s) e;
    select coalesce(sum(e.pv_kwh), 0) as pv, coalesce(sum(e.load_kwh), 0) as load, coalesce(sum(e.imp_kwh), 0) as imp
      into prv from (
        select e.pv_kwh, e.load_kwh, e.imp_kwh from public._plant_day_energy(p_plant, ps, pa - 1) e where ps < pa
        union all
        select sum(a.pv_w) / 60000.0, sum(a.load_w) / 60000.0, sum(greatest(a.grid_w, 0)) / 60000.0
          from public.agg_minute a where a.plant_id = p_plant and a.ts >= a_lo and a.ts <= a_cut) e;

    fig := jsonb_build_object(
      'pv', plants.now_change(cur.pv, prv.pv),
      'load', plants.now_change(cur.load, prv.load),
      'imp', plants.now_change(cur.imp, prv.imp),
      'saved', case when rate > 0 then plants.now_change(greatest(cur.load - cur.imp, 0) * rate,
                                                         greatest(prv.load - prv.imp, 0) * rate) end,
      -- Independence: the change in its % (never "pts")
      'independence', case when cur.load > 0 and prv.load > 0 then jsonb_build_object('as', 'pct', 'pct',
                        round((least(100, greatest(0, 100 * (1 - cur.imp / cur.load)))
                             - least(100, greatest(0, 100 * (1 - prv.imp / prv.load))))::numeric, 1)) end);
    out := out || jsonb_build_object(k, fig);
  end loop;
  return out;
end $function$;

CREATE OR REPLACE FUNCTION plants.now_change(p_cur double precision, p_prev double precision)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- D4: % change, or the kWh (or money) change when the % is 200 or more or the base was 0
  select case
    when p_prev = 0 and p_cur = 0 then jsonb_build_object('as', 'pct', 'pct', 0, 'delta', 0)
    when p_prev = 0 or abs((p_cur - p_prev) / p_prev) >= 2
      then jsonb_build_object('as', 'delta', 'pct', case when p_prev <> 0 then round((100 * (p_cur - p_prev) / p_prev)::numeric, 1) end,
                              'delta', round((p_cur - p_prev)::numeric, 2))
    else jsonb_build_object('as', 'pct', 'pct', round((100 * (p_cur - p_prev) / p_prev)::numeric, 1),
                            'delta', round((p_cur - p_prev)::numeric, 2)) end
$function$;

-- ---------------------------------------------------------------------------------------------
-- 6. The build
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION plants.now_build(p_plant bigint, p_old plants.now, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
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
  d date := (p_at at time zone tz)::date;
  lo bigint := public.day_start_epoch_tz(d, tz);
  nxt bigint := public.day_start_epoch_tz(d + 1, tz);
  due bigint := nxt;
  last_ts bigint;
  inv record;
  invs jsonb := '{}'::jsonb;
  n_inv int := 0; n_late int := 0; n_off int := 0;
  st text; rh int; age bigint;
  status text; reason text; login text;
  words text[]; n_links int; all_gone boolean; last_try timestamptz;
  g_ts bigint; g_on boolean; g_now text; kind text; uses boolean; ask boolean := false; since bigint;
  b record; batt jsonb; to_empty int; to_full int; fresh bigint;
  t record; today jsonb; base jsonb; cut bigint;
  m record;
  fetching boolean; gaps jsonb;
begin
  select * into c from public.plant_config x where x.plant_id = p_plant;
  n.plant := p_plant;
  n.built_at := p_at;
  select max(a.ts) into last_ts from public.agg_minute a where a.plant_id = p_plant;

  -- R1: each known inverter by its own uploads: when we first saw each new device time. One
  -- with no row in 2 days is a ghost (replaced, removed) and not listed (SOLAR-555).
  for inv in
    select i.sn, x.dev, x.batt_w, u.seen, u.k, u.first
      from plants.inverter_info i
      left join lateral (
        select case when r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                    then extract(epoch from (r.device_time::timestamp at time zone tz))::bigint end as dev,
               case when r.ts > now_s - 900 then r.batt_w end as batt_w, r.ts
          from public.readings r
         where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
         order by r.ts desc limit 1) x on true
      cross join lateral (
        select max(q.f) as seen, min(q.f) as first, count(*) as k
          from (select min(r.ts) as f from public.readings r
                 where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 1800 and r.ts <= now_s
                   and r.device_time is not null
                 group by r.device_time) q) u
     where i.plant_id = p_plant and x.ts is not null
     order by i.sn
  loop
    n_inv := n_inv + 1;
    -- the learned rhythm: about 60 s for a master, 300 s for a slave; 300 until learned
    rh := case when inv.k >= 2 then least(600, greatest(60, ((inv.seen - inv.first) / (inv.k - 1))::int)) else 300 end;
    -- one device time across the whole half hour: that upload is older than the window
    if inv.k = 1 and inv.first <= now_s - 1740 then inv.seen := null; end if;
    age := now_s - inv.seen;
    -- an upload already over 15 min old by its own clock when first seen is old news (R1)
    st := case when inv.seen is null or age > 900 or inv.seen - inv.dev > 900 then 'not_reporting'
               when age > 2 * rh then 'late' else 'on_time' end;
    if st = 'not_reporting' then n_off := n_off + 1; elsif st = 'late' then n_late := n_late + 1; end if;
    if st = 'on_time' then due := least(due, inv.seen + 2 * rh + 1);
    elsif st = 'late' then due := least(due, inv.seen + 901); end if;
    invs := invs || jsonb_build_object(inv.sn, jsonb_build_object('state', st, 'readAt', inv.dev, 'seenAt', inv.seen, 'rhythm', rh,
      -- B1 per inverter: the brand's sign, no threshold; none without a reading in 15 min
      'batt', case when inv.batt_w is null then 'unknown' when inv.batt_w > 0 then 'charging'
                   when inv.batt_w < 0 then 'discharging' else 'idle' end));
  end loop;

  -- R2
  n.first_read := coalesce(o.first_read, false)
                  or exists (select 1 from public.readings r where r.plant_id = p_plant and r.ts <= now_s);
  -- Paused: no paid (or free-week) place holds the plant; a refused login is a reason, not a pause
  if not exists (select 1 from billing.seats se
                   cross join lateral billing.accounts_live(array[se.account], p_at) al
                  where se.plant = p_plant and se.chosen_at <= p_at and (se.closed_at is null or se.closed_at > p_at)
                    and al.account = se.account and al.live and not al.must_choose) then status := 'paused';
  elsif not n.first_read then
    status := case when exists (select 1 from history.imports i where i.plant = p_plant and i.status = 'open')
                   then 'setting_up' else 'no_reading' end;
  elsif n_inv = 0 then status := case when last_ts > now_s - 900 then 'live' else 'offline' end;
  elsif n_off = n_inv then status := 'offline';
  elsif n_off + n_late > 0 then status := 'delayed';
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
  if status in ('delayed', 'offline', 'no_reading') then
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

  -- G1: the newest minute of the one grid rule whose evidence is under 10 min old
  select g.ts, g.present, g.at into m
    from private.grid_minutes(p_plant, now_s - 1200, now_s + 60) g
   where g.at >= now_s - 600 order by g.ts desc limit 1;
  g_ts := m.ts; g_on := m.present;
  g_now := case when g_ts is null then 'unknown' when g_on then 'on' else 'off' end;
  if g_ts is not null then due := least(due, m.at + 601); end if;

  -- G3: every known minute since the last build is counted once: On ends the Off run, Off adds to it
  n.grid_on_at := coalesce(o.grid_on_at,
    (select coalesce(max(g.ts), 0) from private.grid_minutes(p_plant, now_s - 2 * 86400, now_s) g where g.present));
  -- the first build counts the Off minutes since the last On of the 2 days before, and keeps a plant
  -- the old detection had as off-grid off-grid, so no plant reads as an outage after the release
  n.grid_off_n := coalesce(o.grid_off_n,
    greatest(case when c.features_source = 'detected' and c.has_grid = false then 1440 else 0 end,
             (select count(*) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s - 600) g where not g.present)));
  n.grid_seen_ts := coalesce(o.grid_seen_ts, now_s - 600);
  n.grid_on_from := o.grid_on_from;
  select max(g.ts) filter (where g.present) as on_ts, max(g.ts) as last_ts,
         count(*) filter (where not g.present) as off_all
    into m
    from private.grid_minutes(p_plant, greatest(coalesce(o.grid_seen_ts, now_s - 600), now_s - 86400) + 1, now_s + 60) g;
  if m.last_ts is not null then
    if m.on_ts is not null then
      n.grid_off_n := (select count(*) from private.grid_minutes(p_plant, m.on_ts + 1, now_s + 60) g where not g.present);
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
  kind := case when g_now = 'on' then 'grid'
               when uses is false then 'off_grid'
               when uses is null and n.grid_off_n >= 1440 then 'off_grid'
               when g_now = 'off' then 'outage'
               else 'grid' end;
  -- the outage's start: the first Off minute after the last On (G2)
  since := case when kind = 'outage' then (select min(g.ts) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s + 60) g where not g.present) end;
  ask := uses is false and g_now = 'on' and n.grid_on_from is not null and now_s - n.grid_on_from >= 7 * 86400
         and (c.grid_ask_at is null or c.grid_ask_at < to_timestamp(n.grid_on_from));

  -- B1, B2: the newest minute's battery, by the brand's sign (+ = charging), no threshold
  if coalesce(c.has_battery, true) then
    select a.ts, a.batt_w, a.soc into b from public.agg_minute a
     where a.plant_id = p_plant and a.ts = last_ts and a.ts > now_s - 900;
    -- fresh: a reading read this time, not carried from an older upload, in the last 3 min
    select max(r.ts) into fresh from public.readings r
     where r.plant_id = p_plant and r.ts > now_s - 180 and r.ts <= now_s and not r.carried;
    if b.ts is not null and b.batt_w is not null and fresh is not null
       and abs(b.batt_w) >= 200 and c.battery_kwh > 0 and c.battery_reserve_pct is not null and b.soc is not null then
      if b.batt_w < 0 then
        to_empty := round(greatest(b.soc - c.battery_reserve_pct, 0) / 100.0 * c.battery_kwh / (abs(b.batt_w) / 1000.0) * 60);
      else
        to_full := round(greatest(100 - b.soc, 0) / 100.0 * c.battery_kwh / (b.batt_w / 1000.0) * 60);
      end if;
    end if;
    batt := jsonb_build_object(
      'dir', case when b.batt_w is null then 'unknown' when b.batt_w > 0 then 'charging' when b.batt_w < 0 then 'discharging' else 'idle' end,
      'w', round(b.batt_w), 'soc', round(b.soc), 'toEmpty', to_empty, 'toFull', to_full);
    if b.ts is not null then due := least(due, b.ts + 901); end if;
    if to_empty is not null or to_full is not null then due := least(due, fresh + 181); end if;
  end if;

  -- D1, D2, D3: today from the minute data, from minute 1; none before the day's first reading
  -- The sums up to 10 min ago are kept (n.sums) and grow by the minutes since; the last 10 min are
  -- summed each time, as a minute can still change there. A refill (p_full) or a new day sums
  -- the whole day again.
  cut := greatest(lo, (now_s / 60) * 60 - 600);
  base := case when not p_full and o.sums->>'day' = d::text and (o.sums->>'upto')::bigint <= cut then o.sums end;
  select jsonb_build_object('day', d, 'upto', cut,
           'k', coalesce((base->>'k')::bigint, 0) + count(*),
           'pv', coalesce((base->>'pv')::float8, 0) + coalesce(sum(a.pv_w), 0),
           'load', coalesce((base->>'load')::float8, 0) + coalesce(sum(a.load_w), 0),
           'imp', coalesce((base->>'imp')::float8, 0) + coalesce(sum(greatest(a.grid_w, 0)), 0),
           'exp', coalesce((base->>'exp')::float8, 0) + coalesce(sum(greatest(-a.grid_w, 0)), 0),
           'chg', coalesce((base->>'chg')::float8, 0) + coalesce(sum(greatest(a.batt_w, 0)), 0),
           'dischg', coalesce((base->>'dischg')::float8, 0) + coalesce(sum(greatest(-a.batt_w, 0)), 0))
    into n.sums
    from public.agg_minute a
   where a.plant_id = p_plant and a.ts >= coalesce((base->>'upto')::bigint, lo) and a.ts < cut;
  select (n.sums->>'k')::bigint + count(*) as k,
         ((n.sums->>'pv')::float8 + coalesce(sum(a.pv_w), 0)) / 60000.0 as pv,
         ((n.sums->>'load')::float8 + coalesce(sum(a.load_w), 0)) / 60000.0 as load,
         ((n.sums->>'imp')::float8 + coalesce(sum(greatest(a.grid_w, 0)), 0)) / 60000.0 as imp,
         ((n.sums->>'exp')::float8 + coalesce(sum(greatest(-a.grid_w, 0)), 0)) / 60000.0 as exp,
         ((n.sums->>'chg')::float8 + coalesce(sum(greatest(a.batt_w, 0)), 0)) / 60000.0 as chg,
         ((n.sums->>'dischg')::float8 + coalesce(sum(greatest(-a.batt_w, 0)), 0)) / 60000.0 as dischg
    into t from public.agg_minute a where a.plant_id = p_plant and a.ts >= cut and a.ts < nxt;
  if t.k > 0 then
    today := jsonb_build_object(
      'pv', round(coalesce(t.pv, 0)::numeric, 2), 'load', round(coalesce(t.load, 0)::numeric, 2),
      'imp', round(coalesce(t.imp, 0)::numeric, 2), 'exp', round(coalesce(t.exp, 0)::numeric, 2),
      'chg', round(coalesce(t.chg, 0)::numeric, 2), 'dischg', round(coalesce(t.dischg, 0)::numeric, 2),
      -- one formula, as the emails: what the house used that the grid did not supply, at the rate
      'saved', case when c.tariff_import > 0 then round((greatest(coalesce(t.load, 0) - coalesce(t.imp, 0), 0) * c.tariff_import)::numeric, 2) end,
      'independence', case when t.load > 0 then round(least(100, greatest(0, 100 * (1 - coalesce(t.imp, 0) / t.load)))::numeric, 1) end);
  end if;

  -- D4: every 5 min, and at once on a new day; a reader's save leaves them to the job (p_trends)
  if (p_trends or o.trends_at is null)
     and (o.trends_at is null or o.trends_at <= p_at - interval '5 minutes' or (o.trends_at at time zone tz)::date <> d) then
    n.trends := plants.now_trends(p_plant, p_at);
    n.trends_at := p_at;
  else
    n.trends := o.trends; n.trends_at := o.trends_at;
  end if;
  due := least(due, extract(epoch from n.trends_at)::bigint + 301);

  -- D5: a refill queued or running; today's gaps it is fetching, or that are lost for good
  fetching := exists (select 1 from history.days x where x.plant = p_plant and x.status = 'queued' and x.why = 'gap');
  select coalesce(jsonb_agg(jsonb_build_object('from', greatest(g.from_ts, lo), 'to', least(g.to_ts, nxt), 'state', s.state)
                            order by g.from_ts), '[]'::jsonb)
    into gaps
    from private.gaps g
    cross join lateral (
      -- lost: the day's refill is over and the hole is still empty, so the brand had nothing for it
      select case when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.status = 'queued') then 'fetching'
                  when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.why = 'gap'
                                  and x.status in ('done', 'given_up'))
                   and not exists (select 1 from public.agg_minute a where a.plant_id = p_plant and a.ts > g.from_ts and a.ts < g.to_ts)
                  then 'lost' end as state) s
   where g.plant_id = p_plant and g.to_ts > lo and g.from_ts < nxt and s.state is not null;
  if fetching then due := least(due, now_s + 60); end if;

  n.due_at := to_timestamp(greatest(due, now_s + 1));
  n.answer := jsonb_build_object(
    'at', now_s, 'day', d, 'dayStart', lo, 'nextMidnight', nxt, 'tz', tz,
    'status', status, 'reason', reason, 'login', login,
    'brand', (select b2.display_name from plants.brands b2 where b2.code = plants.brand_of(p_plant)),
    'lastTs', last_ts,
    'inverters', invs, 'late', n_late, 'notReporting', n_off, 'total', n_inv,
    'grid', jsonb_build_object('now', g_now, 'at', g_ts, 'kind', kind, 'uses', uses, 'since', since, 'askBack', ask),
    'battery', batt,
    'today', today,
    'trends', n.trends,
    'fetching', fetching, 'gaps', gaps);
  return n;
end $function$;

CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; n plants.now;
begin
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  select * into o from plants.now where plant = p_plant;
  -- an answer built at a later moment is not overwritten by an older one (a job that began
  -- before a reading's save reaching the plant after it)
  if o.built_at > p_at then return o.answer; end if;
  n := plants.now_build(p_plant, o, p_at, p_full, p_trends);
  insert into plants.now values (n.*)
  on conflict (plant) do update set
    answer = excluded.answer, due_at = excluded.due_at, built_at = excluded.built_at, first_read = excluded.first_read,
    grid_on_at = excluded.grid_on_at, grid_on_from = excluded.grid_on_from, grid_off_n = excluded.grid_off_n,
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums;
  return n.answer;
end $function$;

-- the rows whose answer has turned, and plants with none yet (the release's first build, tests)
CREATE OR REPLACE FUNCTION plants.now_due(p_limit integer DEFAULT 2000)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p bigint; k int := 0; failed int := 0;
begin
  for p in
    select x.plant from plants.now x where x.due_at <= now()
    union
    select s.plant_id from plants.settings s where not exists (select 1 from plants.now x where x.plant = s.plant_id)
    order by 1 limit p_limit
  loop
    begin
      perform plants.now_save(p, clock_timestamp());   -- this plant's moment, not the job's start
      k := k + 1;
    exception when others then
      failed := failed + 1;
      raise warning 'plants.now_save %: %', p, sqlerrm;
    end;
  end loop;
  return jsonb_build_object('built', k, 'failed', failed);
end $function$;

-- every minute (the plant-now job): the same, each plant in a transaction of its own, so no
-- reading's save waits for the whole run
-- (no SET search_path: a procedure with one cannot commit; every name here is qualified)
CREATE OR REPLACE PROCEDURE plants.now_due_run(IN p_limit integer DEFAULT 2000)
 LANGUAGE plpgsql
AS $procedure$
declare p bigint; k int := 0;
begin
  for p in
    select x.plant from plants.now x where x.due_at <= now()
    union
    select s.plant_id from plants.settings s where not exists (select 1 from plants.now x where x.plant = s.plant_id)
    order by 1 limit p_limit
  loop
    begin
      perform plants.now_save(p, clock_timestamp());
    exception when others then
      raise warning 'plants.now_save %: %', p, sqlerrm;
    end;
    commit;
    k := k + 1;
  end loop;
end $procedure$;

-- a setting the answer reads: built again at once (Uses the grid, the rate, the battery)
CREATE OR REPLACE FUNCTION plants.now_on_config()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if (new.has_grid, new.features_source, new.has_battery, new.tariff_import, new.battery_kwh, new.battery_reserve_pct, new.grid_ask_at)
     is distinct from (old.has_grid, old.features_source, old.has_battery, old.tariff_import, old.battery_kwh, old.battery_reserve_pct, old.grid_ask_at) then
    perform plants.now_save(new.plant_id);
  end if;
  return null;
end $function$;
create trigger now_on_config after update on public.plant_config
  for each row execute function plants.now_on_config();

-- a login refused or reconnected: its plants' reason turns at once
CREATE OR REPLACE FUNCTION plants.now_on_login()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform plants.now_save(lp.plant) from plants.login_plants lp where lp.login = new.id order by lp.plant;
  return null;
end $function$;
create trigger now_on_login after update of status on plants.logins
  for each row when (old.status is distinct from new.status) execute function plants.now_on_login();

-- ---------------------------------------------------------------------------------------------
-- 7. Writers: a reading saved, a refill day closed
-- ---------------------------------------------------------------------------------------------
-- ---------------------------------------------------------------------------------------------
-- 7. Writers: a reading saved, a refill day closed
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.poll_commit_batch(p_ts bigint, p_rows jsonb, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(i integer, account uuid, result jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_temp'
AS $function$
declare
  accts uuid[];
  x uuid;
  t text;
  pl record;
begin
  if not billing.is_live() then
    raise exception 'poll_commit_batch needs billing live (0252)' using errcode = '55000';
  end if;
  -- a second batch in one transaction: the first one's tables are still there
  foreach t in array array['_bin', '_bok', '_brd', '_brw', '_bst', '_bsw', '_bme', '_bag', '_bgap'] loop
    if to_regclass('pg_temp.' || t) is not null then execute format('drop table pg_temp.%I', t); end if;
  end loop;

  create temp table _bin on commit drop as
    select e.n::int as i, (e.x->>'account')::uuid as account,
           coalesce(nullif(e.x->'versions', 'null'), '{}') as versions,
           e.x->>'access' as access, (e.x->>'expires')::bigint as expires,
           coalesce(nullif(e.x->'readings',  'null'), '[]') as readings,
           coalesce(nullif(e.x->'strings',   'null'), '[]') as strings,
           coalesce(nullif(e.x->'agg',       'null'), '[]') as agg,
           coalesce(nullif(e.x->'meta',      'null'), '[]') as meta,
           coalesce(nullif(e.x->'inverters', 'null'), '[]') as inverters
      from jsonb_array_elements(coalesce(p_rows, '[]')) with ordinality e (x, n);
  if exists (select 1 from _bin b where b.account is null) then
    raise exception 'poll_commit_batch: a row has no account' using errcode = '22023';
  end if;
  accts := array(select distinct b.account from _bin b order by 1);

  -- 1. logins: account_mark's locks, then the rows, in id order
  foreach x in array accts loop
    perform pg_advisory_xact_lock(1, hashtext(x::text));
  end loop;
  perform 1 from plants.login_info sa where sa.id = any (accts) order by sa.id for update;
  -- the newer token wins (0250): the last object with the latest expiry, when not older than the stored one
  perform plants.tokens_saved((select coalesce(jsonb_agg(jsonb_build_object('account', t.account, 'access', t.access, 'expires', t.expires)), '[]'::jsonb)
                                 from (select distinct on (b.account) b.account, b.access, b.expires from _bin b
                                        order by b.account, b.expires desc nulls last, b.i desc) t));

  -- 2. plants in id order, for share; a plant whose history was deleted for no key update,
  -- since step 8 updates it (two batches holding it for share would deadlock there). Then
  -- the version each read started on (looked up under the plant's own id, as write_allowed
  -- does) and read_now.
  for pl in select bp.id, (select f.history_purged_at from billing.plant_facts f where f.plant = bp.id) is not null as purged from plants.plant_info bp
            where bp.id in (select k::bigint from _bin b cross join jsonb_object_keys(b.versions) k)
            order by bp.id loop
    if pl.purged then
      perform 1 from plants.plant_info where id = pl.id for no key update;
    else
      perform 1 from plants.plant_info where id = pl.id for share;
    end if;
  end loop;
  create temp table _bok on commit drop as
    with v as (select distinct b.i, k::bigint as plant, b.versions->>(k::bigint::text) as version
                 from _bin b cross join jsonb_object_keys(b.versions) k)
    select v.i, v.plant from v
     where v.plant in (select pr from billing.plants_read_now(array(select distinct plant from v), greatest(p_at, clock_timestamp())) pr)   -- R20: the database's clock, after the locks
       and exists (select 1 from plants.plant_info bp where bp.id = v.plant and bp.version = v.version::bigint);
  -- one object sending an inverter twice fails in poll_commit_v2 (on conflict cannot update a
  -- row twice); here too, so the caller's login-by-login save fails that login alone
  if exists (select 1 from _bin b cross join jsonb_array_elements(b.inverters) e
              group by b.i, e->>'sn' having count(*) > 1)
     or exists (select 1 from _bin b cross join jsonb_array_elements(b.meta) e
                 where (e->>'plant_id')::bigint in (select o.plant from _bok o where o.i = b.i)
                 group by b.i, e->>'sn' having count(*) > 1) then
    raise exception 'poll_commit_batch: an inverter twice in one row' using errcode = '21000';
  end if;

  perform set_config('billing.guarded', 'on', true);

  -- 3. readings
  create temp table _brd on commit drop as
    select b.i, e.n, jsonb_populate_record(null::public.readings, e.v) as rw
      from _bin b cross join jsonb_array_elements(b.readings) with ordinality e (v, n)
     where (e.v->>'plant_id')::bigint in (select o.plant from _bok o where o.i = b.i);
  delete from _brd where (rw).plant_id is null;
  create temp table _brw on commit drop as
    select distinct on ((d.rw).ts, (d.rw).sn) d.rw from _brd d
     order by (d.rw).ts, (d.rw).sn, case when (d.rw).ts = p_ts then -d.i else d.i end, d.n;
  perform 1 from public.readings r join _brw w on r.ts = (w.rw).ts and r.sn = (w.rw).sn
   where r.ts = p_ts order by r.ts, r.sn for update of r;
  delete from public.readings r using _brw w where r.ts = p_ts and r.ts = (w.rw).ts and r.sn = (w.rw).sn;
  insert into public.readings select (w.rw).* from _brw w order by (w.rw).ts, (w.rw).sn on conflict do nothing;

  -- 4. strings: used_strings, string_slots, unused inputs dropped (0061), then as readings
  create temp table _bst on commit drop as
    select b.i, e.n, jsonb_populate_record(null::public.strings, e.v) as rw
      from _bin b cross join jsonb_array_elements(b.strings) with ordinality e (v, n)
     where (e.v->>'plant_id')::bigint in (select o.plant from _bok o where o.i = b.i);
  delete from _bst where (rw).plant_id is null;
  perform 1 from plants.meta_info m
   where m.sn in (select (t.rw).sn from _bst t
                  union select e->>'sn' from _bin b cross join jsonb_array_elements(b.meta) e)
   order by m.sn for no key update;
  -- poll_commit_v2 updates an inverter's string records only once its meta row exists: from the
  -- batch's start (avail 0), or from the object after the first one that sent its meta
  create temp table _bme on commit drop as
    select m.sn, 0 as avail from plants.meta_info m where m.sn in (select (t.rw).sn from _bst t);
  insert into _bme
  select e->>'sn', min(b.i) + 1 from _bin b cross join jsonb_array_elements(b.meta) e
   where (e->>'plant_id')::bigint in (select o.plant from _bok o where o.i = b.i)
     and e->>'sn' in (select (t.rw).sn from _bst t) and e->>'sn' not in (select sn from _bme)
   group by e->>'sn';
  -- meta (only plants written), the last object winning, in sn order; ord and status: the last sent
  perform public.meta_upsert(coalesce((
    select jsonb_agg(m.v || jsonb_build_object('ord', m.ord, 'status', m.status) order by m.sn)
      from (select distinct on (q.v->>'sn') q.v->>'sn' as sn, q.v,
                   (select r.v->>'ord' from (select b2.i, e2.n, e2.v from _bin b2 cross join jsonb_array_elements(b2.meta) with ordinality e2 (v, n)) r
                     where r.v->>'sn' = q.v->>'sn' and nullif(r.v->>'ord', '') is not null
                       and (r.v->>'plant_id')::bigint in (select o.plant from _bok o where o.i = r.i)
                     order by r.i desc, r.n desc limit 1) as ord,
                   (select r.v->>'status' from (select b2.i, e2.n, e2.v from _bin b2 cross join jsonb_array_elements(b2.meta) with ordinality e2 (v, n)) r
                     where r.v->>'sn' = q.v->>'sn' and nullif(r.v->>'status', '') is not null
                       and (r.v->>'plant_id')::bigint in (select o.plant from _bok o where o.i = r.i)
                     order by r.i desc, r.n desc limit 1) as status
              from (select b.i, e.n, e.v from _bin b cross join jsonb_array_elements(b.meta) with ordinality e (v, n)
                     where (e.v->>'plant_id')::bigint in (select o.plant from _bok o where o.i = b.i)) q
             order by q.v->>'sn', q.i desc, q.n desc) m), '[]'));
  -- the input count of the last object that sent the inverter once its meta row existed
  update private.meta m set string_slots = c.n
    from (select distinct on (q.sn) q.sn, q.n from
            (select (t.rw).sn as sn, t.i, count(*)::int as n from _bst t
              where t.i >= (select x.avail from _bme x where x.sn = (t.rw).sn) group by 1, 2) q
           order by q.sn, q.i desc) c
   where m.sn = c.sn and m.string_slots is distinct from c.n;
  -- unused inputs dropped as poll_commit_v2 does object by object: a dead input stays only when
  -- used before the batch, or live in this or an earlier object once the meta row existed
  delete from _bst t
   where not private.string_live((t.rw).volt_v, (t.rw).current_a, (t.rw).power_w, (t.rw).today_kwh)
     and not exists (select 1 from plants.meta_info m join _bme x on x.sn = m.sn
                      where m.sn = (t.rw).sn and x.avail <= t.i
                        and ((t.rw).no = any (m.used_strings)
                             or exists (select 1 from _bst t2
                                         where (t2.rw).sn = (t.rw).sn and (t2.rw).no = (t.rw).no
                                           and t2.i between x.avail and t.i
                                           and private.string_live((t2.rw).volt_v, (t2.rw).current_a,
                                                                   (t2.rw).power_w, (t2.rw).today_kwh))));
  update private.meta m
     set used_strings = (select array_agg(distinct y order by y)
                           from unnest(m.used_strings || array(
                             select (t.rw).no from _bst t
                              where (t.rw).sn = m.sn and t.i >= (select x.avail from _bme x where x.sn = m.sn)
                                and private.string_live((t.rw).volt_v, (t.rw).current_a, (t.rw).power_w, (t.rw).today_kwh))) y)
   where exists (select 1 from _bst t
                  where (t.rw).sn = m.sn and not ((t.rw).no = any (m.used_strings))
                    and t.i >= (select x.avail from _bme x where x.sn = m.sn)
                    and private.string_live((t.rw).volt_v, (t.rw).current_a, (t.rw).power_w, (t.rw).today_kwh));
  create temp table _bsw on commit drop as
    select distinct on ((d.rw).ts, (d.rw).sn, (d.rw).no) d.rw from _bst d
     order by (d.rw).ts, (d.rw).sn, (d.rw).no, case when (d.rw).ts = p_ts then -d.i else d.i end, d.n;
  perform 1 from public.strings s join _bsw w on s.ts = (w.rw).ts and s.sn = (w.rw).sn and s.no = (w.rw).no
   where s.ts = p_ts order by s.ts, s.sn, s.no for update of s;
  delete from public.strings s using _bsw w
   where s.ts = p_ts and s.ts = (w.rw).ts and s.sn = (w.rw).sn and s.no = (w.rw).no;
  insert into public.strings select (w.rw).* from _bsw w order by (w.rw).ts, (w.rw).sn, (w.rw).no on conflict do nothing;

  -- 5. plant minutes: gaps from max(ts) before the batch, first write wins
  create temp table _bag on commit drop as
    select b.i, e.n, (e.v->>'plant_id')::bigint as plant,
           nullif(e.v->>'pv_w',   '')::int as pv_w,
           nullif(e.v->>'load_w', '')::int as load_w,
           nullif(e.v->>'batt_w', '')::int as batt_w,
           nullif(e.v->>'grid_w', '')::int as grid_w,
           nullif(e.v->>'soc',    '')::int as soc,
           coalesce((e.v->>'partial')::boolean, false) as partial
      from _bin b cross join jsonb_array_elements(b.agg) with ordinality e (v, n)
     where e.v->>'plant_id' is not null
       and (e.v->>'plant_id')::bigint in (select o.plant from _bok o where o.i = b.i);
  create temp table _bgap on commit drop as
    select p.plant, p.first_i, (select max(a.ts) from public.agg_minute a where a.plant_id = p.plant) as prev
      from (select g.plant, min(g.i) as first_i from _bag g group by g.plant) p;
  insert into private.gaps (plant_id, from_ts, to_ts)
  select g.plant, g.prev, p_ts from _bgap g where g.prev is not null and p_ts - g.prev > 90 order by g.plant
  on conflict (plant_id, from_ts) do nothing;
  -- SOLAR-378: a hole over 10 minutes is refilled by History, each local day it touches (SOLAR-686 H11)
  perform history.gap_queue(g.plant, g.prev, p_ts) from _bgap g where g.prev is not null and p_ts - g.prev > 600 order by g.plant;
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
  select distinct on (g.plant) g.plant, p_ts, g.pv_w, g.load_w, g.batt_w, g.grid_w, g.soc,
         case when g.partial then 'poller_partial' else 'poller' end
    from _bag g order by g.plant, g.i, g.n
  on conflict (plant_id, ts) do nothing;

  -- 6. inverters (all), the last object winning, in sn order
  perform public.inverters_seed(coalesce((
    select jsonb_agg(m.v order by m.sn)
      from (select distinct on (e.v->>'sn') e.v->>'sn' as sn, e.v
              from _bin b cross join jsonb_array_elements(b.inverters) with ordinality e (v, n)
             order by e.v->>'sn', b.i desc, e.n desc) m), '[]'));

  -- 7. the other logins that see these plants were served this minute too
  perform plants.logins_served(array(select g.plant from _bag g), accts);
  perform set_config('billing.guarded', 'off', true);

  -- 8. new readings on a deleted plant: it has history again (0246)
  update billing.plant_facts bp set history_purged_at = null
   where bp.history_purged_at is not null
     and exists (select 1 from _bok o join _bin b on b.i = o.i
                  where o.plant = bp.plant
                    and (exists (select 1 from jsonb_array_elements(b.readings) e where (e->>'plant_id')::bigint = bp.plant)
                         or exists (select 1 from jsonb_array_elements(b.agg) e where (e->>'plant_id')::bigint = bp.plant)));

  -- 9. each plant's answer, built from what was just saved (SOLAR-705)
  perform plants.now_save(x.plant, now(), false, false) from (select distinct g.plant from _bag g) x order by x.plant;

  return query
  select b.i, b.account, jsonb_build_object(
           'readings', (select count(*) from _brd d where d.i = b.i)::int,
           'strings',  (select count(*) from _bst t where t.i = b.i)::int,
           'plants',   to_jsonb(array(select g.plant from _bag g where g.i = b.i order by g.n)),
           'gaps',     to_jsonb(array(select g.plant from _bgap g
                                       where g.first_i = b.i and g.prev is not null and p_ts - g.prev > 90
                                       order by (select min(a.n) from _bag a where a.i = b.i and a.plant = g.plant))),
           'refused',  to_jsonb(array(select k::bigint from jsonb_object_keys(b.versions) k
                                       where k::bigint not in (select o.plant from _bok o where o.i = b.i) order by 1)))
    from _bin b order by b.i;
end $function$;;

CREATE OR REPLACE FUNCTION history.step_done(p_step text, p_id bigint, p_claim uuid, p_result text, p_note text DEFAULT NULL::text, p_at timestamp with time zone DEFAULT now(), p_calls integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  d history.days;
  t history.totals;
  imp bigint;
  wait_s int;
  pace int;
  done_n int;
  total_n int;
  nxt timestamptz;
begin
  if p_result not in ('ok', 'failed', 'throttled', 'wait', 'refused') then
    raise exception 'history.step_done: unknown result %', p_result;
  end if;
  if p_step = 'totals' then
    select * into t from history.totals where plant = p_id for update;
    if not found then return jsonb_build_object('status', 'gone'); end if;
    if t.claim is distinct from p_claim or t.claimed_until <= p_at then return jsonb_build_object('status', 'not_yours'); end if;
    perform history.spent(t.shard, t.calls, p_calls, p_at);
    if p_result = 'throttled' then perform history.back_off(t.lane, p_at); end if;
    if p_result = 'ok' or (p_result = 'failed' and t.tries + 1 >= 3) then
      if p_result = 'ok' then perform history.lane_ok(t.lane); end if;
      delete from history.totals where plant = p_id;
      return jsonb_build_object('status', case when p_result = 'ok' then 'done' else 'given_up' end);
    end if;
    update history.totals
       set claim = null, claimed_until = null, note = coalesce(p_note, note),
           tries = tries + case when p_result = 'failed' then 1 else 0 end,
           due_at = p_at + case p_result when 'failed' then interval '1 minute' when 'wait' then interval '5 minutes' else interval '0' end
     where plant = p_id;
    return jsonb_build_object('status', 'queued');
  end if;

  imp := (select x.import from history.days x where x.id = p_id);
  if imp is not null then perform 1 from history.imports where id = imp for update; end if;
  select * into d from history.days where id = p_id for update;
  if not found or d.status <> 'queued' then return jsonb_build_object('status', coalesce(d.status, 'gone')); end if;
  if d.claim is distinct from p_claim or d.claimed_until <= p_at then return jsonb_build_object('status', 'not_yours'); end if;
  perform history.spent(d.shard, d.calls, p_calls, p_at);

  if p_result = 'throttled' then
    wait_s := history.back_off(d.lane, p_at);
    update history.days set claim = null, claimed_until = null, due_at = p_at + make_interval(secs => wait_s) where id = p_id;
  elsif p_result in ('wait', 'refused') then
    update history.days set claim = null, claimed_until = null, note = coalesce(p_note, note),
                            due_at = p_at + case when p_result = 'wait' then interval '5 minutes' else interval '1 minute' end
     where id = p_id;
    -- the plant waits, not just this day: its other days would meet the same answer
    update history.imports set next_at = p_at + case when p_result = 'wait' then interval '5 minutes' else interval '1 minute' end
     where id = d.import and status = 'open';
    return jsonb_build_object('status', 'queued');
  elsif p_result = 'failed' and d.tries + 1 < 3 then
    -- an extras day that lost only the grid endpoint: the next try asks that one alone (H12)
    update history.days set claim = null, claimed_until = null, tries = tries + 1, note = p_note, due_at = p_at + interval '1 minute',
                            grid_only = grid_only or coalesce(p_note like 'grid only:%', false)
     where id = p_id;
  else
    if p_result = 'ok' then perform history.lane_ok(d.lane); end if;
    update history.days set status = case when p_result = 'ok' then 'done' else 'given_up' end,
                            note = coalesce(p_note, note), claim = null, claimed_until = null, closed_at = p_at
     where id = p_id;
  end if;

  -- a refill day closed: "Fetching missing readings" and the gaps turn at once (SOLAR-705 D5)
  if d.why = 'gap' and p_result in ('ok', 'failed') then perform plants.now_save(d.plant, greatest(p_at, clock_timestamp()), true); end if;

  if d.import is not null then
    select count(*) filter (where x.status <> 'queued'), count(*) into done_n, total_n from history.days x where x.import = d.import;
    if done_n = total_n then
      update history.imports set status = 'done', finished_at = p_at, next_at = null where id = d.import and status = 'open';
    else
      -- spread evenly (H4): the last step starts no earlier than the pace after the first
      select coalesce(min(a.pace_s), 0) into pace from history.import_accounts a where a.import = d.import and a.left_at is null;
      select greatest(i.started_at + make_interval(secs => pace::numeric * done_n / greatest(total_n - 1, 1)),
                      (select min(x.due_at) from history.days x where x.import = d.import and x.status = 'queued'))
        into nxt from history.imports i where i.id = d.import;
      update history.imports set next_at = greatest(nxt, p_at) where id = d.import and status = 'open';
    end if;
  end if;
  return jsonb_build_object('status', (select x.status from history.days x where x.id = p_id),
                            'next_at', (select i.next_at from history.imports i where i.id = d.import));
end $function$;;

CREATE OR REPLACE FUNCTION public.poll_commit_v2(p_versions jsonb, p_account uuid, p_ts bigint, p_readings jsonb, p_strings jsonb, p_agg jsonb, p_meta jsonb, p_inverters jsonb, p_access text, p_expires bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_temp'
AS $function$
declare
  ok bigint[];
  out jsonb;
  pl record;
begin
  if not billing.is_live() then
    return public.poll_commit(p_account, p_ts, p_readings, p_strings, p_agg, p_meta, p_inverters, p_access, p_expires);
  end if;
  perform pg_advisory_xact_lock(1, hashtext(p_account::text));
  for pl in select bp.id, (select f.history_purged_at from billing.plant_facts f where f.plant = bp.id) is not null as purged from plants.plant_info bp
             where bp.id in (select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k)
             order by bp.id loop
    if pl.purged then
      perform 1 from plants.plant_info where id = pl.id for no key update;
    else
      perform 1 from plants.plant_info where id = pl.id for share;
    end if;
  end loop;
  ok := billing.write_allowed(p_versions, greatest(p_at, clock_timestamp()));   -- R20: the database's clock, after the locks
  -- the token is saved whatever happens to the readings: the fetch may have refreshed it
  perform set_config('billing.guarded', 'on', true);
  out := public.poll_commit(p_account, p_ts, billing.only_plants(p_readings, ok), billing.only_plants(p_strings, ok),
                            billing.only_plants(p_agg, ok), billing.only_plants(p_meta, ok), p_inverters,
                            p_access, p_expires);
  perform set_config('billing.guarded', 'off', true);
  -- new readings on a deleted plant: it has history again, so the delete date and "History
  -- deleted" go
  update billing.plant_facts set history_purged_at = null
   where history_purged_at is not null and plant = any (ok)
     and plant in (select (e->>'plant_id')::bigint from jsonb_array_elements(coalesce(p_readings, '[]'::jsonb)) e
                union select (e->>'plant_id')::bigint from jsonb_array_elements(coalesce(p_agg, '[]'::jsonb)) e);
  -- each plant's answer, built from what was just saved (SOLAR-705), the trends left to the job
  perform plants.now_save(x.plant, now(), false, false)
     from (select distinct (e->>'plant_id')::bigint as plant
             from jsonb_array_elements(coalesce(billing.only_plants(p_agg, ok), '[]'::jsonb)) e) x order by x.plant;
  return out || jsonb_build_object('refused', to_jsonb(array(
    select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k where k::bigint <> all (ok) order by 1)));
end $function$;;

-- ---------------------------------------------------------------------------------------------
-- 8. Alerts read the same grid rule and the off-grid answer (G4)
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.email_poll_step(p_ts bigint, p_outcomes jsonb, p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  todo bigint[];
  r record;
  clr bigint;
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
  -- stays dead until it has had voltage for 15 min with no dead sample (clear_at, 0151).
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
  -- Strings dead in the sun for 12 samples: one email each. When every string that has
  -- made power on an inverter stops in the same minute, that is one email for the
  -- inverter ("Strings 1 and 2"), kept on its lowest string; the others are marked with
  -- group_no and come back without an email of their own (0231).
  for r in
    with due as (
      select a.plant_id, a.sn, a.no, coalesce(a.last_alive + 60, p_ts - 900) as since
        from private.string_alert_state a
       where a.plant_id = any (todo) and not a.dead and a.dead_n >= 12
    ), inv as (
      select d.plant_id, d.sn, min(d.no) as first_no, count(*) as n,
             array_agg(d.no order by d.no) as nos
        from due d group by d.plant_id, d.sn
    ), whole as (
      select i.* from inv i
       where i.n >= 2
         and i.n = (select count(*) from private.string_alert_state a
                     where a.plant_id = i.plant_id and a.sn = i.sn and a.made_power and not a.dead)
    )
    select d.plant_id, d.sn, d.no, d.since, w.first_no, w.nos,
           coalesce(nullif(m.alias, ''), 'Inverter ' || d.sn) as inverter
      from due d left join whole w on w.plant_id = d.plant_id and w.sn = d.sn
      left join plants.meta_info m on m.sn = d.sn
     order by d.plant_id, m.ord nulls last, d.sn, d.no
  loop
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
  -- Dead strings with voltage for 15 min: one "back" each. It goes on a minute with
  -- voltage, so one stray sample before nightfall cannot send it overnight. A string
  -- that went in another string's email comes back quietly; the one that held the
  -- email waits for all of them, then names every one (0231).
  for r in
    select a.plant_id, a.sn, a.no, a.dead_since, a.clear_at, a.group_no,
           (select array_agg(g.no order by g.no) from private.string_alert_state g
             where g.plant_id = a.plant_id and g.sn = a.sn and g.group_no = a.no) as nos,
           coalesce(nullif(m.alias, ''), 'Inverter ' || a.sn) as inverter
      from private.string_alert_state a left join plants.meta_info m on m.sn = a.sn
     where a.plant_id = any (todo) and a.dead and p_ts - a.clear_at >= 900 and a.last_alive = p_ts
       -- an email's holder waits until every string in it is back (0231)
       and not exists (select 1 from private.string_alert_state g
                        where g.plant_id = a.plant_id and g.sn = a.sn and g.group_no = a.no and g.no <> a.no and g.dead
                          and not (p_ts - g.clear_at >= 900 and g.last_alive = p_ts))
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
  -- back once it has reported for 15 min with no gap over 10 min (0151).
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
      insert into private.inverter_alert_state as s (plant_id, sn, last_dev) values (r.plant_id, r.sn, r.dev)
      on conflict (plant_id, sn) do update set last_dev = greatest(s.last_dev, excluded.last_dev);
    elsif r.dev > r.prev then
      clr := case when r.stale then case when r.clear_at is null or r.dev - r.prev > 600 then r.dev else r.clear_at end end;
      if r.stale and extract(epoch from now()) - r.dev <= 900 and r.dev - clr >= 900 then
        perform private.email_enqueue_plant(r.plant_id, 'logger_back', 'logger_back:' || substr(r.stale_key, 14),
          jsonb_build_object('since', regexp_replace(r.stale_key, '^.*:', '')::bigint, 'at', clr,
                             'inverter', coalesce((select nullif(m.alias, '') from plants.meta_info m where m.sn = r.sn), 'Inverter ' || r.sn)),
          r.stale_key);
        update private.inverter_alert_state set last_dev = r.dev, stale = false, stale_key = null, clear_at = null
         where plant_id = r.plant_id and sn = r.sn;
      else
        update private.inverter_alert_state set last_dev = r.dev, clear_at = clr where plant_id = r.plant_id and sn = r.sn;
      end if;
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
             'temp', max(rd.batt_temp_c) filter (where rd.batt_temp_c > 0 and rd.batt_temp_c < 80),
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
end $function$;;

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

  -- Grid. Unknown minutes (no voltage reported) are skipped. Back needs 5 known minutes
  -- with grid once a Grid off went out (0151); a dip inside them is the same outage.
  if present is not null then
    if present is distinct from s.grid_run_on then
      s.grid_run_on := present; s.grid_run_n := 1; s.grid_run_start := p_ts;
    else
      s.grid_run_n := s.grid_run_n + 1;
    end if;
    if s.grid_on is distinct from s.grid_run_on
       and s.grid_run_n >= (case when not s.grid_run_on then 3 when s.grid_off_key is not null then 5 else 2 end) then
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
  -- While stale, back once readings have come for 15 min with no gap over 10 min (0151).
  if dev is not null and dev > coalesce(s.last_dev, 0) then
    if s.stale then
      if s.stale_clear_at is null or dev - s.last_dev > 600 then s.stale_clear_at := dev; end if;
      if extract(epoch from now()) - dev <= 900 and dev - s.stale_clear_at >= 900 then
        if s.stale_key is not null then
          perform private.email_enqueue_plant(p_plant, 'logger_back', 'logger_back:' || substr(s.stale_key, 14),
            jsonb_build_object('since', split_part(s.stale_key, ':', 3)::bigint, 'at', s.stale_clear_at), s.stale_key);
        end if;
        s.stale := false; s.stale_key := null; s.stale_clear_at := null;
      end if;
    end if;
    s.last_dev := dev;
  end if;

  -- Battery temperature: the hottest inverter this minute, over 45 C (unrounded, as the
  -- app judges it) for 3 minutes in a row. A minute with no temperature, or a gap of
  -- more than 2 minutes, starts the count again. Ends after 15 min at 43 C or below.
  if (f->>'has_batt')::boolean and temp is not null then
    s.hot_run_n := case when temp <= 45 then 0
                        when p_ts - coalesce(s.hot_at, 0) <= 120 then s.hot_run_n + 1 else 1 end;
    s.hot_temp := round(temp); s.hot_at := p_ts;
    if not s.hot and s.hot_run_n >= 3 then
      s.hot := true; s.hot_since := p_ts - 120; s.hot_n := 1; s.hot_sent_at := now(); s.hot_clear_at := null;
      perform private.email_enqueue_plant(p_plant, 'batt_hot', 'batt_hot:' || p_plant || ':' || s.hot_since || ':1',
        jsonb_build_object('at', p_ts, 'tempC', round(temp)));
    elsif s.hot and temp <= 43 then
      s.hot_clear_at := coalesce(s.hot_clear_at, p_ts);
      if p_ts - s.hot_clear_at >= 900 then
        perform private.email_enqueue_plant(p_plant, 'batt_hot_back', 'batt_hot_back:' || p_plant || ':' || s.hot_since,
          jsonb_build_object('since', s.hot_since, 'at', s.hot_clear_at, 'tempC', round(temp)),
          'batt_hot:' || p_plant || ':' || s.hot_since || ':1');
        s.hot := false; s.hot_clear_at := null;
      end if;
    elsif s.hot then
      s.hot_clear_at := null;
    end if;
  end if;

  -- Charge spread between inverters' own batteries. Ends after 15 min under 8 points.
  if (f->>'has_batt')::boolean and not (f->>'shared')::boolean then
    if spread is not null then
      if spread >= 10 then
        s.drift_run_start := coalesce(s.drift_run_start, p_ts);
        s.drift_clear_at := null;
        s.drift_banks := (select jsonb_agg(jsonb_build_object('name', coalesce(nullif(m.alias, ''), 'Inverter ' || r.sn),
                                                              'chargePct', round(r.batt_soc)::int) order by m.ord nulls last, r.sn)
                            from public.readings r left join plants.meta_info m on m.sn = r.sn
                           where r.plant_id = p_plant and r.ts = p_ts and r.batt_soc between 1 and 100);
        if not s.drift and p_ts - s.drift_run_start >= 3600 then
          s.drift := true; s.drift_since := s.drift_run_start; s.drift_n := 1; s.drift_sent_at := now();
          perform private.email_enqueue_plant(p_plant, 'bank_drift', 'bank_drift:' || p_plant || ':' || s.drift_since || ':1',
            jsonb_build_object('since', s.drift_since, 'banks', s.drift_banks));
        end if;
      else
        s.drift_run_start := null;
        if s.drift and spread < 8 then
          s.drift_clear_at := coalesce(s.drift_clear_at, p_ts);
          if p_ts - s.drift_clear_at >= 900 then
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
    last_dev = s.last_dev, stale = s.stale, stale_key = s.stale_key, stale_clear_at = s.stale_clear_at,
    hot = s.hot, hot_since = s.hot_since, hot_temp = s.hot_temp, hot_at = s.hot_at, hot_sent_at = s.hot_sent_at, hot_n = s.hot_n,
    hot_run_n = s.hot_run_n, hot_clear_at = s.hot_clear_at,
    drift = s.drift, drift_run_start = s.drift_run_start, drift_since = s.drift_since, drift_banks = s.drift_banks,
    drift_sent_at = s.drift_sent_at, drift_n = s.drift_n, drift_clear_at = s.drift_clear_at, stepped_ts = s.stepped_ts
  where plant_id = p_plant;
end $function$;;

-- ---------------------------------------------------------------------------------------------
-- 9. Readers
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.api_overview(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_plant bigint := public.my_plant(p_plant);
  -- a variable, not now() in the query, so the planner cuts to the last 2 days
  v_floor bigint := extract(epoch from now())::bigint - 2 * 86400;
  v_ts    bigint;
  v_lo    bigint;  -- start of v_ts's local day: day counters count from here
  v_from  bigint;  -- the inverter list's window: the 2-day floor, or v_ts's day if older
  v_glo   bigint;  -- start of the plant's local today: a counter from before it is not today's (D1)
  v_out   jsonb;
begin
  select max(ts) into v_ts from public.readings where plant_id = v_plant and ts > v_floor;
  if v_ts is null then
    -- nothing in 2 days (outage, or a plant that stopped): look further back
    select max(ts) into v_ts from public.readings where plant_id = v_plant;
  end if;
  v_lo := public.day_start_epoch_tz((to_timestamp(v_ts) at time zone public.plant_tz(v_plant))::date, public.plant_tz(v_plant));
  v_from := least(v_floor, v_lo);
  -- a variable, not a CTE join: joined, the bound is unknown at plan time and the
  -- scan ran 18 ms instead of 2 (measured 2026-11-24)
  v_glo := public.day_start_epoch_tz(public.today_tz(public.plant_tz(v_plant)), public.plant_tz(v_plant));

  with pl as (select v_plant as id),
  cfg as (select * from public.plant_cfg(v_plant)),
  -- each known inverter's own last row in the window (SOLAR-555). An inverter the poller
  -- left out of the newest minute (SOLAR-296) keeps its day totals and its readAt; only
  -- the live figures below are limited to rows at v_ts. A row from before the plant's
  -- today (silent since yesterday) lists the inverter with no today counters (D1). Bounds are
  -- variables, not a join to a CTE, so each probe opens only the window's partitions
  -- (sn_ts index).
  r as (
    select x.*, x.ts >= v_glo as is_today from plants.inverter_info i
      cross join lateral (select rd.* from public.readings rd
                           where rd.sn = i.sn and rd.plant_id = v_plant and rd.ts >= v_from and rd.ts <= v_ts
                           order by rd.ts desc limit 1) x
     where i.plant_id = v_plant
  ),
  st as (
    select s.sn, jsonb_agg(jsonb_build_object('id', null, 'no', s.no, 'power', s.power_w, 'voltage', s.volt_v, 'current', s.current_a,
             'today', case when r.is_today then s.today_kwh end) order by s.no) as strings
      from r join public.strings s on s.plant_id = v_plant and s.sn = r.sn and s.ts = r.ts
     where s.ts >= v_from and s.ts <= v_ts
     group by s.sn
  ),
  inv as (
    select r.sn,
           jsonb_build_object(
             'sn', r.sn, 'alias', coalesce(m.alias, r.sn), 'model', m.model, 'status', r.status, 'gsn', m.gsn,
             'soft', m.soft_ver, 'hmi', m.hmi_ver, 'commType', m.comm_type,
             -- when the inverter took this reading, epoch seconds; a 5-minute logger can be minutes behind (0075)
             -- guarded: one malformed device_time must not take the whole snapshot down with a cast error
             'readAt', case when r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                         then extract(epoch from (r.device_time::timestamp at time zone public.plant_tz(v_plant)))::bigint end,
             'pv', jsonb_build_object('power', round(r.pv_w), 'today', case when r.is_today then r.pv_today_kwh end, 'total', r.pv_total_kwh, 'strings', coalesce(st.strings, '[]'::jsonb),
                     -- inputs the inverter reports, wired or not (0061); the page shows the rest as unused
                     'stringSlots', m.string_slots),
             'battery', jsonb_build_object(
               'power', round(abs(r.batt_w)), 'signedPower', round(r.batt_w),
               'soc', r.batt_soc, 'voltage', r.batt_voltage_v, 'current', r.batt_current_a, 'temperature', r.batt_temp_c,
               'capacity', m.capacity_ah, 'numberOfBatteries', m.number_of_batteries,
               'todayCharged', case when r.is_today then r.batt_chg_today_kwh end,
               'todayDischarged', case when r.is_today then r.batt_dischg_today_kwh end,
               'totalCharged', r.batt_chg_total_kwh, 'totalDischarged', r.batt_dischg_total_kwh,
               -- second bank (the API's *2 fields), only when the firmware reports one (0042)
               'bank2', case when r.batt2_soc is not null then jsonb_build_object(
                 'soc', r.batt2_soc, 'voltage', r.batt2_voltage_v, 'current', r.batt2_current_a,
                 'power', r.batt2_power_w, 'temperature', r.batt2_temp_c) end),
             'grid', jsonb_build_object(
               'power', round(r.grid_w), 'direction', case when r.grid_w >= 0 then 'importing' else 'exporting' end,
               'todayImport', case when r.is_today then r.grid_import_today_kwh end,
               'todayExport', case when r.is_today then r.grid_export_today_kwh end,
               'totalImport', r.grid_import_total_kwh, 'totalExport', r.grid_export_total_kwh,
               'frequency', r.grid_freq_hz, 'powerFactor', r.grid_pf,
               'voltage', r.grid_volt_v, 'relay', r.grid_relay_status,
               -- one entry per phase this inverter reports (L1 [, L2, L3])
               'voltages', (select jsonb_agg(v) from unnest(array[r.grid_volt_v, r.grid_volt_l2_v, r.grid_volt_l3_v]) v where v is not null)),
             'load', jsonb_build_object('power', round(r.load_w), 'today', case when r.is_today then r.load_today_kwh end, 'total', r.load_total_kwh, 'frequency', r.load_freq_hz),
             'output', jsonb_build_object('power', round(r.output_w), 'voltage', r.output_volt_v, 'frequency', r.output_freq_hz,
               'voltages', (select jsonb_agg(v) from unnest(array[r.output_volt_v, r.output_volt_l2_v, r.output_volt_l3_v]) v where v is not null))) as snap,
           r.ts, r.pv_w, r.load_w, r.grid_w, r.batt_w, r.batt_soc,
           coalesce(m.ord, 9999) as ord
      from r left join plants.meta_info m on m.sn = r.sn left join st on st.sn = r.sn
  ),
  -- live figures from the inverters in the newest minute only. Today's figures and every state
  -- word are the plant's answer (plants.now, SOLAR-705).
  totals as (
    select sum(round(pv_w)) filter (where ts = v_ts) as pv, sum(round(load_w)) filter (where ts = v_ts) as load,
           sum(round(grid_w)) filter (where ts = v_ts) as grid, sum(round(batt_w)) filter (where ts = v_ts) as batt,
           -- one shared pack: every inverter reads the same BMS, so take the first (master) rather than averaging copies
           case when (select battery_banks from cfg) = 'shared'
                then (select i.batt_soc from inv i where i.batt_soc > 0 and i.ts = v_ts order by i.ord, i.sn limit 1)
                else avg(batt_soc) filter (where batt_soc > 0 and ts = v_ts) end as soc
      from inv
  ),
  plant as (select pu.plant_id as id, pu.plant_name as name from plants.user_plants pu
             where pu.plant_id = v_plant and pu.user_id = auth.uid() limit 1)
  select jsonb_build_object(
    'generatedAt', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    -- the poller's last minute for this plant, as api_health answers it
    'lastTs', (select max(ts) from public.agg_minute where plant_id = v_plant),
    'plant', jsonb_build_object('id', (select id from plant), 'name', coalesce((select name from plant), 'My plant')),
    'totals', jsonb_build_object(
      'pv', t.pv, 'load', t.load, 'grid', t.grid, 'batteryPower', t.batt,
      'soc', case when t.soc is null then null else round(t.soc) end),
    'config', jsonb_build_object(
      'battCapacity', c.battery_kwh, 'reserve', c.battery_reserve_pct,
      'currency', c.currency, 'timezone', plants.tz(v_plant), 'tariffImport', c.tariff_import, 'tariffExport', c.tariff_export,
      'systemKwp', c.system_kwp, 'panelTilt', c.panel_tilt, 'panelAzimuth', c.panel_azimuth,
      'geometrySource', c.geometry_source,
      'batteryBanks', c.battery_banks, 'hasBattery', c.has_battery, 'hasGrid', c.has_grid, 'featuresSource', c.features_source,
      'battPositiveMeans', c.batt_positive_means, 'battSignSource', c.batt_sign_source,
      'forecastAvailable', v_plant = public.calibration_plant()),
    'inverters', coalesce((select jsonb_agg(snap order by ord, sn) from inv), '[]'::jsonb),
    -- History's progress (SOLAR-686 H16)
    'sync', history.progress(v_plant),
    -- the plant's answer: every state word, today's figures and trends (SOLAR-705)
    'state', (select n.answer from plants.now n where n.plant = v_plant))
    into v_out
  from totals t, cfg c;
  return v_out;
end $function$;;

-- the plant menu: each plant's stored answer, without the figures (one lookup per plant)
CREATE OR REPLACE FUNCTION public.api_plant_states()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', pu.plant_id,
           'state', n.answer - 'trends' - 'today' - 'gaps',
           'sync', history.progress(pu.plant_id))                              -- SOLAR-686 H16
         order by pu.linked_at, pu.plant_id), '[]'::jsonb)
    from plants.user_plants pu
    left join plants.now n on n.plant = pu.plant_id
   where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
$function$;

-- Settings > Logins: each login's word (R4), the same the plant's reason is made from
drop function public.api_logins();
CREATE OR REPLACE FUNCTION public.api_logins()
 RETURNS TABLE(account_id uuid, username text, status text, linked_at timestamp with time zone, last_ok_at timestamp with time zone, plants jsonb, kind text, word text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with me as (select auth.uid() u, (select id from billing.accounts where user_id = auth.uid()) acc)
  select a.id, a.username, a.status,
         case when a.kind = 'share' then (select min(x.linked_at) from plants.user_plants x where x.account_id = a.id and x.user_id = me.u)
              else a.linked_at end,
         a.last_ok_at,
         coalesce((select jsonb_agg(jsonb_build_object('plant_id', pu.plant_id, 'plant_name', pu.plant_name,
                     'paused', not exists (select 1 from billing.seats se where se.account = me.acc and se.plant = pu.plant_id
                                              and se.closed_at is null),
                     'linked_at', pu.linked_at,
                     'inverters', (select count(*) from private.inverters i where i.plant_id = pu.plant_id),
                     'share_gone', pu.share_gone_at is not null,
                     'started_at', (select s.started_at from private.plant_alert_state s where s.plant_id = pu.plant_id))
                   order by pu.linked_at, pu.plant_id)
                     from plants.user_plants pu where pu.account_id = a.id and pu.user_id = me.u), '[]'::jsonb),
         a.kind,
         plants.login_word(a.id)
    from plants.logins a cross join me
   where a.user_id = me.u
      or (a.kind = 'share' and exists (select 1 from plants.user_plants x where x.account_id = a.id and x.user_id = me.u))
   order by 4 desc
$function$;;
revoke all on function public.api_logins() from public, anon;
grant execute on function public.api_logins() to authenticated, service_role;

-- notify: the plant's answer, for the reports' grid line (G3)
CREATE OR REPLACE FUNCTION public.plant_now_get(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select n.answer from plants.now n where n.plant = p_plant
$function$;
revoke all on function public.plant_now_get(bigint) from public, anon, authenticated;
grant execute on function public.plant_now_get(bigint) to service_role;

CREATE OR REPLACE FUNCTION private.schedule_jobs()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare j record;
begin
  -- pg_cron keys a job by name and user: run as anyone else, every job would be made twice
  if current_user <> 'postgres' then
    raise exception 'run private.schedule_jobs() as postgres, not %', current_user using errcode = '42501';
  end if;
  for j in select * from (values
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '*/5 * * * *',        $c$select billing.delete_due()$c$),
    ('billing-run',          '*/5 4-5 * * *',      $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    ('ensure-partitions',    '0 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '5 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    ('history-totals',       '15 2 * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('grid-off',             '10 4 * * *',         $c$select private.grid_off_update_all()$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '*/15 * * * *',       $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    ('rollup-old-days',      '*/5 5-7 * * *',      $c$call private.rollup_old_days(31)$c$),
    ('reader',               '* * * * *',          $c$select private.call_fn('poll', jsonb_build_object('shard', s.shard, 'shards', s.shards, 'delay_ms', s.delay_ms), 55000) from private.poll_shards() s$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy');
end $function$;;

-- the plant-now job: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

-- every plant's first answer now, so no screen meets an empty one after the release
select plants.now_due(100000);

-- First steps and Settings: the "Uses the grid" prefill (G3)
CREATE OR REPLACE FUNCTION public.api_me()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'user', jsonb_build_object('id', auth.uid()),
    'prefs', coalesce((select prefs from public.profiles where user_id = auth.uid()), '{}'::jsonb),
    'plants', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', pu.plant_id, 'name', pu.plant_name, 'linkedAt', pu.linked_at,
               'config', (to_jsonb(c) - 'plant_id' - 'updated_by') || jsonb_build_object('timezone', plants.tz(pu.plant_id),
                 -- what "Uses the grid" opens on before the owner answers: the server's off-grid or not (SOLAR-705 G3)
                 'gridKind', (select n.answer->'grid'->>'kind' from plants.now n where n.plant = pu.plant_id)))
             order by pu.linked_at, pu.plant_id)
        from plants.user_plants pu
        left join plants.settings c on c.plant_id = pu.plant_id
       where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())), '[]'::jsonb))
$function$;;

-- G3: an owner's write of "Uses the grid" is their answer, even with the value already there
CREATE OR REPLACE FUNCTION plants.config_grid_answer()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null then return new; end if;
  -- only someone whose own login reads the plant answers for it: a visitor on a share can't
  -- turn off the owner's grid emails
  if not exists (select 1 from plants.login_plants lp join plants.logins l on l.id = lp.login
                  where lp.plant = new.plant_id and lp.gone_at is null and l.user_id = auth.uid() and l.kind = 'login') then
    raise exception 'only the plant''s owner sets Uses the grid' using errcode = '42501';
  end if;
  if new.has_grid is not null then
    new.features_source := 'user';
    new.features_updated_at := now();
  end if;
  return new;
end $function$;
create trigger plant_config_grid_answer before update of has_grid, grid_ask_at on public.plant_config
  for each row execute function plants.config_grid_answer();
