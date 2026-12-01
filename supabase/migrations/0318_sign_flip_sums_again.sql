-- ============================================================================
-- 0318 — a battery sign decision sums today and the day rows again (SOLAR-737).
--
-- public.batt_sign_detect turns a plant's stored battery watts round when the vote disagrees
-- with the sign the poller assumed. plants.now keeps today's sums and only adds newer minutes,
-- so today's charge and discharge kept the old sign until midnight, and plants.day_energy rows
-- (the fortnight's days are summed from the minutes) kept it for good.
-- Now what is kept carries the decision it was summed under (plant_config.batt_sign_updated_at,
-- read before the minutes): plants.now's sums and flows ('sign'), and day_energy.sign_at. The
-- next build sums today again, and plants.day_energy_run builds the day again, when it differs.
-- No locks added to batt_sign_detect (it runs plant by plant in one plant_checks transaction).
-- Rows built after the plant's decision take its stamp; older ones are built again.
-- Grants unchanged (create or replace keeps them).
-- ============================================================================

alter table plants.day_energy add column sign_at timestamptz;
comment on column plants.day_energy.sign_at is 'plant_config.batt_sign_updated_at when the row was built; built again when it differs (SOLAR-737)';
update plants.day_energy e set sign_at = pc.batt_sign_updated_at
  from public.plant_config pc
 where pc.plant_id = e.plant_id and pc.batt_sign_updated_at is not null and e.built_at > pc.batt_sign_updated_at;

CREATE OR REPLACE FUNCTION plants.day_figures(p_plant bigint, p_day date)
 RETURNS plants.day_energy
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r plants.day_energy;
  e record;
  h record;
  f double precision[];
begin
  -- the battery sign decision the minutes below were saved under, read before them: a decision
  -- that commits while they are read leaves a stamp that differs, and the day is built again (SOLAR-737)
  r.sign_at := (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = p_plant);
  -- the brand's finished day row (synced after the day ended); else, within the fortnight before
  -- today, the minute rows' totals; else none
  select pe.pv_kwh, pe.load_kwh, pe.imp_kwh, pe.exp_kwh, pe.chg_kwh, pe.dischg_kwh into e
    from public.plant_energy pe
   where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null
     and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)));
  if not found and p_day >= (now() at time zone plants.tz(p_plant))::date - 14 then
    select (sum(m.pv_w) / 60000.0)::double precision as pv_kwh, (sum(m.load_w) / 60000.0)::double precision as load_kwh,
           (sum(greatest(m.grid_w, 0)) / 60000.0)::double precision as imp_kwh, (sum(greatest(-m.grid_w, 0)) / 60000.0)::double precision as exp_kwh,
           (sum(greatest(m.batt_w, 0)) / 60000.0)::double precision as chg_kwh, (sum(greatest(-m.batt_w, 0)) / 60000.0)::double precision as dischg_kwh
      into e
      from public.agg_minute m
     where m.plant_id = p_plant and m.ts >= public.day_start_epoch_tz(p_day, plants.tz(p_plant))
       and m.ts < public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant));
  end if;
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
end $function$;

