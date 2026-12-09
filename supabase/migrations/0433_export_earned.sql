-- SOLAR-884: export on the overview as a feature. Earned (Exported as shown x the export rate) in
-- every period and the Exported and Earned trends, from the one figures builder; the owner's
-- "Show export on overview" switch (off by default) and export rate through api_plant_settings_set.
begin;

alter table public.plant_config add column show_export boolean not null default false;
-- a rate is a real price: never below 0, NaN or Infinity (NaN broke the plant's build; SOLAR-884 review)
alter table public.plant_config add constraint plant_config_tariff_import_ok check (tariff_import >= 0 and tariff_import < 'Infinity'),
  add constraint plant_config_tariff_export_ok check (tariff_export >= 0 and tariff_export < 'Infinity');
-- plants that showed Exported until now (an export rate set) keep it
update public.plant_config set show_export = true where coalesce(tariff_export, 0) > 0;
-- the view is select *, fixed at its making: made again to carry the new column
create or replace view plants.settings as select * from public.plant_config;

-- new argument / out column: dropped first (create or replace cannot change them)
drop function plants.figure_trends(double precision[], double precision[], double precision);
drop function plants.slice_energy(bigint, bigint, bigint);

CREATE OR REPLACE FUNCTION plants.figure_trends(p_cur double precision[], p_prv double precision[], p_rate double precision, p_rate_exp double precision DEFAULT NULL::double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare
  c double precision[] := array[plants.shown_kwh(p_cur[1]), plants.shown_kwh(p_cur[2]), plants.shown_kwh(p_cur[3])];
  p double precision[] := array[plants.shown_kwh(p_prv[1]), plants.shown_kwh(p_prv[2]), plants.shown_kwh(p_prv[3])];
  rc record := plants.day_ratios(c[2], c[3], p_rate);
  rp record := plants.day_ratios(p[2], p[3], p_rate);
  -- the kWh the grid did not supply, as day_ratios counts them; to 0.1, as the binary difference of
  -- two shown kWh is not exact (1.2 - 1.0)
  sc double precision := round(greatest(coalesce(c[2], 0) - coalesce(c[3], 0), 0)::numeric, 1)::float8;
  sp double precision := round(greatest(coalesce(p[2], 0) - coalesce(p[3], 0), 0)::numeric, 1)::float8;
  -- SOLAR-884: Exported (p_cur[4], p_prv[4]) as shown, and Earned from it at the export rate
  ec double precision := plants.shown_kwh(p_cur[4]);
  ep double precision := plants.shown_kwh(p_prv[4]);
begin
  return jsonb_build_object(
    'pv', plants.now_change(c[1], p[1]),
    'load', plants.now_change(c[2], p[2]),
    'imp', plants.now_change(c[3], p[3]),
    'exp', case when ec is not null and ep is not null then plants.now_change(ec, ep) end,
    -- Earned: as Saved, the % from the kWh (the rate cancels), the amount and earlier figure the rand shown
    'earned', case when p_rate_exp > 0 and ec is not null and ep is not null then plants.now_change(ec, ep)
        || jsonb_build_object('delta', round((plants.shown_money(ec * p_rate_exp) - plants.shown_money(ep * p_rate_exp))::numeric, 2),
                              'prev', round(plants.shown_money(ep * p_rate_exp)::numeric, 2), 'kwh', round((ec - ep)::numeric, 1)) end,
    -- Saved: the % (and whether it shows as one) from those kWh, before the rand are rounded: the rate
    -- is the same on both sides, so it cancels, and with no grid use it is Home's. The amount and the
    -- earlier figure: the rand shown (SOLAR-754). kwh: their change, 0 when nothing changed at all
    'saved', case when p_rate > 0 then plants.now_change(sc, sp)
        || jsonb_build_object('delta', round((rc.saved - rp.saved)::numeric, 2), 'prev', round(rp.saved::numeric, 2),
                              'kwh', round((sc - sp)::numeric, 1)) end,
    -- Independence: the change of the one-decimal % shown, printed to one decimal (dp; SOLAR-794)
    'independence', case when rc.independence is not null and rp.independence is not null
                         then jsonb_build_object('as', 'pct', 'pct', round((rc.independence - rp.independence)::numeric, 1), 'dp', 1,
                                                 'prev', rp.independence) end);
end $function$;


CREATE OR REPLACE FUNCTION plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint, OUT pv double precision, OUT load double precision, OUT imp double precision, OUT exp double precision)
 RETURNS record
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- the slice p_lo to p_cut's minute (with it) from the 5-minute blocks (SOLAR-790), kWh: the block
  -- the slice ends in counts for the part of it up to that minute's end. plpgsql: the plan is kept
  -- between calls (SOLAR-746)
  select coalesce(sum(b.pv * b.fr), 0) / 1000, coalesce(sum(b.load * b.fr), 0) / 1000, coalesce(sum(b.imp * b.fr), 0) / 1000,
         coalesce(sum(b.exp * b.fr), 0) / 1000
    into pv, load, imp, exp
    from (select x.pv, x.load, x.imp, x.exp, least(1.0, (p_cut - p_cut % 60 + 60 - x.ts) / 300.0)::double precision as fr
            from (select k.ts, k.pv_wh::float8 as pv, k.load_wh::float8 as load, null::float8 as imp, null::float8 as exp
                    from plants.block_rows(p_plant, p_lo, p_cut + 1) k
                  union all
                  select g.ts, null, null, g.bought_wh, g.sold_wh
                    from plants.plant_5m g where g.plant_id = p_plant and g.ts >= p_lo and g.ts <= p_cut) x) b;
end $function$;


CREATE OR REPLACE FUNCTION public.period_trends(p_plant bigint, p_from date, p_to date, p_prev_from date, p_prev_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-793: the one trend of finished days, for the app's week, month and year (plants.now_figures)
  -- and the emails: null unless every day of both spans has readings (plants.days_read)
  select case when r.c = p_to - p_from + 1 and r.p = p_prev_to - p_prev_from + 1 and r.c > 0 and r.p > 0
              then plants.figure_trends(array[c.pv, c.load, c.imp, c.exp], array[p.pv, p.load, p.imp, p.exp],
                     g.tariff_import, g.tariff_export) end
    from plants.period_figures(p_plant, p_from, p_to) c, plants.period_figures(p_plant, p_prev_from, p_prev_to) p,
         -- days with readings (plants.days_read, SOLAR-807)
         (select (select count(*) from plants.days_read(p_plant, p_from, p_to)) as c,
                 (select count(*) from plants.days_read(p_plant, p_prev_from, p_prev_to)) as p) r,
         public.plant_cfg(p_plant) g
$function$;


CREATE OR REPLACE FUNCTION plants.now_figures(p_plant bigint, p_at timestamp with time zone, p_base jsonb, p_today jsonb, p_trends jsonb, p_raw double precision[], p_life double precision[] DEFAULT NULL::double precision[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: every energy figure a plant shows, from one place. The finished days come from
-- plants.now_base (p_base, whose day is the answer's), today from plants.now_build's minute sums
-- (p_today: answer.today; p_raw: its pv, load, imp unrounded, for today's trend, as the matching slice is).
-- Saved and independence: plants.day_ratios only, from the kWh as shown (SOLAR-729).
--   today, week, month, year, lifetime  pv, load, imp, exp, chg, dischg, flows, saved, independence,
--           trend (D4 below; null when none was worked out). The one set every screen reads (SOLAR-795).
--           unit: kWh or MWh, the one unit the period's energy cards share (plants.shown_unit).
--           today is null before the day's first reading; while the plant sends, 0 with waiting: true
--           (plants.now_build, SOLAR-799).
--   lifetime  each of the 6 totals is the inverters' own lifetime counter (p_life,
--           plants.inverter_counters, since each was installed) where every inverter has one, else
--           the day and month rows; saved and independence from those (SOLAR-795). counted: the
--           totals from the counters. Its flows stay the rows they split (SOLAR-789)
--   days    the last 30 days, today last: [date, 6 totals, 7 flows, measured]
--   best    their best solar day and busiest home and import days (plants.best_day, SOLAR-800)
--   trends  D4 (p_trends: week, month and year worked out before, kept between 5-minute ticks;
--           today's at every build, SOLAR-810). kWh in place of
--           % at 200% or more.
--           today: so far today against yesterday up to the same plant minute; shown only when
--           yesterday has 90% of its minutes up to now (from its 5th) from every inverter; else none.
--           week, month, year: whole finished days only, both sides (SOLAR-793): this period to
--           yesterday against the one before to yesterday a week, a month, a year back (to), from
--           public.period_trends as the emails: shown only when every one of those days has
--           figures; else none. The period's first day has no finished day: none, why 'first-day'.
declare
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := p_base->>'day';
  lo bigint := public.day_start_epoch_tz(d, tz);
  rate double precision := (select c.tariff_import from public.plant_config c where c.plant_id = p_plant);
  -- SOLAR-884: Earned, what the exported kWh as shown made at the export rate; none at no rate
  rate_exp double precision := (select c.tariff_export from public.plant_config c where c.plant_id = p_plant);
  b jsonb := p_base;
  t jsonb := p_today;
  td double precision[];
  x double precision[];
  k text; e jsonb; pa date; pz date; a_lo bigint; a_cut bigint; w int; ok boolean;
  mat record; r record;
  cur double precision[]; prv double precision[];
  trs jsonb := '{}'::jsonb;
  out jsonb;
begin
  -- a waiting today (plants.now_build, SOLAR-799) has no reading: it adds nothing and has no trend
  if jsonb_typeof(t) = 'object' and (t->>'waiting') is null then
    td := array[(t->>'pv')::float8, (t->>'load')::float8, (t->>'imp')::float8, (t->>'exp')::float8,
                (t->>'chg')::float8, (t->>'dischg')::float8,
                (t->'flows'->>'pvHome')::float8, (t->'flows'->>'pvBatt')::float8, (t->'flows'->>'pvGrid')::float8,
                (t->'flows'->>'battHome')::float8, (t->'flows'->>'battGrid')::float8,
                (t->'flows'->>'gridHome')::float8, (t->'flows'->>'gridBatt')::float8];
  elsif jsonb_typeof(t) <> 'object' then
    t := null;
  end if;

  -- D4: week, month and year are kept between 5-minute ticks (p_trends); today's is worked out at
  -- every build, from the today it is given, so the badge compares the figure the tile shows (SOLAR-810)
  trs := coalesce(p_trends - 'today', '{}'::jsonb);
  foreach k in array case when p_trends is not null then array['today'] else array['today', 'week', 'month', 'year'] end loop
      e := b->'tr'->k;
      -- SOLAR-793: week, month, year compare whole finished days only, both sides: this period to
      -- yesterday against the one before to yesterday a week, a month, a year back (pz; on a day the
      -- month or year before lacks, its last day: on 31 Mar, to 28 or 29 Feb); today's slice never
      -- counts. public.period_trends, as the emails: none unless every one of those days has
      -- figures. to: pz, for the card's (?). The first day has no finished day yet
      if k <> 'today' then
        pz := (d - 1 - case k when 'week' then interval '7 days' when 'month' then interval '1 month' else interval '1 year' end)::date;
        if date_trunc(k, d)::date = d then
          trs := trs || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'first-day'));
        else
          e := public.period_trends(p_plant, date_trunc(k, d)::date, d - 1, date_trunc(k, pz)::date, pz);
          trs := trs || jsonb_build_object(k, case when e is null then jsonb_build_object('none', true)
                                                    else jsonb_build_object('to', pz) || e end);
        end if;
        continue;
      end if;
      pa := (e->>'pa')::date;
      if pa is null then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
      a_lo := public.day_start_epoch_tz(pa, tz);
      -- today: so far against yesterday up to the same plant minute, never past yesterday's end (a
      -- day 23 h long at a clock change)
      a_cut := least(a_lo + (now_s - lo), public.day_start_epoch_tz(pa + 1, tz) - 1);
      w := ((a_cut - a_lo) / 60)::int + 1;
      -- coverage of yesterday so far: every known inverter's minutes plus the brand's refilled ones,
      -- from the minute rows or, where they are gone (kept 31 days), the five-minute rows (SOLAR-708).
      -- Counted from the day's 5th minute: a 5-minute logger's first upload of a day lands at ~00:04,
      -- so a day filled from history may start there (SOLAR-789)
      -- and never an empty slice (in the first minutes the 90% asks for nothing): today against 0 (Sol)
      select coalesce(bool_and(c.n > 0 and c.n >= 0.9 * greatest(w - 5, 0)), false)
        into ok from plants.slice_coverage(p_plant, a_lo, a_cut) c;
      if not ok then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
      select * into mat from plants.slice_energy(p_plant, a_lo, a_cut);
      cur := array[coalesce(p_raw[1], td[1], 0), coalesce(p_raw[2], td[2], 0), coalesce(p_raw[3], td[3], 0), coalesce(p_raw[4], td[4], 0)];
      -- to 0.0001, as today's (now_build) and a day row are, so two equal slices compare equal (SOLAR-794, 840)
      prv := array[round(mat.pv::numeric, 4), round(mat.load::numeric, 4), round(mat.imp::numeric, 4), round(mat.exp::numeric, 4)]::float8[];
      -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
      -- so at a clock change it is not the same clock time (SOLAR-713)
      trs := trs || jsonb_build_object(k, jsonb_build_object('cut', a_cut) || plants.figure_trends(cur, prv, rate, rate_exp));
  end loop;

  -- today as now_build has it; each period its finished days plus today. A month with no day rows
  -- yet (a fresh link) counts the larger of the brand's month row and today (mrow)
  -- trends: week, month and year kept by now_build between 5-minute ticks (its p_trends), today's
  -- fresh; the answer carries each in its period
  -- unit: the one unit the period's energy cards share (plants.shown_unit)
  out := jsonb_build_object('today', case when t is not null then t || jsonb_build_object('trend', case when td is not null then trs->'today' end,
           'earned', case when rate_exp > 0 then plants.shown_money(coalesce(plants.shown_kwh((t->>'exp')::float8), 0) * rate_exp) end,
           'unit', plants.shown_unit(array[(t->>'pv')::float8, (t->>'load')::float8, (t->>'imp')::float8, (t->>'exp')::float8])) end,
                            'trends', trs, 'since', b->'since');
  foreach k in array array['week', 'month', 'year', 'lifetime'] loop
    x := array(select (b->'tot'->k->>(i - 1))::float8
                      + case when k <> 'week' and i <= 6 and b->'mrow' <> 'null'
                             then greatest((b->'mrow'->>(i - 1))::float8, coalesce(td[i], 0)) else coalesce(td[i], 0) end
                 from generate_series(1, 13) i);
    if k = 'lifetime' and p_life is not null then
      x := array(select coalesce(case when i <= 6 then p_life[i] end, x[i]) from generate_series(1, 13) i);
    end if;
    select * into r from plants.day_ratios(x[2], x[3], rate);
    out := out || jsonb_build_object(k, jsonb_build_object(
      'pv', round(x[1]::numeric, 4), 'load', round(x[2]::numeric, 4), 'imp', round(x[3]::numeric, 4),
      'exp', round(x[4]::numeric, 4), 'chg', round(x[5]::numeric, 4), 'dischg', round(x[6]::numeric, 4),
      'saved', round(r.saved::numeric, 4), 'independence', round(r.independence::numeric, 4),
      'earned', case when rate_exp > 0 then plants.shown_money(coalesce(plants.shown_kwh(x[4]), 0) * rate_exp) end,
      'unit', plants.shown_unit(x[1:4]),
      'flows', jsonb_build_object(
        'pvHome', round(x[7]::numeric, 4), 'pvBatt', round(x[8]::numeric, 4), 'pvGrid', round(x[9]::numeric, 4),
        'battHome', round(x[10]::numeric, 4), 'battGrid', round(x[11]::numeric, 4),
        'gridHome', round(x[12]::numeric, 4), 'gridBatt', round(x[13]::numeric, 4)),
      'trend', trs->k));
  end loop;
  out := jsonb_set(out, '{lifetime,counted}', coalesce((select jsonb_agg(f.k order by f.i)
    from unnest(array['pv', 'load', 'imp', 'exp', 'chg', 'dischg']) with ordinality f(k, i) where p_life[f.i] is not null), '[]'::jsonb));
  -- the 30 days' bars: the 29 before and today (0 before its first reading, as Power flow's Today);
  -- the app draws them as sent (SOLAR-799)
  out := out || jsonb_build_object('days', (b->'days') || jsonb_build_array(
    jsonb_build_array(d) || coalesce((select jsonb_agg(round(coalesce(td[i], 0)::numeric, 4) order by i) from generate_series(1, 13) i), '[]'::jsonb)
    || jsonb_build_array((td is not null)::int)));
  -- SOLAR-800: the 30 days' best solar day and busiest home and import days (plants.best_day, the
  -- emails' rule): { pv, load, imp } dates, from the days with readings, as the emails (solar or home
  -- above 0; for imports, a day that imported too), today among them once it has one
  out := out || jsonb_build_object('best', (select jsonb_object_agg(k.k, plants.best_day(
           (select jsonb_agg(jsonb_build_array(dy->0, dy->k.i)) from jsonb_array_elements(out->'days') dy
             where ((dy->>1)::float8 > 0 or (dy->>2)::float8 > 0 or (k.k = 'imp' and (dy->>3)::float8 > 0))
               and (dy->>0 <> d::text or td is not null)))->'day')
           from (values ('pv', 1), ('load', 2), ('imp', 3)) k(k, i)));
  return out;
end $function$;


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


CREATE OR REPLACE FUNCTION plants.now_on_config()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if (new.has_grid, new.features_source, new.has_battery, new.tariff_import, new.battery_kwh, new.battery_reserve_pct, new.grid_ask_at, new.tariff_export, new.system_kwp, new.show_export)
     is distinct from (old.has_grid, old.features_source, old.has_battery, old.tariff_import, old.battery_kwh, old.battery_reserve_pct, old.grid_ask_at, old.tariff_export, old.system_kwp, old.show_export) then
    perform plants.now_save(new.plant_id);
  end if;
  return null;
end $function$;


CREATE OR REPLACE FUNCTION public.api_plant_settings_set(p_plant bigint, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  bad text;
  out jsonb;
begin
  p_patch := coalesce(p_patch, '{}'::jsonb);
  -- the owner's plant settings (SOLAR-687): only these keys, only a plant the caller sees, as
  -- the column grants and plant_config_write allowed before. The guards on plant_config still
  -- mark a user's change (auth.uid() is the caller's here too)
  select string_agg(k, ', ') into bad from jsonb_object_keys(p_patch) k
   where k not in ('tariff_import', 'battery_reserve_pct', 'battery_reserve_confirmed', 'battery_kwh',
                   'battery_groups', 'system_kwp', 'panel_groups', 'has_grid', 'grid_ask_at',
                   -- SOLAR-884: the export rate and the Exported tiles' switch
                   'tariff_export', 'show_export');
  if bad is not null then
    raise exception 'not a plant setting: %', bad using errcode = '22023';
  end if;
  if auth.uid() is null or p_plant is null or p_plant not in (select public.my_plant_ids()) then
    raise exception 'not your plant' using errcode = '42501';
  end if;
  -- only the keys sent are set: a column named in SET fires its triggers even when its value
  -- stays (plant_config_grid_answer refuses anyone but the owner, and marks the grid as theirs)
  if p_patch = '{}'::jsonb then
    select to_jsonb(c) into out from public.plant_config c where c.plant_id = p_plant;
  else
    execute format('update public.plant_config c set %s where c.plant_id = $1 returning to_jsonb(c)',
                   (select string_agg(format('%I = (jsonb_populate_record(null::public.plant_config, $2)).%I', k, k), ', ')
                      from jsonb_object_keys(p_patch) k))
      into out using p_plant, p_patch;
  end if;
  if out is null then
    raise exception 'no settings row for plant %', p_plant using errcode = 'P0002';
  end if;
  return out;
end $function$;


revoke all on function plants.figure_trends(double precision[], double precision[], double precision, double precision),
  plants.slice_energy(bigint, bigint, bigint) from public, anon, authenticated;

commit;
notify pgrst, 'reload schema';
