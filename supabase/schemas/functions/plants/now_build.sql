CREATE OR REPLACE FUNCTION plants.now_build(p_plant bigint, p_old plants.now, p_at timestamp with time zone DEFAULT now())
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
  b record; batt jsonb; to_empty int; to_full int;
  t record; today jsonb;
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
    age := now_s - inv.seen;
    st := case when inv.seen is null or age > 900 then 'not_reporting' when age > 2 * rh then 'late' else 'on_time' end;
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
  select array_agg(plants.login_word(l.id, p_at) order by l.id), count(*), coalesce(bool_and(lp.gone_at is not null), false),
         max(l.last_try_at)
    into words, n_links, all_gone, last_try
    from plants.login_plants lp join plants.logins l on l.id = lp.login
   where lp.plant = p_plant and l.status <> 'disabled';
  login := case when n_links = 0 then null
                when 'ok' = any (words) then 'ok'
                when 'reconnected' = any (words) then 'reconnected'
                when 'couldnt_refresh' = any (words) then 'couldnt_refresh'
                when 'not_answering' = any (words) then 'not_answering'
                else 'needs_reconnect' end;
  if status in ('delayed', 'offline', 'no_reading') then
    reason := case
      when n_links > 0 and login = 'needs_reconnect' then 'login_refused'
      when n_links = 0 or all_gone then 'plant_gone'
      when login = 'reconnected' then 'reconnected'
      when login = 'not_answering' then 'brand_down'
      when login = 'couldnt_refresh' or last_try < p_at - interval '3 minutes' then 'our_side'
      else 'not_uploading' end;
    -- reasons turn on the logins' clocks: look again each minute
    due := least(due, now_s + 60);
  end if;

  -- G1: the newest minute of the one grid rule, if under 10 min old
  select g.ts, g.present into g_ts, g_on
    from private.grid_minutes(p_plant, now_s - 600, now_s + 60) g order by g.ts desc limit 1;
  g_now := case when g_ts is null then 'unknown' when g_on then 'on' else 'off' end;
  if g_ts is not null then due := least(due, g_ts + 601); end if;

  -- G3
  n.grid_on_at := coalesce(o.grid_on_at,
    (select coalesce(max(g.ts), 0) from private.grid_minutes(p_plant, now_s - 2 * 86400, now_s) g where g.present));
  n.grid_off_n := coalesce(o.grid_off_n, 0);
  n.grid_seen_ts := o.grid_seen_ts;
  n.grid_on_from := o.grid_on_from;
  if g_now = 'on' then
    n.grid_on_at := greatest(n.grid_on_at, g_ts);
    n.grid_on_from := coalesce(o.grid_on_from, g_ts);
    n.grid_off_n := 0;
  elsif g_now = 'off' then
    n.grid_on_from := null;
    if g_ts > coalesce(o.grid_seen_ts, 0) then n.grid_off_n := n.grid_off_n + 1; end if;
  end if;
  if g_ts is not null then n.grid_seen_ts := greatest(coalesce(o.grid_seen_ts, 0), g_ts); end if;
  uses := case when c.features_source = 'user' then c.has_grid end;
  kind := case when g_now = 'on' then 'grid'
               when uses is false then 'off_grid'
               when uses is null and n.grid_off_n >= 1440 then 'off_grid'
               when g_now = 'off' then 'outage'
               else 'grid' end;
  since := case when kind = 'outage' then greatest(n.grid_on_at + 60, coalesce(n.grid_seen_ts - 60 * (n.grid_off_n - 1), 0)) end;
  ask := uses is false and n.grid_on_from is not null and now_s - n.grid_on_from >= 7 * 86400
         and (c.grid_ask_at is null or c.grid_ask_at < to_timestamp(n.grid_on_from));

  -- B1, B2: the newest minute's battery, by the brand's sign (+ = charging), no threshold
  if coalesce(c.has_battery, true) then
    select a.ts, a.batt_w, a.soc into b from public.agg_minute a
     where a.plant_id = p_plant and a.ts = last_ts and a.ts > now_s - 900;
    if b.ts is not null and b.batt_w is not null and b.ts > now_s - 180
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
  end if;

  -- D1, D2, D3: today from the minute data, from minute 1; none before the day's first reading
  select count(*) as k, sum(a.pv_w) / 60000.0 as pv, sum(a.load_w) / 60000.0 as load,
         sum(greatest(a.grid_w, 0)) / 60000.0 as imp, sum(greatest(-a.grid_w, 0)) / 60000.0 as exp,
         sum(greatest(a.batt_w, 0)) / 60000.0 as chg, sum(greatest(-a.batt_w, 0)) / 60000.0 as dischg
    into t from public.agg_minute a where a.plant_id = p_plant and a.ts >= lo and a.ts < nxt;
  if t.k > 0 then
    today := jsonb_build_object(
      'pv', round(coalesce(t.pv, 0)::numeric, 2), 'load', round(coalesce(t.load, 0)::numeric, 2),
      'imp', round(coalesce(t.imp, 0)::numeric, 2), 'exp', round(coalesce(t.exp, 0)::numeric, 2),
      'chg', round(coalesce(t.chg, 0)::numeric, 2), 'dischg', round(coalesce(t.dischg, 0)::numeric, 2),
      -- one formula, as the emails: what the house used that the grid did not supply, at the rate
      'saved', case when c.tariff_import > 0 then round((greatest(coalesce(t.load, 0) - coalesce(t.imp, 0), 0) * c.tariff_import)::numeric, 2) end,
      'independence', case when t.load > 0 then round(least(100, greatest(0, 100 * (1 - coalesce(t.imp, 0) / t.load)))::numeric, 1) end);
  end if;

  -- D4: every 5 min, and at once on a new day
  if o.trends_at is null or o.trends_at <= p_at - interval '5 minutes'
     or (o.trends_at at time zone tz)::date <> d then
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
      select case when exists (select 1 from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes' and x.status = 'queued') then 'fetching'
                  when (select x.status from history.days x where x.plant = p_plant and x.day = d and x.kind = 'minutes'
                         order by x.created_at desc limit 1) = 'given_up' then 'lost' end as state) s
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