CREATE OR REPLACE FUNCTION plants.day_energy_run(p_limit integer DEFAULT 300)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
        -- yesterday's row built at midnight (plants.now_save) again once its last uploads are in (SOLAR-715)
        or (not d.final and c.day = pl.today - 1
            and d.built_at < to_timestamp(public.day_start_epoch_tz(pl.today, plants.tz(c.plant))) + interval '15 minutes'
            and now() >= to_timestamp(public.day_start_epoch_tz(pl.today, plants.tz(c.plant))) + interval '15 minutes')
        -- the brand's day row changed, or became finished (a nightly sync re-stamps rows it did not change)
        or exists (select 1 from public.plant_energy pe where pe.plant_id = c.plant and pe.bucket = 'day' and pe.period = c.day
                      and pe.pv_kwh is not null
                      and (d.src_synced is null
                           or (row(pe.pv_kwh, pe.load_kwh, pe.imp_kwh, pe.exp_kwh, pe.chg_kwh, pe.dischg_kwh) is distinct from
                               row(d.pv, d.load, d.imp, d.exp, d.chg, d.dischg) and d.final)
                           or (not d.final and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(c.day + 1, plants.tz(c.plant))))))
        -- built under another battery sign decision, which may have turned its minutes round (SOLAR-737)
        or d.sign_at is distinct from (select pc.batt_sign_updated_at from public.plant_config pc where pc.plant_id = c.plant)
        or exists (select 1 from history.days h where h.plant = c.plant and h.day = c.day and h.kind = 'minutes'
                      and h.status <> 'queued' and h.closed_at > coalesce(d.src_refill, '-infinity'))
     order by c.day desc
     limit p_limit
  loop
    -- the plant's day-row lock: plants.now_save only tries it, so neither waits on the other in a cycle
    perform pg_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(t.plant::text));
    insert into plants.day_energy select r.* from plants.day_figures(t.plant, t.day) r
    on conflict (plant_id, day) do update set
      pv = excluded.pv, load = excluded.load, imp = excluded.imp, exp = excluded.exp, chg = excluded.chg, dischg = excluded.dischg,
      pv_home = excluded.pv_home, pv_batt = excluded.pv_batt, pv_grid = excluded.pv_grid, batt_home = excluded.batt_home,
      batt_grid = excluded.batt_grid, grid_home = excluded.grid_home, grid_batt = excluded.grid_batt,
      measured = excluded.measured, independence = excluded.independence, final = excluded.final,
      src_synced = excluded.src_synced, src_refill = excluded.src_refill, has_batt = excluded.has_batt,
      has_grid = excluded.has_grid, built_at = excluded.built_at, sign_at = excluded.sign_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $function$;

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
  batt jsonb; to_empty int; to_full int; fresh bigint;
  live jsonb; l_ts bigint; l_w double precision; l_soc double precision; l_sign int;
  g_lo bigint; g3_lo bigint; offs bigint[];
  t record; today jsonb; base jsonb; cut bigint;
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
  select max(a.ts) into last_ts from public.agg_minute a where a.plant_id = p_plant;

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
      from (select i.sn, x.dev, x.batt_w, x.ts, x.pv_w, x.load_w, x.grid_w, x.bw, x.soc, u.seen, u.k, u.first,
                   coalesce(mi.ord, 9999) as ord, max(x.ts) over () as top
              from plants.inverter_info i
              left join lateral (
                select case when r.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                            then extract(epoch from (r.device_time::timestamp at time zone tz))::bigint end as dev,
                       case when r.ts > now_s - 900 then r.batt_w end as batt_w, r.ts,
                       r.pv_w, r.load_w, r.grid_w, r.batt_w as bw, r.batt_soc as soc
                  from public.readings r
                 where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 2 * 86400 and r.ts <= now_s
                 order by r.ts desc limit 1) x on true
              left join plants.meta_info mi on mi.sn = i.sn
              cross join lateral (
                select max(q.f) as seen, min(q.f) as first, count(*) as k
                  from (select min(r.ts) as f from public.readings r
                         where r.sn = i.sn and r.plant_id = p_plant and r.ts > now_s - 1800 and r.ts <= now_s
                           and r.device_time is not null
                         group by r.device_time) q) u
             where i.plant_id = p_plant and x.ts is not null) y
     order by y.sn
  loop
    n_inv := n_inv + 1;
    if n_inv = 1 then
      live := jsonb_build_object('ts', inv.top, 'pv', inv.l_pv, 'load', inv.l_load, 'grid', inv.l_grid, 'batt', inv.l_batt,
        'battSign', sign(inv.l_braw),
        'soc', round(case when c.battery_banks = 'shared' then inv.l_first else inv.l_avg end));
    end if;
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

  -- G1, G3: one read of the grid minutes (SOLAR-716): the last 20 min, or back to the last
  -- build's newest minute when that is older (at most a day)
  g3_lo := greatest(coalesce(o.grid_seen_ts, now_s - 600), now_s - 86400) + 1;
  g_lo := least(now_s - 1200, g3_lo);
  with g as materialized (select * from private.grid_minutes(p_plant, g_lo, now_s + 60)),
  g3 as (select max(g.ts) filter (where g.present) as on_ts, max(g.ts) as last_ts,
                count(*) filter (where not g.present) as off_all
           from g where g.ts >= g3_lo)
  select g1.ts as g1_ts, g1.present as g1_on, g1.at as g1_at, g3.on_ts, g3.last_ts, g3.off_all,
         (select count(*) from g where g.ts > g3.on_ts and not g.present) as off_after,
         array(select g.ts from g where not g.present order by g.ts) as offs
    into m
    from g3 left join lateral (
      -- G1: the newest minute of the one grid rule whose evidence is under 10 min old
      select g.ts, g.present, g.at from g where g.ts >= now_s - 1200 and g.at >= now_s - 600
       order by g.ts desc limit 1) g1 on true;
  g_ts := m.g1_ts; g_on := m.g1_on; offs := m.offs;
  g_now := case when g_ts is null then 'unknown' when g_on then 'on' else 'off' end;
  if g_ts is not null then due := least(due, m.g1_at + 601); end if;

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
  kind := case when g_now = 'on' then 'grid'
               when uses is false then 'off_grid'
               when uses is null and n.grid_off_n >= 1440 then 'off_grid'
               when g_now = 'off' then 'outage'
               else 'grid' end;
  -- the outage's start: the first Off minute after the last On (G2). From the read above when it
  -- reaches back to the last On; else the last build's, the last On unchanged, until the plant's
  -- 5-minute slot, which reads back (a late brand-history minute can move the start); else read back.
  if kind = 'outage' then
    if n.grid_on_at + 1 >= g_lo then
      since := (select min(x) from unnest(offs) x where x > n.grid_on_at);
    elsif not p_full and extract(epoch from o.built_at) >= slot and o.grid_on_at = n.grid_on_at
          and o.answer->'grid'->>'since' is not null then
      since := (o.answer->'grid'->>'since')::bigint;
    else
      since := (select min(g.ts) from private.grid_minutes(p_plant, n.grid_on_at + 1, now_s + 60) g where not g.present);
    end if;
  end if;
  ask := uses is false and g_now = 'on' and n.grid_on_from is not null and now_s - n.grid_on_from >= 7 * 86400
         and (c.grid_ask_at is null or c.grid_ask_at < to_timestamp(n.grid_on_from));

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

  -- D1, D2, D3: today from the minute data, from minute 1; none before the day's first reading
  -- The sums up to 10 min ago are kept (n.sums) and grow by the minutes since; the last 10 min are
  -- summed each time, as a minute can still change there. A refill (p_full) or a new day sums
  -- the whole day again.
  cut := greatest(lo, (now_s / 60) * 60 - 600);
  base := case when not p_full and o.sums->>'day' = d::text and (o.sums->>'upto')::bigint <= cut
                     and o.sums->>'sign' is not distinct from sgn then o.sums end;
  select jsonb_build_object('day', d, 'upto', cut, 'sign', sgn,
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
  -- D4: every 5 min, and at once on a new day; a reader's save leaves them to the job (p_trends)
  -- a new day's trends at once, whoever builds it, so no minute shows today's figures with
  -- yesterday's trends
  tick := (o.trends_at is null or extract(epoch from o.trends_at) < slot or (o.trends_at at time zone tz)::date <> d)
          and (p_trends or o.trends_at is null or (o.trends_at at time zone tz)::date <> d);
  -- SOLAR-715: today's flows from the day's 5-minute readings, every 5 min as the trends (at once
  -- on a new day), brought down to today's totals at each build as a past day's are (day_split)
  if p_full or o.flows is null or o.flows->>'day' <> d::text or o.flows->>'sign' is distinct from sgn or tick then
    n.flows := jsonb_build_object('day', d, 'sign', sgn, 'f', to_jsonb(plants.day_flows_raw(p_plant, d)));
  else
    n.flows := o.flows;
  end if;
  if t.k > 0 then
    fl := plants.day_split(case when n.flows->>'day' = d::text
                                then array(select x::float8 from jsonb_array_elements_text(n.flows->'f') x) end,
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

  -- SOLAR-715: every figure from one place (plants.now_figures). The finished days' part (n.base)
  -- is worked out once a day, in the build that turns the day, and again when its rows change
  -- (plants.base_version: a day row built again by plants.day_energy_run after a refill, the
  -- brand's finished row or a battery or grid setting; a brand month row synced)
  n.base := case when not p_full and o.base->>'day' = d::text
                      and o.base->'v' = plants.base_version(p_plant)
                 then o.base else plants.now_base(p_plant, d) end;
  fig := plants.now_figures(p_plant, p_at, n.base, today, case when not tick then o.trends end,
                            case when t.k > 0 then array[t.pv, t.load, t.imp] end);
  n.trends := fig->'trends';
  n.trends_at := case when tick then p_at else o.trends_at end;
  -- trends left to the job by a reader's save are due now, not at the next slot
  due := least(due, case when tick or extract(epoch from n.trends_at) >= slot then slot + 300 else now_s end);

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
    -- L1: live watts and charge; nothing read in 2 days keeps the last sample
    'live', coalesce(live, o.answer->'live'),
    'inverters', invs, 'late', n_late, 'notReporting', n_off, 'total', n_inv,
    'grid', jsonb_build_object('now', g_now, 'at', g_ts, 'kind', kind, 'uses', uses, 'since', since, 'askBack', ask),
    'battery', batt,
    'today', today,
    'trends', n.trends,
    'figures', fig - 'trends',
    -- the past days' stamp: it changes when a day row is built again (a refill, a rebuild) or the
    -- battery's sign is turned on the stored minutes, so a day graph kept in the browser is asked
    -- for again (SOLAR-717)
    'dayRev', left(md5((n.base->'v')::text || coalesce(c.batt_sign_updated_at::text, '')), 8),
    'fetching', fetching, 'gaps', gaps);
  return n;
end $function$;

