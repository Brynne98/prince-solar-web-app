-- SOLAR-715 step (a): the server works out each day's figures once, flows included. Nothing reads
-- them yet: the screens and emails switch over in step (b), so this release changes nothing shown.
--   plants.day_flows_raw  the seven flows of a day from its 5-minute readings, as the screens
--                          work them out today (public/tabs.jsx dayFlows)
--   plants.day_split      the flows brought down to the day's totals as shown (tabs.jsx dayShares)
--   plants.day_ratios     saved and independence: the one formula
--   plants.day_figures    one day's row: totals, flows, independence (saved is worked out where it
--                          is read, at the plant's rate then)
--   plants.day_energy     a row per plant and day since its first reading, kept by
--                          plants.day_energy_run (a job, which also fills every past day once)
--   plants.now            today's flows in the answer (today.flows), from the day's readings each
--                          5 min, brought down to today's totals each build
begin;
set local lock_timeout = '5s';

create table plants.day_energy (
  plant_id     bigint not null references plants.plants (id) on delete cascade,
  day          date not null,
  -- the day's totals as the 30 days have them (public._plant_day_energy); null: none
  pv           double precision,
  load         double precision,
  imp          double precision,
  exp          double precision,
  chg          double precision,
  dischg       double precision,
  -- the flows, kWh, brought down to the totals as shown; Not measured is a card's total less its flows
  pv_home      double precision not null,
  pv_batt      double precision not null,
  pv_grid      double precision not null,
  batt_home    double precision not null,
  batt_grid    double precision not null,
  grid_home    double precision not null,
  grid_batt    double precision not null,
  measured     boolean not null,            -- the day has 5-minute readings to split
  independence double precision,            -- %, null: no home use
  -- what it was built from: built again when any of these change
  final        boolean not null,            -- totals from the brand's finished day row
  src_synced   timestamptz,                 -- that row's synced_at
  src_refill   timestamptz,                 -- the newest closed refill of the day
  has_batt     boolean not null,
  has_grid     boolean not null,
  built_at     timestamptz not null default now(),
  primary key (plant_id, day)
);
alter table plants.day_energy enable row level security;
revoke all on plants.day_energy from public, anon, authenticated;

alter table plants.now add column flows jsonb;   -- today's flows from the readings {day, f: [7]}, every 5 min

-- The seven flows of a day, kWh, from its 5-minute readings (public.q_day_agg, as the day chart
-- has them). Solar serves the house first, then the battery, then the grid; the house takes
-- solar, then the battery, then the grid. agg sign: batt + charging, grid + importing.
-- Order: pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt.
create function plants.day_flows_raw(p_plant bigint, p_day date)
returns double precision[]
  language sql stable security definer set search_path to '' as $$
  select array[coalesce(sum(f.pv_home), 0), coalesce(sum(f.pv_batt), 0), coalesce(sum(f.pv_grid), 0),
               coalesce(sum(f.batt_home), 0), coalesce(sum(f.batt_grid), 0), coalesce(sum(f.grid_home), 0),
               coalesce(sum(f.grid_batt), 0)]::double precision[]
    from public.q_day_agg(p_plant, p_day, null) q
    cross join lateral (select greatest(0, coalesce(q.pv_w, 0))::float8 as pv, greatest(0, coalesce(q.load_w, 0))::float8 as load,
                               greatest(0, coalesce(q.batt_w, 0))::float8 as chg, greatest(0, -coalesce(q.batt_w, 0))::float8 as dis,
                               greatest(0, coalesce(q.grid_w, 0))::float8 as imp, greatest(0, -coalesce(q.grid_w, 0))::float8 as exp) v
    cross join lateral (select least(v.pv, v.load) as ph) a
    cross join lateral (select least(v.pv - a.ph, v.chg) as pb, least(v.load - a.ph, v.dis) as bh) b
    cross join lateral (select least(v.load - a.ph - b.bh, v.imp) as gh, least(v.pv - a.ph - b.pb, v.exp) as pg) c
    cross join lateral (select a.ph / 12000.0 as pv_home, b.pb / 12000.0 as pv_batt, c.pg / 12000.0 as pv_grid,
                               b.bh / 12000.0 as batt_home, least(v.dis - b.bh, v.exp - c.pg) / 12000.0 as batt_grid,
                               c.gh / 12000.0 as grid_home, greatest(0, least(v.imp - c.gh, v.chg - b.pb)) / 12000.0 as grid_batt) f
