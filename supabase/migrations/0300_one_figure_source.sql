-- SOLAR-715 step (b): one server function for every energy figure a plant shows.
--   plants.period_figures  the one sum of a plant's days (plants.day_energy)
--   plants.now_base        the finished days' part of a plant's figures, once a day (plants.now.base),
--                          built again when plants.base_version changes
--   plants.now_figures     every figure: today, week, month, year, lifetime, the 30 days, the trends
--                          (D4, folded in from plants.now_trends); answer.figures
--   plants.now_build       calls it; the 5-minute work (trends, today's flows) at the plant's own
--                          second of the 5 minutes, so plants no longer all fall on the same tick
--   plants.now_save        builds yesterday's day row at midnight when the day job has not yet
--   public.day_row         a past day's figures for the day on screen (api_history.figures)
--   public.period_figures, public.plant_days, public.day_rows_ready  what the report emails read
-- The old readers (api_energy, api_trends_daily, span_figures, now_trends) stay until step (c).
begin;
set local lock_timeout = '5s';

alter table plants.now add column base jsonb;   -- plants.now_base for the answer's day
create index day_energy_built on plants.day_energy (plant_id, built_at);

CREATE OR REPLACE FUNCTION plants.period_figures(p_plant bigint, p_from date, p_to date, OUT pv double precision, OUT load double precision, OUT imp double precision, OUT exp double precision, OUT chg double precision, OUT dischg double precision, OUT f double precision[], OUT n integer, OUT data integer)
 RETURNS record
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-715: the one sum of a plant's days (plants.day_energy), from p_from to p_to. f: the seven
  -- flows (pv_home, pv_batt, pv_grid, batt_home, batt_grid, grid_home, grid_batt); n: days with
  -- figures; data: days with any solar or home use (a day of zeros is the brand's filler)
  select coalesce(sum(e.pv), 0), coalesce(sum(e.load), 0), coalesce(sum(e.imp), 0), coalesce(sum(e.exp), 0),
         coalesce(sum(e.chg), 0), coalesce(sum(e.dischg), 0),
         array[coalesce(sum(e.pv_home), 0), coalesce(sum(e.pv_batt), 0), coalesce(sum(e.pv_grid), 0),
               coalesce(sum(e.batt_home), 0), coalesce(sum(e.batt_grid), 0), coalesce(sum(e.grid_home), 0),
               coalesce(sum(e.grid_batt), 0)]::double precision[],
         (count(*) filter (where e.pv is not null))::int,
         (count(*) filter (where coalesce(e.load, 0) > 0 or coalesce(e.pv, 0) > 0))::int
    from plants.day_energy e
   where e.plant_id = p_plant and e.day between p_from and p_to
$function$
;

CREATE OR REPLACE FUNCTION plants.base_version(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what plants.now_base was built from (SOLAR-715): the day rows (the sum of their build times,
  -- so a row rebuilt with an older stamp than the newest still counts; count) and the brand's
  -- month rows (newest sync, count). Any change builds the base again.
  select jsonb_build_array(
    (select sum(extract(epoch from e.built_at)) from plants.day_energy e where e.plant_id = p_plant),
    (select count(*) from plants.day_energy e where e.plant_id = p_plant),
    (select max(pe.synced_at) from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month'),
    (select count(*) from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month'))
$function$
;

CREATE OR REPLACE FUNCTION plants.now_base(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: what a plant's figures need from the days before p_day, worked out once a day and
-- again when its rows change (v: plants.base_version). plants.now_figures adds today.
--   tot   week, month, year, lifetime: the 6 totals and 7 flows of the finished days. Each month
--         before this one counts its day rows when every day has figures, else the brand's month
--         row when there is one, else the day rows it has. This month counts its day rows.
--   mrow  this month's brand row when no day of this month before today has figures (a fresh
--         link): the month then shows the larger of it and today, as before
--   tr    each trend's finished days: this period's before today (cur), and the period before's
--         up to the matching day (prev, with ok: every one of them has figures)
--   days  the 29 days before p_day: date, 6 totals, 7 flows, measured
declare
  d date := p_day;
  m0 date := date_trunc('month', p_day)::date;
  since date;
  k text; cs date; pa date; ps date; mon date;
  wk double precision[]; mo double precision[]; yr double precision[]; lf double precision[];
  x double precision[]; mrow double precision[];
  fm record; b record; c record; p record;
  tr jsonb := '{}'::jsonb;
begin
  select array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f into wk
    from plants.period_figures(p_plant, date_trunc('week', d)::date, d - 1) f;
  select * into c from plants.period_figures(p_plant, m0, d - 1);
  mo := array[c.pv, c.load, c.imp, c.exp, c.chg, c.dischg] || c.f;
  if c.n = 0 then
    select array[pe.pv_kwh, coalesce(pe.load_kwh, 0), coalesce(pe.imp_kwh, 0), coalesce(pe.exp_kwh, 0),
                 coalesce(pe.chg_kwh, 0), coalesce(pe.dischg_kwh, 0)] into mrow
      from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period = m0 and pe.pv_kwh is not null;
  end if;
  lf := mo; yr := mo;
  for mon in
    select date_trunc('month', e.day)::date from plants.day_energy e where e.plant_id = p_plant and e.day < m0
    union
    select pe.period from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period < m0 and pe.pv_kwh is not null
  loop
    select * into fm from plants.period_figures(p_plant, mon, (mon + interval '1 month')::date - 1);
    select * into b from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period = mon and pe.pv_kwh is not null;
    if fm.n < extract(day from (mon + interval '1 month' - interval '1 day'))::int and b.period is not null then
      x := array[b.pv_kwh, coalesce(b.load_kwh, 0), coalesce(b.imp_kwh, 0), coalesce(b.exp_kwh, 0),
                 coalesce(b.chg_kwh, 0), coalesce(b.dischg_kwh, 0), 0, 0, 0, 0, 0, 0, 0];
    else
      x := array[fm.pv, fm.load, fm.imp, fm.exp, fm.chg, fm.dischg] || fm.f;
    end if;
    if x[1] > 0 then since := least(since, mon); end if;
    lf := array(select a + y from unnest(lf, x) u(a, y));
    if mon >= date_trunc('year', d)::date then yr := array(select a + y from unnest(yr, x) u(a, y)); end if;
  end loop;
  since := least(since, (select min(e.day) from plants.day_energy e where e.plant_id = p_plant and e.day >= m0 and e.day < d and e.pv > 0));

  -- D4's finished days: this period's before today, and the period before's up to the matching day
  foreach k in array array['today', 'week', 'month', 'year'] loop
    cs := case k when 'today' then d when 'week' then date_trunc('week', d)::date
                 when 'month' then date_trunc('month', d)::date else date_trunc('year', d)::date end;
    pa := case k when 'today' then d - 1 when 'week' then d - 7
                 when 'month' then case when extract(day from (d - interval '1 month'))::int = extract(day from d)::int
                                        then (d - interval '1 month')::date end
                 else case when extract(day from (d - interval '1 year'))::int = extract(day from d)::int
                           then (d - interval '1 year')::date end end;
    ps := case k when 'today' then d - 1 when 'week' then cs - 7
                 when 'month' then (cs - interval '1 month')::date else (cs - interval '1 year')::date end;
    if pa is null then tr := tr || jsonb_build_object(k, jsonb_build_object('pa', null)); continue; end if;
    select * into c from plants.period_figures(p_plant, cs, d - 1);
    select * into p from plants.period_figures(p_plant, ps, pa - 1);
    tr := tr || jsonb_build_object(k, jsonb_build_object('pa', pa, 'ok', p.n >= pa - ps,
            'cur', jsonb_build_array(c.pv, c.load, c.imp), 'prev', jsonb_build_array(p.pv, p.load, p.imp)));
  end loop;

  return jsonb_build_object('day', d, 'v', plants.base_version(p_plant), 'since', since, 'mrow', to_jsonb(mrow),
    'tot', jsonb_build_object('week', to_jsonb(wk), 'month', to_jsonb(mo), 'year', to_jsonb(yr), 'lifetime', to_jsonb(lf)),
    'tr', tr,
    'days', coalesce((select jsonb_agg(jsonb_build_array(e.day,
              round(e.pv::numeric, 4), round(e.load::numeric, 4), round(e.imp::numeric, 4), round(e.exp::numeric, 4),
              round(e.chg::numeric, 4), round(e.dischg::numeric, 4),
              round(e.pv_home::numeric, 4), round(e.pv_batt::numeric, 4), round(e.pv_grid::numeric, 4),
              round(e.batt_home::numeric, 4), round(e.batt_grid::numeric, 4), round(e.grid_home::numeric, 4),
              round(e.grid_batt::numeric, 4), e.measured::int) order by e.day)
                        from plants.day_energy e
                       where e.plant_id = p_plant and e.day between d - 29 and d - 1 and e.pv is not null), '[]'::jsonb));
end $function$
;

CREATE OR REPLACE FUNCTION plants.now_figures(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_base jsonb DEFAULT NULL::jsonb, p_today jsonb DEFAULT NULL::jsonb, p_trends jsonb DEFAULT NULL::jsonb, p_raw double precision[] DEFAULT NULL::double precision[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: every energy figure a plant shows, from one place. The finished days come from
-- plants.now_base (p_base; worked out here when none is given for the day), today from
-- plants.now_build's minute sums (p_today: answer.today; read from plants.now when no base is
-- given either; p_raw: today's pv, load, imp unrounded, for the trends, as the matching slice is).
-- Saved and independence: plants.day_ratios only.
--   today, week, month, year, lifetime  pv, load, imp, exp, chg, dischg, flows, saved, independence
--   days    the last 30 days, today last: [date, 6 totals, 7 flows, measured]
--   trends  D4: so far this period against the same slice of the one before, up to the same plant
--           minute (p_trends: the ones worked out before, kept between 5-minute ticks). Shown only
--           when the matching day has 90% of its minutes up to now from every inverter, and the
--           finished days before it have figures; else none. kWh in place of % at 200% or more.
declare
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := (p_at at time zone tz)::date;
  lo bigint := public.day_start_epoch_tz(d, tz);
  rate double precision := (select c.tariff_import from public.plant_config c where c.plant_id = p_plant);
  b jsonb := p_base;
  t jsonb := p_today;
  td double precision[];
  x double precision[];
  k text; e jsonb; pa date; a_lo bigint; a_cut bigint; w int; ok boolean;
  mat record; r record;
  cur double precision[]; prv double precision[];
  trs jsonb := '{}'::jsonb;
  out jsonb;
begin
  if b is null and t is null then
    t := (select n.answer->'today' from plants.now n where n.plant = p_plant and n.answer->>'day' = d::text);
  end if;
  if b is null or b->>'day' is distinct from d::text then b := plants.now_base(p_plant, d); end if;
  if jsonb_typeof(t) = 'object' then
    td := array[(t->>'pv')::float8, (t->>'load')::float8, (t->>'imp')::float8, (t->>'exp')::float8,
                (t->>'chg')::float8, (t->>'dischg')::float8,
                (t->'flows'->>'pvHome')::float8, (t->'flows'->>'pvBatt')::float8, (t->'flows'->>'pvGrid')::float8,
                (t->'flows'->>'battHome')::float8, (t->'flows'->>'battGrid')::float8,
                (t->'flows'->>'gridHome')::float8, (t->'flows'->>'gridBatt')::float8];
  else
    t := null;
  end if;

  -- D4
  if p_trends is not null then
    trs := p_trends;
  else
    foreach k in array array['today', 'week', 'month', 'year'] loop
      e := b->'tr'->k;
      -- no such day before (31 Oct has no 31 Sep): 'why' tells the card's (?) (SOLAR-713)
      if e->>'pa' is null then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'no-day')); continue; end if;
      pa := (e->>'pa')::date;
      a_lo := public.day_start_epoch_tz(pa, tz);
      -- never past the matching day's end (a day 23 h long at a clock change)
      a_cut := least(a_lo + (now_s - lo), public.day_start_epoch_tz(pa + 1, tz) - 1);
      w := ((a_cut - a_lo) / 60)::int + 1;
      -- coverage of the matching day: every known inverter's minutes plus the brand's refilled ones,
      -- from the minute rows or, where they are gone (kept 31 days), the five-minute rows (SOLAR-708);
      -- the finished days before it need figures too
      ok := (e->>'ok')::boolean;
      if ok then
        select coalesce(bool_and(c.n >= 0.9 * w), false) into ok from plants.slice_coverage(p_plant, a_lo, a_cut) c;
      end if;
      if not ok then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
      select * into mat from plants.slice_energy(p_plant, a_lo, a_cut);
      cur := array[(e->'cur'->>0)::float8 + coalesce(p_raw[1], td[1], 0), (e->'cur'->>1)::float8 + coalesce(p_raw[2], td[2], 0),
                   (e->'cur'->>2)::float8 + coalesce(p_raw[3], td[3], 0)];
      prv := array[(e->'prev'->>0)::float8 + mat.pv, (e->'prev'->>1)::float8 + mat.load, (e->'prev'->>2)::float8 + mat.imp];
      -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
      -- so at a clock change it is not the same clock time (SOLAR-713)
      trs := trs || jsonb_build_object(k, jsonb_build_object(
        'cut', a_cut,
        'pv', plants.now_change(cur[1], prv[1]),
        'load', plants.now_change(cur[2], prv[2]),
        'imp', plants.now_change(cur[3], prv[3]),
        'saved', case when rate > 0 then plants.now_change((plants.day_ratios(cur[2], cur[3], rate)).saved,
                                                           (plants.day_ratios(prv[2], prv[3], rate)).saved) end,
        -- Independence: the change in its % (never "pts")
        'independence', case when cur[2] > 0 and prv[2] > 0 then jsonb_build_object('as', 'pct', 'pct',
                          round(((plants.day_ratios(cur[2], cur[3], null)).independence
                               - (plants.day_ratios(prv[2], prv[3], null)).independence)::numeric, 1),
                          'prev', round((plants.day_ratios(prv[2], prv[3], null)).independence::numeric, 1)) end));
    end loop;
  end if;

  -- today as now_build has it; each period its finished days plus today. A month with no day rows
  -- yet (a fresh link) counts the larger of the brand's month row and today (mrow)
  out := jsonb_build_object('today', t, 'trends', trs, 'since', b->'since');
  foreach k in array array['week', 'month', 'year', 'lifetime'] loop
    x := array(select (b->'tot'->k->>(i - 1))::float8
                      + case when k <> 'week' and i <= 6 and b->'mrow' <> 'null'
                             then greatest((b->'mrow'->>(i - 1))::float8, coalesce(td[i], 0)) else coalesce(td[i], 0) end
                 from generate_series(1, 13) i);
    select * into r from plants.day_ratios(x[2], x[3], rate);
    out := out || jsonb_build_object(k, jsonb_build_object(
      'pv', round(x[1]::numeric, 4), 'load', round(x[2]::numeric, 4), 'imp', round(x[3]::numeric, 4),
      'exp', round(x[4]::numeric, 4), 'chg', round(x[5]::numeric, 4), 'dischg', round(x[6]::numeric, 4),
      'saved', round(r.saved::numeric, 4), 'independence', round(r.independence::numeric, 4),
      'flows', jsonb_build_object(
        'pvHome', round(x[7]::numeric, 4), 'pvBatt', round(x[8]::numeric, 4), 'pvGrid', round(x[9]::numeric, 4),
        'battHome', round(x[10]::numeric, 4), 'battGrid', round(x[11]::numeric, 4),
        'gridHome', round(x[12]::numeric, 4), 'gridBatt', round(x[13]::numeric, 4))));
  end loop;
  -- the 30 days' bars: the 29 before and today (0 before its first reading, as Power flow's Today)
  out := out || jsonb_build_object('days', (b->'days') || jsonb_build_array(
    jsonb_build_array(d) || coalesce((select jsonb_agg(round(coalesce(td[i], 0)::numeric, 4) order by i) from generate_series(1, 13) i), '[]'::jsonb)
    || jsonb_build_array((t is not null)::int)));
  return out;
end $function$
;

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
  -- the plant's own second of each 5 minutes for the trends and flows, so the plants' 5-minute
  -- work spreads over the 5 minutes (SOLAR-715)
  slot bigint := ((now_s - p_plant % 300) / 300) * 300 + p_plant % 300;
  tick boolean;
  fig jsonb;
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
  -- D4: every 5 min, and at once on a new day; a reader's save leaves them to the job (p_trends)
  -- a new day's trends at once, whoever builds it, so no minute shows today's figures with
  -- yesterday's trends
  tick := (o.trends_at is null or extract(epoch from o.trends_at) < slot or (o.trends_at at time zone tz)::date <> d)
          and (p_trends or o.trends_at is null or (o.trends_at at time zone tz)::date <> d);
  -- SOLAR-715: today's flows from the day's 5-minute readings, every 5 min as the trends (at once
  -- on a new day), brought down to today's totals at each build as a past day's are (day_split)
  if p_full or o.flows is null or o.flows->>'day' <> d::text or tick then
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
    'inverters', invs, 'late', n_late, 'notReporting', n_off, 'total', n_inv,
    'grid', jsonb_build_object('now', g_now, 'at', g_ts, 'kind', kind, 'uses', uses, 'since', since, 'askBack', ask),
    'battery', batt,
    'today', today,
    'trends', n.trends,
    'figures', fig - 'trends',
    'fetching', fetching, 'gaps', gaps);
  return n;
end $function$
;

CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; n plants.now; d date := (p_at at time zone plants.tz(p_plant))::date;
begin
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  -- SOLAR-715: the build that turns the day has yesterday's row to count, before the day job
  -- comes round (plants.day_energy_run builds it again as its last minutes land). Never waits on
  -- the day job: the plant's day-row lock, tried (the job takes it before it writes a row). The
  -- job runs at 2-27/5 and 32-57/5 past the hour for at most 40 s, so it never holds it at a
  -- plant's midnight in a zone on the hour or half hour
  if pg_try_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(p_plant::text))
     and not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = d - 1)
     and not exists (select 1 from private.history_delete_queue q where q.plant_id = p_plant)
     and exists (select 1 from public.agg_minute a where a.plant_id = p_plant
                    and a.ts >= public.day_start_epoch_tz(d - 1, plants.tz(p_plant))
                    and a.ts < public.day_start_epoch_tz(d, plants.tz(p_plant))) then
    insert into plants.day_energy select r.* from plants.day_figures(p_plant, d - 1) r on conflict (plant_id, day) do nothing;
  end if;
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
    flows = excluded.flows, base = excluded.base;
  return n.answer;
end $function$
;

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
      has_grid = excluded.has_grid, built_at = excluded.built_at;
    n := n + 1;
    exit when clock_timestamp() - t0 > interval '40 seconds';
  end loop;
  return jsonb_build_object('days', n, 'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $function$
;

CREATE OR REPLACE FUNCTION public.day_row(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a past day's figures for the day on screen, from its row alone (SOLAR-715): the totals (null:
  -- none), the seven flows, measured. Only for the caller's own plants (public.my_plant).
  select jsonb_build_object('pv', round(e.pv::numeric, 4), 'load', round(e.load::numeric, 4), 'imp', round(e.imp::numeric, 4),
           'exp', round(e.exp::numeric, 4), 'chg', round(e.chg::numeric, 4), 'dischg', round(e.dischg::numeric, 4),
           'flows', jsonb_build_object(
             'pvHome', round(e.pv_home::numeric, 4), 'pvBatt', round(e.pv_batt::numeric, 4), 'pvGrid', round(e.pv_grid::numeric, 4),
             'battHome', round(e.batt_home::numeric, 4), 'battGrid', round(e.batt_grid::numeric, 4),
             'gridHome', round(e.grid_home::numeric, 4), 'gridBatt', round(e.grid_batt::numeric, 4)),
           'measured', e.measured)
    from plants.day_energy e
   where e.plant_id = public.my_plant(p_plant) and e.day = p_day
     and p_day < (now() at time zone plants.tz(e.plant_id))::date
$function$
;

CREATE OR REPLACE FUNCTION public.period_figures(p_plant bigint, p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the report emails' span (SOLAR-715): the screens' sum of the days (plants.period_figures) and
  -- their one saved and independence formula (plants.day_ratios), at the plant's rate now.
  -- Independence 0 with no home use, as the emails print a number.
  select jsonb_build_object('made_kwh', f.pv, 'home_kwh', f.load, 'import_kwh', f.imp,
           'independence_pct', coalesce(r.independence, 0), 'saved_rand', r.saved)
    from plants.period_figures(p_plant, p_from, p_to) f
    cross join lateral plants.day_ratios(f.load, f.imp,
      (select c.tariff_import from public.plant_cfg(p_plant) c)) r
$function$
;

CREATE OR REPLACE FUNCTION public.plant_days(p_plant bigint, p_from date, p_to date)
 RETURNS TABLE(period date, pv_kwh double precision, load_kwh double precision, imp_kwh double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the report emails' days (SOLAR-715): the screens' day rows (plants.day_energy), those with figures
  select e.day, e.pv, e.load, e.imp from plants.day_energy e
   where e.plant_id = p_plant and e.day between p_from and p_to and e.pv is not null
   order by e.day
$function$
;

CREATE OR REPLACE FUNCTION public.day_rows_ready(p_plant bigint, p_day date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a report waits until the day rows it sums hold p_day's last uploads (SOLAR-715): the brand's
  -- finished row, or a row built 15 min after the day ended; or the day had no readings
  -- the brand's finished row not yet copied (a newer sync than the row's) is not ready
  select (exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = p_day
                    and (e.final or e.built_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant))) + interval '15 minutes'))
          and not exists (select 1 from public.plant_energy pe join plants.day_energy e on e.plant_id = pe.plant_id and e.day = pe.period
                           where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day and pe.pv_kwh is not null
                             and pe.synced_at >= to_timestamp(public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)))
                             and pe.synced_at is distinct from e.src_synced))
      or not exists (select 1 from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'day' and pe.period = p_day
                        and pe.pv_kwh is not null)
     and not exists (select 1 from public.agg_minute a where a.plant_id = p_plant
                       and a.ts >= public.day_start_epoch_tz(p_day, plants.tz(p_plant))
                       and a.ts < public.day_start_epoch_tz(p_day + 1, plants.tz(p_plant)))
