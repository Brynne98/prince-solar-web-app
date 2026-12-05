-- SOLAR-794 (b): the server's verdicts, so the app no longer decides them.
-- plants.string_check: the string check (was the app's panelsVerdict): each string's alert and the
-- check's stage, with the limits (minDays, minKwh); api_string_health returns it.
-- api_inverter_history: each inverter's last temperature and the reading over its limit (temp),
-- the limits (hot, plants.inv_hot: AC 60 C, DC 75 C; were the app's EQ_HOT_AC/DC), each bucket's
-- output off (outOff: 0 Hz or under 50 V; was the app's outageRuns), and the plant's day from
-- day_start_epoch_tz (was +86400, SOLAR-794 item 11; a 25 h day keeps its first 24 h, the chart's 288 slots).
-- now_build: hasBattery in the answer (was the app's fallback on a live charge).
-- public.day_flows / api_day flows: a past day with no row, its flows from plants.day_flows_raw (was
-- the app's dayFlows, a second copy of the rule).
-- q_day_agg: the plant's day from day_start_epoch_tz (was +86400), so day_flows never reads the next day's
-- first hour on a 23 h day (a 25 h day keeps its first 24 h).
-- admin_snapshot_take: sending from plants.now lastTs, not a read of agg_minute per plant.
-- Going back: the functions as 0370 left them; drop the three new ones.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION plants.string_check(p jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-794: the string check (was the app's panelsVerdict), on api_string_health's figures as
  -- sent. Judged with 2+ strings, 7 days of history and 2 kWh today. An inverter with 2+ strings
  -- compares each string's share of it with usual, else its share of the plant. A string usually
  -- under 2% is not judged. Under 0.05 kWh today: made nothing; under two thirds of its usual share:
  -- low, except on a one-string inverter whose battery was full (it turns the panels down).
  -- Adds each string's alert (nothing, low or null), minDays, minKwh and check: none, single (one
  -- string), learning, dim (under minKwh today), alert, unchecked (no string judged: full
  -- batteries), ok. The app adds what it knows now: an inverter not reporting, and night.
  with lim as (select 7 as min_days, 2 as min_kwh,
                      coalesce((p->>'historyDays')::int, 0) as hist, coalesce((p->>'todayKwh')::numeric, 0) as today),
  st as (
    select i.ord, i.v as inv, s.ord as sord, s.v as str,
           jsonb_array_length(i.v->'strings') >= 2 as multi,
           coalesce((i.v->>'battFull')::boolean, false) as full
      from jsonb_array_elements(coalesce(p->'inverters', '[]')) with ordinality i(v, ord),
           jsonb_array_elements(coalesce(i.v->'strings', '[]')) with ordinality s(v, ord)
  ),
  j as (
    select st.*, (st.str->>'todayKwh')::numeric as kwh,
           (st.str->>case when st.multi then 'usualInvShare' else 'usualPlantShare' end)::numeric as usual,
           (st.str->>case when st.multi then 'todayInvShare' else 'todayPlantShare' end)::numeric as tod,
           not st.multi and st.full as skip,
           (select count(*) from st) > 1 and l.hist >= l.min_days and l.today >= l.min_kwh as judged
      from st, lim l
  ),
  v as (
    select j.*, case when not j.judged or j.usual is null or j.usual < 0.02 then null
                     when j.kwh < 0.05 then 'nothing'
                     when not j.skip and j.tod is not null and j.tod / j.usual < 2.0 / 3 then 'low' end as alert,
           j.judged and j.usual >= 0.02 and not j.skip as compared
      from j
  )
  select p || jsonb_build_object(
    'minDays', l.min_days, 'minKwh', l.min_kwh,
    'check', (select case when count(*) = 0 then 'none' when count(*) = 1 then 'single'
                          when l.hist < l.min_days then 'learning'
                          when l.today < l.min_kwh then 'dim'
                          when count(v.alert) > 0 then 'alert'
                          when count(*) filter (where v.compared) = 0 and count(*) filter (where v.skip) > 0 then 'unchecked'
                          else 'ok' end from v),
    'inverters', coalesce((select jsonb_agg(x.inv || jsonb_build_object('strings', x.strings) order by x.ord)
        from (select v.ord, v.inv, jsonb_agg(v.str || jsonb_build_object('alert', v.alert) order by v.sord) as strings
                from v group by v.ord, v.inv) x), p->'inverters', '[]'))
    from lim l
$function$;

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
  hold as materialized (select h.sn, h.hold_s from private.hold_s((select id from pl), (select nw from t), 'live') h),
  days as (
    select g as k, public.day_start_epoch_tz(public.today_tz((select tz from z)) - g, (select tz from z)) as d0
      from generate_series(0, 14) g
  ),
  used as (
    select st.sn, st.no
      from public.strings st
     where st.plant_id = (select id from pl)
       and st.ts >= (select d0 from days where k = 14)
       and st.power_w >= 50
     group by st.sn, st.no
  ),
  s as (
    select d.k, x.sn, x.no, x.kwh
      from days d
      cross join lateral (
        -- a row holds until the next one, at most its inverter's usual upload gap (upload_hold):
        -- a logger uploading every 5 or 10 minutes leaves a row that often, so a row is not a minute (SOLAR-785)
        select y.sn, y.no, sum(greatest(y.power_w, 0) * y.held) / 3600000.0 as kwh
          from (select st.sn, st.no, st.power_w,
                       least(coalesce(lead(st.ts) over (partition by st.sn, st.no order by st.ts), d.d0 + (select len from w)) - st.ts,
                             coalesce((select h.hold_s from hold h where h.sn = st.sn), 360)) as held
                  from public.strings st
                 where st.plant_id = (select id from pl)
                   and st.ts >= d.d0 and st.ts < d.d0 + (select len from w)) y
         group by y.sn, y.no
      ) x
      join used u on u.sn = x.sn and u.no = x.no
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
             'todayKwh', round(coalesce(td.kwh, 0)::numeric, 2),
             'todayInvShare', round(td.inv_share::numeric, 4),
             'todayPlantShare', round(td.plant_share::numeric, 4),
             'usualInvShare', round(us.inv_share::numeric, 4),
             'usualPlantShare', round(us.plant_share::numeric, 4)) order by u.no) as strings
      from used u
      left join shares td on td.k = 0 and td.sn = u.sn and td.no = u.no
      left join usual us on us.sn = u.sn and us.no = u.no
     group by u.sn
  )
  -- the check itself: plants.string_check (SOLAR-794)
  select plants.string_check(jsonb_build_object(
    'historyDays', (select n from hist),
    'todayKwh', round(coalesce((select max(plant_kwh) from shares where k = 0), 0)::numeric, 2),
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', i.sn,
        'battFull', coalesce(b.full, false),
        'lastTs', l.ts,
        'strings', i.strings) order by i.sn)
      from inv i left join batt b on b.sn = i.sn left join last l on l.sn = i.sn), '[]'::jsonb)))
$function$;

CREATE OR REPLACE FUNCTION plants.inv_hot()
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-794: an inverter is hot above these (C, the limits pvbiz alerts on): AC side, DC side.
  -- The app's Temperature chart, Inverters card and problem cards read them from api_inverter_history
  select '{"ac": 60, "dc": 75}'::jsonb
$function$;

CREATE OR REPLACE FUNCTION public.api_inverter_history(p_date date DEFAULT NULL::date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  pz as (select public.plant_tz((select id from pl)) as tz),
  d as (select coalesce(p_date, public.today_tz((select tz from pz))) as day),
  -- the plant's day: 23 h at a clock change; a 25 h day keeps its first 24, the chart's 288 slots (SOLAR-794)
  lo as (select public.day_start_epoch_tz((select day from d), (select tz from pz)) as t0,
                least(public.day_start_epoch_tz((select day from d) + 1, (select tz from pz)),
                      public.day_start_epoch_tz((select day from d), (select tz from pz)) + 86400) as t1),
  raw as (
    select t.sn, ((t.ts - (select t0 from lo)) / 300)::int as bkt, t.ts, t.ac_c, t.dc_c, t.vac_v, t.fac_hz, t.grid_fac_hz
      from public.inverter_history t, lo
     where t.plant_id = (select id from pl) and t.ts >= lo.t0 and t.ts < lo.t1
  ),
  fromraw as (
    select sn, bkt, count(*)::int as n, count(dc_c)::int as dcn,
           max(ac_c) as ac, max(dc_c) as dc, min(dc_c) as dcmin,
           min(vac_v) as vmin, max(vac_v) as vmax,
           (array_agg(vac_v order by ts desc) filter (where vac_v is not null))[1] as v,
           min(fac_hz) as fmin, max(fac_hz) as fmax,
           min(grid_fac_hz) as gmin, max(grid_fac_hz) as gmax
      from raw group by sn, bkt
  ),
  b as (
    select * from fromraw
    union all
    select f.sn, ((f.ts - (select t0 from lo)) / 300)::int, f.n::int, case when f.dc_max is null then 0 else f.n::int end,
           f.ac_max, f.dc_max, f.dc_min, f.vac_min, f.vac_max, f.vac_last,
           f.fac_min, f.fac_max, f.gfac_min, f.gfac_max
      from public.inverter_history_5m f, lo
     where f.plant_id = (select id from pl) and f.ts >= lo.t0 and f.ts < lo.t1
       and not exists (select 1 from fromraw r
                        where r.sn = f.sn and r.bkt = ((f.ts - lo.t0) / 300)::int)
  ),
  sns as (
    select r.sn, coalesce(nullif(m.alias, ''), r.sn) as alias,
           -- a DC sensor that never moves is absent (the parents' read 25 C flat)
           (select sum(x.dcn) > 1 and min(x.dcmin) = max(x.dc) from b x where x.sn = r.sn) as dc_flat
      from (select distinct sn from b) r left join plants.meta_info m on m.sn = r.sn
  ),
  hot as (select plants.inv_hot() as h),
  -- each inverter's last temperature of the day, and whether it is hot (SOLAR-794: was the app's)
  nowt as (
    select distinct on (x.sn) x.sn, x.bkt, x.ac, case when not coalesce(s.dc_flat, false) then x.dc end as dc
      from b x join sns s on s.sn = x.sn where x.ac is not null order by x.sn, x.bkt desc
  )
  select jsonb_build_object(
    'date', (select day from d)::text,
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', s.sn, 'alias', s.alias,
        'dcFlat', s.dc_flat,
        'last', (select public._hm(max(bkt)) from b x where x.sn = s.sn),
        -- hot: the limits; temp.hot: the reading over its limit (AC first), else null
        'hot', (select h from hot),
        'temp', (select jsonb_build_object('ac', n.ac, 'dc', n.dc, 'at', n.bkt * 5,
                          'hot', case when n.ac > (h.h->>'ac')::float8 then n.ac when n.dc > (h.h->>'dc')::float8 then n.dc end)
                   from nowt n, hot h where n.sn = s.sn),
        -- the inverter's output off (an off-grid plant's): 0 Hz or its terminal under 50 V in the bucket
        'points', (select jsonb_agg(jsonb_build_object('time', public._hm(g.i),
                     'ac', x.ac, 'dc', x.dc, 'vmin', x.vmin, 'vmax', x.vmax, 'v', x.v,
                     'fmin', x.fmin, 'fmax', x.fmax, 'gmin', x.gmin, 'gmax', x.gmax,
                     'outOff', x.fmin < 10 or x.vmin < 50) order by g.i)
                     from generate_series(0, 287) g(i) left join b x on x.sn = s.sn and x.bkt = g.i)
      ) order by s.alias) from sns s), '[]'::jsonb))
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
  n_inv int := 0; n_late int := 0; n_off int := 0;
  st text; rh int; age bigint; holds jsonb;
  status text; reason text; login text;
  words text[]; n_links int; all_gone boolean; last_try timestamptz;
  g_ts bigint; g_on boolean; g_now text; kind text; uses boolean; ask boolean := false; since bigint;
  batt jsonb; to_empty int; to_full int; fresh bigint;
  live jsonb; l_ts bigint; l_w double precision; l_soc double precision; l_sign int;
  g_lo bigint; g3_lo bigint; offs bigint[];
  t record; ic record; today jsonb; kept jsonb; cut bigint; newday boolean; again boolean;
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
                select extract(epoch from (private.device_ts(r.device_time) at time zone tz))::bigint as dev,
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
                           and private.device_ts(r.device_time) is not null   -- an impossible time is no upload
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
    -- the inverter's hold (the one rule, as stored: private.hold_s) and the poll's minute: an upload
    -- seen longer ago than that is late; past 15 minutes, or 3 minutes more than that if its hold is
    -- longer (a slow logger is late before it is offline), not reporting
    if holds is null then
      holds := coalesce((select jsonb_object_agg(h.sn, h.hold_s) from private.hold_s(p_plant, now_s, 'live') h), '{}');
    end if;
    rh := coalesce((holds->>inv.sn)::int, 360) + 60;
    -- one device time across the whole half hour: that upload is older than the window
    if inv.k = 1 and inv.first <= now_s - 1740 then inv.seen := null; end if;
    age := now_s - inv.seen;
    -- an upload already over 15 min old by its own clock when first seen is old news (R1)
    st := case when inv.seen is null or age > greatest(900, rh + 180) or inv.seen - inv.dev > 900 then 'not_reporting'
               when age > rh then 'late' else 'on_time' end;
    if st = 'not_reporting' then n_off := n_off + 1; elsif st = 'late' then n_late := n_late + 1; end if;
    if st = 'on_time' then due := least(due, inv.seen + rh + 1);
    elsif st = 'late' then due := least(due, inv.seen + greatest(900, rh + 180) + 1); end if;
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
  select g1.ts as g1_ts, g1.present as g1_on, g1.until as g1_until, g3.on_ts, g3.last_ts, g3.off_all,
         (select count(*) from g where g.ts > g3.on_ts and not g.present) as off_after,
         array(select g.ts from g where not g.present order by g.ts) as offs
    into m
    from g3 left join lateral (
      -- G1: the newest minute of the one grid rule whose evidence still holds (grid_minutes' until)
      select g.ts, g.present, g.until from g where g.ts >= now_s - 1200 and g.until >= now_s
       order by g.ts desc limit 1) g1 on true;
  g_ts := m.g1_ts; g_on := m.g1_on; offs := m.offs;
  g_now := case when g_ts is null then 'unknown' when g_on then 'on' else 'off' end;
  if g_ts is not null then due := least(due, m.g1_until + 1); end if;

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
  -- summed each time, as a minute can still change there. What sums the whole day again: a new day
  -- (or the same one in another time zone), another battery sign decision, or minutes that changed behind them (p_full: plants.now_banked,
  -- a refill's end).
  newday := o.answer->>'day' is distinct from d::text or (o.answer->>'dayStart')::bigint is distinct from lo;
  cut := greatest(lo, (now_s / 60) * 60 - 600);
  again := p_full or newday or o.sums->>'sign' is distinct from sgn or coalesce((o.sums->>'upto')::bigint > cut, true);
  kept := case when not again then o.sums end;
  select to_jsonb(s) || jsonb_build_object('day', d, 'upto', cut, 'sign', sgn) into n.sums
    from plants.minute_sums(p_plant, coalesce((kept->>'upto')::bigint, lo), cut, kept) s;
  select s.k, coalesce(s.pv, 0) / 60000 as pv, coalesce(s.load, 0) / 60000 as load, coalesce(s.imp, 0) / 60000 as imp,
         coalesce(s.exp, 0) / 60000 as exp, coalesce(s.chg, 0) / 60000 as chg, coalesce(s.dischg, 0) / 60000 as dischg
    into t from plants.minute_sums(p_plant, cut, nxt, n.sums) s;
  -- SOLAR-789: battery in and out today are the inverters' own day counters, summed per inverter as
  -- the finished days are; the minutes' plant sum nets two inverters charging and discharging at once
  select * into ic from plants.inverter_counters(p_plant, lo);
  if t.k > 0 and ic.chg is not null then t.chg := ic.chg; t.dischg := ic.dischg; end if;
  -- D4: every 5 min, and at once on a new day, whoever builds it, so no minute shows today's figures
  -- with yesterday's trends; a reader's save leaves the 5-minute ones to the job (p_trends)
  tick := newday or o.trends_at is null or (p_trends and extract(epoch from o.trends_at) < slot);
  -- SOLAR-715: today's flows from the day's 5-minute readings, with the trends and whenever the sums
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
    -- SOLAR-794: whether the page shows a battery (was the app's): the owner's or detection's
    -- setting; not decided, once a charge reads (a home with none read as a dead battery at 0 W,
    -- SOLAR-348); null before any saved minute (the box stays, SOLAR-623)
    'hasBattery', case when c.has_battery is not null then c.has_battery
                       when last_ts is null then null
                       else coalesce((coalesce(live, o.answer->'live')->>'soc')::float8 > 0, false) end,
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

CREATE OR REPLACE FUNCTION public.day_flows(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  id bigint := public.my_plant(p_plant);
  f double precision[];
begin
  -- SOLAR-794: a past day with no day row (before the plant's history): its seven flows from its
  -- 5-minute readings, the one rule (plants.day_flows_raw; was the app's dayFlows). Only for the
  -- caller's own plants (public.my_plant); null for today or a day with no readings. plpgsql, so
  -- the day is read once
  if id is null or p_day >= (now() at time zone plants.tz(id))::date then return null; end if;
  f := plants.day_flows_raw(id, p_day);
  if f is null then return null; end if;
  return jsonb_build_object('pvHome', round(f[1]::numeric, 4), 'pvBatt', round(f[2]::numeric, 4), 'pvGrid', round(f[3]::numeric, 4),
           'battHome', round(f[4]::numeric, 4), 'battGrid', round(f[5]::numeric, 4),
           'gridHome', round(f[6]::numeric, 4), 'gridBatt', round(f[7]::numeric, 4));
end $function$;

CREATE OR REPLACE FUNCTION public.api_day(p_date date DEFAULT NULL::date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- The day graph (SOLAR-717): everything one day's screens show, today's when no date. One read
  -- of the day (q_day_agg): the 5-minute slots and each slot's top minute, so a peak is the day's
  -- top minute, the earliest of equals. One array per series, one value a slot from 00:00 (null:
  -- nothing read); today's end at its newest slot. batt: + the house is using it. est: the slots
  -- only the brand's cloud filled. figures: a past day's row (public.day_row); none for today.
  -- flows: a past day with no row, its flows from its readings (public.day_flows, SOLAR-794).
  with pl as (select public.my_plant(p_plant) as id),
  pz as (select public.plant_tz((select id from pl)) as tz),
  d as (select coalesce(p_date, public.today_tz((select tz from pz))) as day),
  a as materialized (
    select split_part(q.hm, ':', 1)::int * 12 + split_part(q.hm, ':', 2)::int / 5 as k, q.*
      from public.q_day_agg((select id from pl), (select day from d), null, true) q
  ),
  n as (select count(*) as c,
               case when (select day from d) = public.today_tz((select tz from pz)) then coalesce(max(k), 0) else 287 end as lb
          from a),
  s as (select g.i, a.* from n, generate_series(0, n.lb) as g(i) left join a on a.k = g.i),
  pk as (
    select 'pv' as key, (select jsonb_build_array(round(pv_max), pv_max_ts) from a where pv_max is not null order by pv_max desc, pv_max_ts limit 1) as v
    union all
    select 'load', (select jsonb_build_array(round(load_max), load_max_ts) from a where load_max is not null order by load_max desc, load_max_ts limit 1)
    union all
    select 'grid', (select jsonb_build_array(round(grid_max), grid_max_ts) from a where grid_max is not null order by grid_max desc, grid_max_ts limit 1)
  )
  , fr as materialized (select public.day_row((select id from pl), (select day from d)) as f)
  select jsonb_build_object('date', (select day from d)::text, 'figures', (select f from fr))
         || case when (select f from fr) is null and (select c from n) > 0 and (select day from d) < public.today_tz((select tz from pz))
                 then jsonb_strip_nulls(jsonb_build_object('flows', public.day_flows((select id from pl), (select day from d))))
                 else '{}' end
         || case when (select c from n) = 0 then jsonb_build_object('approx', true)
            else jsonb_build_object(
              'peak', (select coalesce(jsonb_object_agg(pk.key, jsonb_build_object('w', pk.v -> 0,
                         'time', to_char(public.local_ts_tz((pk.v ->> 1)::bigint, (select tz from pz)), 'HH24:MI'))), '{}'::jsonb)
                         from pk where pk.v is not null))
              || (select jsonb_build_object(
                   'pv', jsonb_agg(case when s.row_n is not null then coalesce(s.pv_w, 0) end order by s.i),
                   'load', jsonb_agg(case when s.row_n is not null then coalesce(s.load_w, 0) end order by s.i),
                   'batt', jsonb_agg(case when s.row_n is not null then -coalesce(s.batt_w, 0) end order by s.i),
                   'grid', jsonb_agg(case when s.row_n is not null then coalesce(s.grid_w, 0) end order by s.i),
                   'soc', jsonb_agg(case when s.row_n is not null then s.soc end order by s.i),
                   'est', coalesce(jsonb_agg(s.i order by s.i) filter (where s.feed_n > 0 and s.feed_n >= s.row_n), '[]'::jsonb))
                 from s)
            end
$function$;

CREATE OR REPLACE FUNCTION private.admin_snapshot_take()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  prev jsonb := (select s.data->'cron' from private.admin_snapshot s order by s.at desc limit 1);
  today timestamptz := (now() at time zone plants.market_tz())::date::timestamp at time zone plants.market_tz();
  d jsonb;
  quiet jsonb;
  n_plants int;
  n_sending int;
  hour bigint := extract(epoch from now() - interval '60 minutes')::bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy changes nothing (0339)
  -- none for 60 minutes is not sending (as email_sweep, SOLAR-772); the newest reading as the plant's
  -- answer has it (plants.now lastTs, SOLAR-794), not a read of the minutes per plant
  with live as (
    select * from private.admin_live_plants()
  ), last as (
    select l.*, (select (n.answer->>'lastTs')::bigint from plants.now n where n.plant = l.plant) as ts from live l
  ), old as (
    -- one chosen in the last hour is still being set up
    select * from last where ts <= hour or (ts is null and chosen_at <= now() - interval '60 minutes')
  )
  select (select count(distinct up.plant_id) from plants.user_plants up
           where up.share_gone_at is null and not exists (select 1 from private.test_users t where t.user_id = up.user_id)),
         (select count(*) from last where ts > hour),
         jsonb_build_object('n', (select count(*) from old), 'rows',
           (select coalesce(jsonb_agg(jsonb_build_object('user', o.user_id, 'plant', p.vendor_id, 'since', to_timestamp(o.ts),
                     'name', (select up.plant_name from plants.user_plants up where up.plant_id = o.plant and up.user_id = o.user_id))
                     order by o.ts desc nulls first), '[]')
              from (select * from old order by ts desc nulls first limit 20) o join plants.plant_info p on p.id = o.plant))
    into n_plants, n_sending, quiet;

  d := jsonb_build_object(
    'plants', jsonb_build_object('n', n_plants, 'sending', n_sending),
    'quiet', quiet,
    -- accounts made in the last 30 days, and how far each got
    'funnel', (select jsonb_build_object(
                 'signed_up', count(*),
                 'linked', count(*) filter (where x.linked),
                 'on_plan', count(*) filter (where x.state in ('active', 'past_due')),
                 'paid', count(*) filter (where x.paid))
                 from (select st.state,
                              exists (select 1 from plants.user_plants up where up.user_id = u.id)
                              or exists (select 1 from billing.seats se where se.account = a.id) as linked,
                              exists (select 1 from billing.invoices i join billing.payment_attempts pa on pa.invoice = i.id
                                       where i.account = a.id and i.kind <> 'card_check' and pa.status = 'success' and pa.amount_minor > 0) as paid
                         from auth.users u left join billing.accounts a on a.user_id = u.id
                         left join lateral billing.account_status(a.id, now()) st on a.id is not null
                        where u.created_at > now() - interval '30 days'
                          and not exists (select 1 from private.test_users t where t.user_id = u.id)) x),
    'messages', (select jsonb_build_object(
                   'email', count(*) filter (where o.channel = 'email'), 'push', count(*) filter (where o.channel = 'push'),
                   'bounced', (select count(*) from private.mail_blocked b where b.reason = 'bounced' and b.last_at >= today
                                 and not exists (select 1 from private.test_users t join auth.users u on u.id = t.user_id where lower(u.email) = b.email)))
                   from msg.outbox o where o.status = 'sent' and o.done_at >= today
                    and not exists (select 1 from private.test_users t where t.user_id = o.user_id)),
    'connections', (select sum(b.numbackends) from pg_catalog.pg_stat_database b),
    'connections_max', current_setting('max_connections')::int,
    -- the biggest data: a parted table's days together
    'tables', (select jsonb_agg(jsonb_build_object('name', x.name, 'bytes', x.bytes) order by x.bytes desc)
                 from (select n.nspname || '.' || c.relname as name, sum(pg_catalog.pg_total_relation_size(p.relid))::bigint as bytes
                         from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
                        cross join lateral pg_catalog.pg_partition_tree(c.oid) p
                        where c.relkind = 'p' and not c.relispartition and n.nspname in ('public', 'private', 'plants', 'billing', 'history', 'msg')
                        group by 1
                       union all
                       select n.nspname || '.' || c.relname, pg_catalog.pg_total_relation_size(c.oid)
                         from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
                        where c.relkind = 'r' and not c.relispartition
                          and n.nspname in ('public', 'private', 'plants', 'billing', 'history', 'msg', 'auth', 'cron', 'net')
                       order by 2 desc limit 8) x),
    -- errors of the last 24 hours, not their words (they may hold an email); 'first' is the first in the 8 days they are kept
    'errors', (select coalesce(jsonb_agg(jsonb_build_object('fn', e.fn, 'kind', e.kind, 'n', e.n, 'first', e.first, 'last', e.last) order by e.last desc), '[]')
                 from (select e.fn, e.kind, sum(e.n) filter (where e.at > now() - interval '24 hours') as n, min(e.at) as first, max(e.at) as last
                         from private.error_notes e where e.at > now() - interval '8 days'
                        group by e.fn, e.kind having max(e.at) > now() - interval '24 hours'
                        order by max(e.at) desc limit 20) e),
    'cron', private.admin_jobs(prev));

  insert into private.admin_snapshot (at, db_bytes, data) values (now(), pg_catalog.pg_database_size(current_database()), d)
  on conflict (at) do nothing;
  delete from private.admin_snapshot s
   where s.at < now() - interval '8 days'
      or (s.at < now() - interval '1 hour'
          and exists (select 1 from private.admin_snapshot e where e.at < s.at and e.at >= date_trunc('day', s.at, 'UTC')));
end $function$;

CREATE OR REPLACE FUNCTION public.q_day_agg(p_plant bigint, p_day date, p_source text DEFAULT NULL::text, p_peaks boolean DEFAULT false)
 RETURNS TABLE(hm text, pv_w numeric, load_w numeric, batt_w numeric, grid_w numeric, soc numeric, feed_n bigint, row_n bigint, pv_max real, pv_max_ts bigint, load_max real, load_max_ts bigint, grid_max real, grid_max_ts bigint)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- a day's 5-minute slots: the minutes' averages, a 5-minute row where its minutes are gone.
  -- p_peaks: *_max, *_max_ts, the slot's top minute and when (the earliest of equals); a 5-minute
  -- row's own top at its start. The day's peaks come from these (api_day, SOLAR-717); the flows
  -- don't ask, and don't pay for them.
  with pz as (select public.plant_tz(p_plant) as tz),
  -- the plant's day: 23 h at a clock change; a 25 h day keeps its first 24, the day graph's 288 slots (SOLAR-794)
  b as (select x.lo, least(public.day_start_epoch_tz(p_day + 1, (select tz from pz)), x.lo + 86400) as hi
          from (select public.day_start_epoch_tz(p_day, (select tz from pz)) as lo) x),
  m as (
    select (a.ts - b.lo) / 300 as k,
           min(a.ts) as t,
           round(avg(a.pv_w)::numeric)   as pv_w,
           round(avg(a.load_w)::numeric) as load_w,
           round(avg(a.batt_w)::numeric) as batt_w,
           round(avg(a.grid_w)::numeric) as grid_w,
           round(avg(a.soc)::numeric)    as soc,
           sum(case when coalesce(a.source, 'poller') <> 'poller' then 1 else 0 end) as feed_n,
           count(*) as row_n,
           max(a.pv_w) filter (where p_peaks)::real as pv_max,
           (array_agg(a.ts order by a.pv_w desc nulls last, a.ts) filter (where p_peaks))[1] as pv_max_ts,
           max(a.load_w) filter (where p_peaks)::real as load_max,
           (array_agg(a.ts order by a.load_w desc nulls last, a.ts) filter (where p_peaks))[1] as load_max_ts,
           max(a.grid_w) filter (where p_peaks)::real as grid_max,
           (array_agg(a.ts order by a.grid_w desc nulls last, a.ts) filter (where p_peaks))[1] as grid_max_ts
      from public.agg_minute a, b
     where a.plant_id = p_plant
       and a.ts >= b.lo and a.ts < b.hi
       and (p_source is null or a.source = p_source)
     group by (a.ts - b.lo) / 300
  ),
  f as (
    select (f.ts - b.lo) / 300 as k, f.ts as t,
           round(f.pv_w_avg::numeric), round(f.load_w_avg::numeric), round(f.batt_w_avg::numeric),
           round(f.grid_w_avg::numeric), round(f.soc_avg::numeric),
           (f.n - f.n_poller)::bigint, f.n::bigint,
           case when p_peaks then f.pv_w_max end, f.ts, case when p_peaks then f.load_w_max end, f.ts,
           case when p_peaks then f.grid_w_max end, f.ts
      from public.agg_5m f, b
     where f.plant_id = p_plant
       and f.ts >= b.lo and f.ts < b.hi
       and p_source is null          -- a 5-minute row mixes sources; every caller passes null
       and not exists (select 1 from m where m.k = (f.ts - b.lo) / 300)
  )
  select to_char(public.local_ts_tz(x.t, (select tz from pz)), 'HH24:MI'),
         x.pv_w, x.load_w, x.batt_w, x.grid_w, x.soc, x.feed_n, x.row_n,
         x.pv_max, case when x.pv_max is not null then x.pv_max_ts end,
         x.load_max, case when x.load_max is not null then x.load_max_ts end,
         x.grid_max, case when x.grid_max is not null then x.grid_max_ts end
    from (select * from m union all select * from f) x
   order by x.t
$function$;

revoke all on function plants.string_check(jsonb) from public, anon, authenticated;
revoke all on function plants.inv_hot() from public, anon, authenticated;
revoke all on function public.day_flows(bigint, date) from public, anon;
grant execute on function public.day_flows(bigint, date) to authenticated, service_role;

commit;