$$;

-- The flows brought down to the day's totals as shown: each total rounded as the screens show it
-- (0.1 kWh, or 0.01 MWh from 1,000 kWh); a set of flows that passes its total (solar's three, the
-- home's three, ...) comes down to it in proportion, six times round. Totals in the order pv,
-- load, imp, exp, chg, dischg; a null total holds nothing down. A plant with no battery or no grid
-- has none of those flows.
create function plants.day_split(p_raw double precision[], p_tot double precision[], p_batt boolean, p_grid boolean)
returns double precision[]
  language plpgsql immutable set search_path to '' as $$
declare
  f double precision[] := p_raw;
  sets int[][] := array[[1, 2, 3], [1, 4, 6], [6, 7, 0], [3, 5, 0], [2, 7, 0], [4, 5, 0]];
  tt double precision[] := array[null, null, null, null, null, null]::double precision[];
  s int; k int; sm double precision;
begin
  for k in 1 .. 7 loop
    f[k] := greatest(0, coalesce(f[k], 0));
    if (not p_batt and k in (2, 4, 5, 7)) or (not p_grid and k in (3, 5, 6, 7)) then f[k] := 0; end if;
  end loop;
  for s in 1 .. 6 loop
    if p_tot[s] is not null and p_tot[s] >= 0 then
      tt[s] := round(p_tot[s]::numeric, 1);
      if tt[s] >= 1000 then tt[s] := round(tt[s]::numeric, -1); end if;
    end if;
  end loop;
  for n in 1 .. 6 loop
    for s in 1 .. 6 loop
      continue when tt[s] is null;
      sm := 0;
      for k in 1 .. 3 loop if sets[s][k] > 0 then sm := sm + f[sets[s][k]]; end if; end loop;
      if sm > tt[s] then
        for k in 1 .. 3 loop if sets[s][k] > 0 then f[sets[s][k]] := f[sets[s][k]] * tt[s] / sm; end if; end loop;
      end if;
    end loop;
  end loop;
  return f;
end $$;

-- Saved and independence, the one formula: what the house used that the grid did not supply, at
-- the import rate (null with no rate); its share of the house's use, 0 to 100 (null with no use).
create function plants.day_ratios(p_load double precision, p_imp double precision, p_rate double precision,
                                  out saved double precision, out independence double precision)
  language sql immutable set search_path to '' as $$
  select case when p_rate > 0 then greatest(coalesce(p_load, 0) - coalesce(p_imp, 0), 0) * p_rate end,
         case when p_load > 0 then least(100, greatest(0, 100 * (1 - coalesce(p_imp, 0) / p_load))) end
$$;

-- As the screens have them: a battery unless set to none; a grid unless off-grid.
create function plants.day_has(p_plant bigint, out batt boolean, out grid boolean)
  language sql stable security definer set search_path to '' as $$
  select coalesce((select c.has_battery from public.plant_config c where c.plant_id = p_plant), true) is distinct from false,
         coalesce((select n.answer->'grid'->>'kind' from plants.now n where n.plant = p_plant), '') <> 'off_grid'
$$;

-- One day's row: its totals as the 30 days have them, the flows brought down to them.
create function plants.day_figures(p_plant bigint, p_day date)
returns plants.day_energy
  language plpgsql stable security definer set search_path to '' as $$
declare
  r plants.day_energy;
  e record;
  h record;
  f double precision[];
begin
  -- as the 30 days have it: a day with no finished brand row has the minute rows' totals only
  -- within the fortnight before today, else none
  select * into e from public._plant_day_energy(p_plant, p_day, greatest(p_day, (now() at time zone plants.tz(p_plant))::date)) x
   where x.period = p_day limit 1;
  select * into h from plants.day_has(p_plant);
  f := plants.day_split(plants.day_flows_raw(p_plant, p_day),
                        array[e.pv_kwh, e.load_kwh, e.imp_kwh, e.exp_kwh, e.chg_kwh, e.dischg_kwh], h.batt, h.grid);
  r.plant_id := p_plant; r.day := p_day;
  r.pv := e.pv_kwh; r.load := e.load_kwh; r.imp := e.imp_kwh; r.exp := e.exp_kwh; r.chg := e.chg_kwh; r.dischg := e.dischg_kwh;
  r.pv_home := f[1]; r.pv_batt := f[2]; r.pv_grid := f[3]; r.batt_home := f[4]; r.batt_grid := f[5];
  r.grid_home := f[6]; r.grid_batt := f[7];
  r.measured := exists (select 1 from public.q_day_agg(p_plant, p_day, null));
  r.independence := (plants.day_ratios(e.load_kwh, e.imp_kwh, null)).independence;
  select pe.synced_at, pe.synced_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)))
    into r.src_synced, r.final
    from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null;
  r.final := coalesce(r.final, false);
  r.src_refill := (select max(x.closed_at) from history.days x where x.plant = p_plant and x.day = p_day and x.kind = 'minutes' and x.status <> 'queued');
  r.has_batt := h.batt; r.has_grid := h.grid;
  r.built_at := now();
  return r;