$function$
;

CREATE OR REPLACE FUNCTION public.api_history(p_date date DEFAULT NULL::date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  pz as (select public.plant_tz((select id from pl)) as tz),
  d as (select coalesce(p_date, public.today_tz((select tz from pz))) as day),
  agg as (
    select (split_part(a.hm, ':', 1)::int) * 12 + (split_part(a.hm, ':', 2)::int / 5) as bkt,
           a.pv_w, a.batt_w, a.grid_w, a.load_w, a.soc, a.feed_n, a.row_n
      from d, public.q_day_agg((select id from pl), d.day, null) a
  ),
  n as (select count(*) as c, coalesce(max(bkt), 0) as mx from agg),
  lastb as (select case when (select day from d) = public.today_tz((select tz from pz)) then (select mx from n) else 287 end as lb),
  buckets as (
    select g.i as bkt, a.pv_w, a.batt_w, a.grid_w, a.load_w, a.soc, a.feed_n, a.row_n
      from lastb, generate_series(0, (select lb from lastb)) as g(i) left join agg a on a.bkt = g.i
  ),
  defs as (select * from (values ('PV','W','pv',1), ('Battery','W','battflip',2), ('Grid','W','grid',3), ('Load','W','load',4), ('SOC','%','soc',5)) as t(label, unit, field, ord))
  select case when (select c from n) = 0
    then jsonb_build_object('date', (select day from d)::text, 'series', '[]'::jsonb, 'approx', true,
      'figures', public.day_row((select id from pl), (select day from d)))
    else jsonb_build_object(
      'date', (select day from d)::text,
      -- a past day's figures: its day row alone (SOLAR-715); none for today, which is the answer's
      'figures', public.day_row((select id from pl), (select day from d)),
      'gapMinutes', public.q_day_gap_minutes((select id from pl), (select day from d)),
      'recoveredMinutes', public.q_recovered_minutes((select id from pl), (select day from d)),
      'peak', public.q_day_peak((select id from pl), (select day from d)),
      'series', (select jsonb_agg(ser order by ord) from (
          select f.ord, jsonb_build_object('label', f.label, 'unit', f.unit, 'points', (
            select jsonb_agg(
              jsonb_build_object('time', public._hm(b.bkt), 'value',
                case when b.row_n is null then null
                     when f.field = 'pv' then coalesce(b.pv_w, 0)
                     when f.field = 'battflip' then -coalesce(b.batt_w, 0)
                     when f.field = 'grid' then coalesce(b.grid_w, 0)
                     when f.field = 'load' then coalesce(b.load_w, 0)
                     else b.soc end)
              || case when b.row_n is not null and b.feed_n > 0 and b.feed_n >= b.row_n then jsonb_build_object('est', true) else '{}'::jsonb end
              order by b.bkt) from buckets b)) as ser from defs f) x))
    end
$function$
;

revoke all on function plants.period_figures(bigint, date, date) from public, anon, authenticated;
revoke all on function plants.base_version(bigint) from public, anon, authenticated;
revoke all on function plants.now_base(bigint, date) from public, anon, authenticated;
revoke all on function plants.now_figures(bigint, timestamp with time zone, jsonb, jsonb, jsonb, double precision[]) from public, anon, authenticated;
revoke all on function public.day_row(bigint, date) from public, anon;
grant execute on function public.day_row(bigint, date) to authenticated, service_role;
revoke all on function public.period_figures(bigint, date, date) from public, anon, authenticated;
revoke all on function public.plant_days(bigint, date, date) from public, anon, authenticated;
revoke all on function public.day_rows_ready(bigint, date) from public, anon, authenticated;
grant execute on function public.period_figures(bigint, date, date) to service_role;
grant execute on function public.plant_days(bigint, date, date) to service_role;
grant execute on function public.day_rows_ready(bigint, date) to service_role;

commit;