end $$;

-- Keeps plants.day_energy: a row for every day since the plant's first reading, built again when
-- what it was built from changes (the brand's day row synced, a refill closed, the battery or
-- grid setting, or each hour while not final within the fortnight the minute rows answer for).
-- The first runs fill every past day, newest first, p_limit days a run; a plant whose history is
-- being deleted is left alone. Every 5 min off the reader's :00 and :30 (SOLAR-711).
create function plants.day_energy_run(p_limit integer default 300)
returns jsonb
  language plpgsql security definer set search_path to '' as $$
declare
  t record; n int := 0; t0 timestamptz := clock_timestamp();
begin
  for t in
    with pl as (
      select p.id as plant, (now() at time zone plants.tz(p.id))::date as today, h.batt, h.grid,
             least((select min(pe.period) from public.plant_energy pe where pe.plant_id = p.id and pe.bucket = 'day'),
                   (select (to_timestamp(min(f.ts)) at time zone plants.tz(p.id))::date from public.agg_5m f where f.plant_id = p.id),
                   (select (to_timestamp(min(a.ts)) at time zone plants.tz(p.id))::date from public.agg_minute a where a.plant_id = p.id)) as first
        from plants.plants p cross join lateral plants.day_has(p.id) h
       where not exists (select 1 from private.history_delete_queue q where q.plant_id = p.id)),
    cand as (select pl.plant, g::date as day from pl cross join generate_series(pl.first, pl.today - 1, interval '1 day') g where pl.first is not null)
    select c.plant, c.day
      from cand c
      join pl on pl.plant = c.plant
      left join plants.day_energy d on d.plant_id = c.plant and d.day = c.day
     where d.plant_id is null
        or d.has_batt <> pl.batt or d.has_grid <> pl.grid
        -- yesterday's last minutes land after midnight; a day leaving the fortnight loses its minute totals
        or (not d.final and c.day in (pl.today - 1, pl.today - 15) and d.built_at < now() - interval '1 hour')
        -- the brand's day row changed, or became finished (a nightly sync re-stamps rows it did not change)
        or exists (select 1 from public.plant_energy pe where pe.plant_id = c.plant and pe.bucket = 'day' and pe.period = c.day
                      and pe.pv_kwh is not null
                      and (d.src_synced is null
                           or (row(pe.pv_kwh, pe.load_kwh, pe.imp_kwh, pe.exp_kwh, pe.chg_kwh, pe.dischg_kwh) is distinct from
                               row(d.pv, d.load, d.imp, d.exp, d.chg, d.dischg) and d.final)
                           or (not d.final and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(c.day + 1, plants.tz(c.plant))))))
        or exists (select 1 from history.days h where h.plant = c.plant and h.day = c.day and h.kind = 'minutes'
                      and h.status <> 'queued' and h.closed_at > coalesce(d.src_refill, '-infinity'))
     order by c.day desc
     limit p_limit
  loop
    insert into plants.day_energy select r.* from plants.day_figures(t.plant, t.day) r
    on conflict (plant_id, day) do update set
      pv = excluded.pv, load = excluded.load, imp = excluded.imp, exp = excluded.exp, chg = excluded.chg, dischg = excluded.dischg,
      pv_home = excluded.pv_home, pv_batt = excluded.pv_batt, pv_grid = excluded.pv_grid, batt_home = excluded.batt_home,
      batt_grid = excluded.batt_grid, grid_home = excluded.grid_home, grid_batt = excluded.grid_batt,
      measured = excluded.measured, independence = excluded.independence, final = excluded.final,
      src_synced = excluded.src_synced, src_refill = excluded.src_refill, has_batt = excluded.has_batt,
      has_grid = excluded.has_grid, built_at = excluded.built_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $$;

revoke all on function plants.day_flows_raw(bigint, date) from public, anon, authenticated;
revoke all on function plants.day_split(double precision[], double precision[], boolean, boolean) from public, anon, authenticated;
revoke all on function plants.day_ratios(double precision, double precision, double precision) from public, anon, authenticated;
revoke all on function plants.day_has(bigint) from public, anon, authenticated;
revoke all on function plants.day_figures(bigint, date) from public, anon, authenticated;
revoke all on function plants.day_energy_run(integer) from public, anon, authenticated;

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
  fl double precision[];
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
  -- SOLAR-715: today's flows from the day's 5-minute readings, every 5 min as the trends (at once
  -- on a new day), brought down to today's totals at each build as a past day's are (day_split)
  if p_full or o.flows is null or o.flows->>'day' <> d::text
     or (p_trends and (o.trends_at is null or o.trends_at <= p_at - interval '5 minutes')) then
    n.flows := jsonb_build_object('day', d, 'f', to_jsonb(plants.day_flows_raw(p_plant, d)));
  else
    n.flows := o.flows;
  end if;
  if t.k > 0 then
    fl := plants.day_split(case when n.flows->>'day' = d::text
                                then array(select x::float8 from jsonb_array_elements_text(n.flows->'f') x) end,
                           array[round(t.pv::numeric, 2), round(t.load::numeric, 2), round(t.imp::numeric, 2),
                                 round(t.exp::numeric, 2), round(t.chg::numeric, 2), round(t.dischg::numeric, 2)]::float8[],
                           coalesce(c.has_battery, true), coalesce(kind, '') <> 'off_grid');
    select * into m from plants.day_ratios(t.load, t.imp, c.tariff_import);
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
end $function$;;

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
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums,
    flows = excluded.flows;
  return n.answer;
end $function$;;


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
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
    ('ensure-partitions',    '0 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '5 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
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

CREATE OR REPLACE FUNCTION private.plant_readings_delete(p_plant bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  out jsonb := '{}'::jsonb;
  n bigint;
  t0 timestamptz := clock_timestamp();                                    -- 0270
  t1 timestamptz;                                                         -- 0270
  t2 timestamptz;                                                         -- 0270
begin
  begin                                                                   -- 0270
  -- waits for a running rollup slice (SOLAR-651), so the slice cannot write back what this deletes
  perform pg_advisory_xact_lock_shared(8, 651);
  t1 := clock_timestamp();                                                -- 0270
  delete from public.readings            where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('readings', n);
  delete from public.strings             where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('strings', n);
  t2 := clock_timestamp();                                                -- 0270
  delete from public.readings_5m         where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('readings_5m', n);
  delete from public.strings_5m          where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('strings_5m', n);
  delete from public.agg_minute          where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('agg_minute', n);
  delete from public.agg_5m              where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('agg_5m', n);
  delete from public.plant_energy        where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('plant_energy', n);
  delete from plants.day_energy          where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('day_energy', n);   -- SOLAR-715
  delete from public.inverter_history    where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('inverter_history', n);
  delete from public.inverter_history_5m where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('inverter_history_5m', n);
  delete from public.grid_off            where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('grid_off', n);
  delete from private.gaps               where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('gaps', n);
  delete from private.grid_off_progress  where plant_id = p_plant;
  exception when query_canceled then                                     -- 0270
    -- the timeout rolls back the log row below; the split goes to the server log instead
    raise log 'plant_readings_delete canceled: plant % wait % ms, raw % ms, rest % ms', p_plant,
      round(extract(epoch from coalesce(t1, clock_timestamp()) - t0) * 1000),
      round(extract(epoch from coalesce(t2, clock_timestamp()) - coalesce(t1, clock_timestamp())) * 1000),
      round(extract(epoch from clock_timestamp() - coalesce(t2, clock_timestamp())) * 1000);
    raise;
  end;
  insert into private.history_delete_log                                 -- 0270
    (plant_id, caller, timeout, wait_ms, raw_ms, rest_ms, counts)
  values (p_plant,
    coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'role', session_user::text),
    current_setting('statement_timeout', true),
    round(extract(epoch from t1 - t0) * 1000),
    round(extract(epoch from t2 - t1) * 1000),
    round(extract(epoch from clock_timestamp() - t2) * 1000),
    out);
  return out;
end $function$;;

CREATE OR REPLACE PROCEDURE private.history_delete_run(IN p_cap interval DEFAULT '00:00:45'::interval, IN p_batch integer DEFAULT 5000)
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
declare
  started timestamptz := clock_timestamp();
  q record;
  c record;
  t text;
  k text;
  n bigint;
  pass_rows bigint;
  t0 timestamptz;
  got boolean;
  no_fence boolean := false;
begin
  -- one run at a time; a session lock, as each commit lets transaction locks go
  if not pg_try_advisory_lock(8, 6590) then return; end if;

  <<plants>>
  loop
    exit when clock_timestamp() - started > p_cap;
    -- without the fence this run, only plants already fenced
    select * into q from private.history_delete_queue where not no_fence or fenced_at is not null
     order by queued_at, plant_id limit 1;
    exit when not found;

    -- the writers with no version check that began before the plant was listed end first;
    -- try, never queue for it (a queued take would stall every writer behind it)
    if q.fenced_at is null then
      t0 := clock_timestamp();
      got := false;
      for i in 1..50 loop
        if pg_try_advisory_xact_lock(8, 659) then got := true; exit; end if;
        perform pg_sleep(0.1);
      end loop;
      if not got then no_fence := true; continue; end if;
      update private.history_delete_queue
         set fenced_at = clock_timestamp(), wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
       where plant_id = q.plant_id;
      commit;
    end if;

    pass_rows := 0;
    -- raw minutes: one day partition at a time
    for c in select ch.oid::regclass::text as rel, pa.relname as parent
               from pg_inherits i join pg_class ch on ch.oid = i.inhrelid join pg_class pa on pa.oid = i.inhparent
              where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
              order by pa.relname, ch.relname loop
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        begin
          execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', c.rel, c.rel)
            using q.plant_id, p_batch;
          get diagnostics n = row_count;
        exception when undefined_table then
          n := 0;   -- the nightly rollup dropped the day meanwhile
        end;
        update private.history_delete_queue
           set raw_ms = raw_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(c.parent, coalesce((counts->>c.parent)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a rollup slice that read the raw rows before they went ends first, so its 5-minute
    -- rows are there to delete below (it holds (8, 651) exclusive; nothing is locked here).
    -- Tried, not waited for: the run keeps to its cap; the next run carries on.
    t0 := clock_timestamp();
    got := false;
    for i in 1..50 loop
      if pg_try_advisory_xact_lock_shared(8, 651) then got := true; exit; end if;
      perform pg_sleep(0.1);
    end loop;
    exit plants when not got;
    update private.history_delete_queue set wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
     where plant_id = q.plant_id;
    commit;

    -- sources before what is made from them
    foreach t in array array['public.agg_minute', 'public.inverter_history', 'public.readings_5m', 'public.strings_5m',
                             'public.agg_5m', 'public.inverter_history_5m', 'public.plant_energy', 'public.grid_off',
                             'private.gaps', 'private.grid_off_progress', 'plants.day_energy'] loop
      k := split_part(t, '.', 2);
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', t, t)
          using q.plant_id, p_batch;
        get diagnostics n = row_count;
        update private.history_delete_queue
           set rest_ms = rest_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(k, coalesce((counts->>k)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a whole pass found nothing: done
    update private.history_delete_queue set passes = passes + 1 where plant_id = q.plant_id;
    if pass_rows = 0 then
      insert into private.history_delete_log (plant_id, caller, timeout, wait_ms, raw_ms, rest_ms, counts)
      select plant_id, 'worker', current_setting('statement_timeout', true), wait_ms, raw_ms, rest_ms, counts
        from private.history_delete_queue where plant_id = q.plant_id;
      delete from private.history_delete_queue where plant_id = q.plant_id;
    end if;
    commit;
  end loop;

  perform pg_advisory_unlock(8, 6590);
end $procedure$;;

-- the job: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
