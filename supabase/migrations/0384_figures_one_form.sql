-- SOLAR-794, SOLAR-807: one form for figures in the app, the emails and the pop-ups.
-- kWh: "123.4 kWh" under 1,000, "9,950 kWh" from 1,000, "12.3 MWh" from 10,000 (plants.shown_kwh).
-- Money: "R123.40" under 1,000, "R9,950" from 1,000, "R12.3k" from 10,000 (plants.shown_money).
-- Independence to one decimal (plants.day_ratios); its change from that, to one decimal
-- (plants.figure_trends, dp). The report emails take their days (and a year's months) as shown from
-- public.plant_days, and their best day, busiest day, averages and currency from public.period_figures;
-- one rule for a day with readings (plants.days_read), also in public.period_trends.
-- Energy figures shown side by side share one unit: MWh when any of them is (plants.shown_unit; each
-- period's figures carry it, plants.now_figures, and the emails' span, public.period_figures).
-- plants.day_shares rounds Where it went in the same steps. Going back: these functions as 0383
-- left them (0379 for the ones it did not change), plant_days(bigint, date, date) as in 0300, and
-- drop plants.days_read and plants.shown_unit.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION plants.shown_kwh(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- as energyParts prints it (SOLAR-794), in steps: to 0.1, then whole from 1,000 kWh, then to 100 kWh
  -- from 10,000 (12.3 MWh). 999.96 is 1,000.0, so 1,000
  select case when abs(b) >= 10000 then round(b, -2) else b end::float8
    from (select case when abs(a) >= 1000 then round(a) else a end as b
            from (select round(p::numeric, 1) as a) x) y
$function$;

;

CREATE OR REPLACE FUNCTION plants.shown_unit(p double precision[])
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- one unit for energy figures shown side by side (a period's cards, an email's tiles): MWh when any
  -- of them is shown in MWh (plants.shown_kwh, 10,000 kWh and up), else kWh (SOLAR-794, Brynne 5 Dec:
  -- "9.6 MWh" next to "10.7 MWh", never "9,585 kWh" next to it)
  select case when exists (select 1 from unnest(p) x where abs(plants.shown_kwh(x)) >= 10000) then 'MWh' else 'kWh' end
$function$;
;

CREATE OR REPLACE FUNCTION plants.shown_money(p double precision)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE
AS $function$
  -- as moneyText prints it (SOLAR-794), in steps: to the cent, then whole from 1,000, then to 100 from
  -- 10,000 (R12.3k)
  select case when abs(b) >= 10000 then round(b, -2) else b end::float8
    from (select case when abs(a) >= 1000 then round(a) else a end as b
            from (select round(p::numeric, 2) as a) x) y
$function$;
;

CREATE OR REPLACE FUNCTION plants.day_ratios(p_load double precision, p_imp double precision, p_rate double precision, OUT saved double precision, OUT independence double precision)
 RETURNS record
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case when p_rate > 0 then plants.shown_money(greatest(l - i, 0) * p_rate) end,
         case when l > 0 then round(least(100, greatest(0, 100 * (1 - i / l)))::numeric, 1)::float8 end
    from (select coalesce(plants.shown_kwh(p_load), 0) as l, coalesce(plants.shown_kwh(p_imp), 0) as i) x
$function$;
;

CREATE OR REPLACE FUNCTION plants.figure_trends(p_cur double precision[], p_prv double precision[], p_rate double precision)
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
begin
  return jsonb_build_object(
    'pv', plants.now_change(c[1], p[1]),
    'load', plants.now_change(c[2], p[2]),
    'imp', plants.now_change(c[3], p[3]),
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
;

CREATE OR REPLACE FUNCTION plants.days_read(p_plant bigint, p_from date, p_to date)
 RETURNS SETOF plants.day_energy
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-807: a plant's day rows with readings, the one rule for the emails and the trends: figures,
  -- and some solar or use (a day of zeros is a vendor's filler for a day with none; a house always
  -- uses something)
  select e.* from plants.day_energy e
   where e.plant_id = p_plant and e.day between p_from and p_to and e.pv is not null and (e.pv > 0 or e.load > 0)
$function$;
;

revoke all on function plants.days_read(bigint, date, date) from public, anon, authenticated;
revoke all on function plants.shown_unit(double precision[]) from public, anon, authenticated;

drop function public.plant_days(bigint, date, date);

CREATE OR REPLACE FUNCTION public.plant_days(p_plant bigint, p_from date, p_to date, p_months boolean DEFAULT false)
 RETURNS TABLE(period date, pv_kwh double precision, load_kwh double precision, imp_kwh double precision)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the report emails' days (SOLAR-715, SOLAR-807): the screens' day rows with readings
  -- (plants.days_read), kWh as shown. p_months: a row a month, its days summed
  select g.period, plants.shown_kwh(sum(e.pv)), plants.shown_kwh(sum(e.load)), plants.shown_kwh(sum(e.imp))
    from plants.days_read(p_plant, p_from, p_to) e
   cross join lateral (select case when p_months then date_trunc('month', e.day)::date else e.day end as period) g
   group by g.period
   order by g.period
$function$;
;

CREATE OR REPLACE FUNCTION public.period_figures(p_plant bigint, p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the report emails' span (SOLAR-715): the screens' sum of the days (plants.period_figures) and
  -- their one saved and independence formula (plants.day_ratios), at the plant's rate now. kWh as
  -- shown, so the emails' changes compare printed figures (SOLAR-729).
  -- Independence 0 with no home use, as the emails print a number.
  -- SOLAR-807: also what the emails used to work out themselves, from the days with readings
  -- (plants.days_read): the best solar day and the busiest home day (plants.best_day, the app's rule:
  -- the most kWh to 0.0001, the earlier day on a tie; SOLAR-800; kWh as shown), the average solar a
  -- day and a month, and the currency
  select jsonb_build_object('made_kwh', plants.shown_kwh(f.pv), 'home_kwh', plants.shown_kwh(f.load),
           'import_kwh', plants.shown_kwh(f.imp), 'independence_pct', coalesce(r.independence, 0), 'saved_rand', r.saved,
           'currency', c.currency,
           -- the one unit the email's Made, Home and Imported tiles share (plants.shown_unit)
           'unit', plants.shown_unit(array[f.pv, f.load, f.imp]),
           'best_day', (select b || jsonb_build_object('kwh', plants.shown_kwh((b->>'kwh')::float8))
                          from (select plants.best_day(jsonb_agg(jsonb_build_array(d.day, d.pv))) as b
                                  from plants.days_read(p_plant, p_from, p_to) d) x where b is not null),
           'busiest_day', (select b || jsonb_build_object('kwh', plants.shown_kwh((b->>'kwh')::float8))
                             from (select plants.best_day(jsonb_agg(jsonb_build_array(d.day, d.load))) as b
                                     from plants.days_read(p_plant, p_from, p_to) d) x where b is not null),
           'day_avg_kwh', (select plants.shown_kwh(avg(d.pv)) from plants.days_read(p_plant, p_from, p_to) d),
           'month_avg_kwh', (select plants.shown_kwh(avg(m.pv)) from (select sum(d.pv) as pv from plants.days_read(p_plant, p_from, p_to) d
                                                                       group by date_trunc('month', d.day)) m))
    from plants.period_figures(p_plant, p_from, p_to) f
    left join lateral (select g.tariff_import, g.currency from public.plant_cfg(p_plant) g) c on true
    cross join lateral plants.day_ratios(f.load, f.imp, c.tariff_import) r
$function$;
;

CREATE OR REPLACE FUNCTION public.period_trends(p_plant bigint, p_from date, p_to date, p_prev_from date, p_prev_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-793: the one trend of finished days, for the app's week, month and year (plants.now_figures)
  -- and the emails: null unless every day of both spans has readings (plants.days_read)
  select case when r.c = p_to - p_from + 1 and r.p = p_prev_to - p_prev_from + 1 and r.c > 0 and r.p > 0
              then plants.figure_trends(array[c.pv, c.load, c.imp], array[p.pv, p.load, p.imp],
                     (select g.tariff_import from public.plant_cfg(p_plant) g)) end
    from plants.period_figures(p_plant, p_from, p_to) c, plants.period_figures(p_plant, p_prev_from, p_prev_to) p,
         -- days with readings (plants.days_read, SOLAR-807)
         (select (select count(*) from plants.days_read(p_plant, p_from, p_to)) as c,
                 (select count(*) from plants.days_read(p_plant, p_prev_from, p_prev_to)) as p) r
$function$;

;

CREATE OR REPLACE FUNCTION plants.day_shares(p_flows jsonb, p_tot jsonb, p_batt boolean, p_grid boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
-- SOLAR-800: Where it went on every card, as shown (was the app's dayShares, SOLAR-714). p_flows: the
-- day's seven flows (pvHome, pvBatt, pvGrid, battHome, battGrid, gridHome, gridBatt; null: none);
-- p_tot: its totals (pv, load, imp, exp, chg, dischg; a missing or null one: the card's rows' sum).
-- Each flow is rounded once, at the coarsest step any card shows it at (0.1 kWh, 1 kWh from 1,000,
-- 0.1 MWh from 10,000, as energyParts, SOLAR-794), so the same flow reads the same on Solar, Home and Grid and
-- the rows as shown add up. A card's rows never pass its total: what rounded up most gives a step
-- back (the flows in doubles, as the app had them, so a near tie goes the same way). The rest of a
-- total is a Not measured row. A row that rounds to 0.0 is left out: Battery rows with no battery,
-- Grid rows with no grid (their flows count 0).
-- Returns { total: {solar, home, grid, out}, solar, home, grid, out: [[name, kWh], ...] }.
declare
  keys text[] := array['pvHome', 'pvBatt', 'pvGrid', 'battHome', 'battGrid', 'gridHome', 'gridBatt'];
  -- solar, home, grid, out, chg, dischg: the total each card has, its flows, and their row names
  cards text[] := array['solar', 'home', 'grid', 'out', '', ''];
  tkey text[] := array['pv', 'load', 'imp', 'exp', 'chg', 'dischg'];
  ks int[] := array[[1, 2, 3], [1, 4, 6], [6, 7, 0], [3, 5, 0], [2, 7, 0], [4, 5, 0]];
  nm text[] := array[['Home', 'Battery', 'Grid'], ['Solar', 'Battery', 'Grid'], ['Home', 'Battery', ''],
                     ['Solar', 'Battery', ''], ['', '', ''], ['', '', '']];
  f double precision[] := array_fill(0::float8, array[7]);
  g bigint[] := array_fill(0::bigint, array[7]);
  st bigint[] := array_fill(1::bigint, array[7]);
  tt bigint[] := array_fill(null::bigint, array[6]);
  c int; j int; k int; n int; best int; extra bigint; sm bigint; v numeric; over boolean := true;
  rows jsonb; tots jsonb := '{}'; out jsonb := '{}';
begin
  for k in 1 .. 7 loop
    if not (p_batt is false and keys[k] ~* 'batt') and not (p_grid is false and keys[k] ~* 'grid') then
      f[k] := greatest(0, coalesce((p_flows->>keys[k])::float8, 0));
    end if;
  end loop;
  -- each total as shown, in tenths: 0.1 kWh, whole from 1,000 kWh, 0.1 MWh from 10,000 (SOLAR-794)
  for c in 1 .. 6 loop
    -- a total below 0 is none, as the app had it (its rows' sum; Sol)
    v := (p_tot->>tkey[c])::numeric;
    if v >= 0 then
      tt[c] := round(v * 10);
      if tt[c] >= 10000 then tt[c] := round(tt[c] / 10.0) * 10; end if;
      if tt[c] >= 100000 then tt[c] := round(tt[c] / 1000.0) * 1000; end if;
    end if;
  end loop;
  for k in 1 .. 7 loop
    for c in 1 .. 6 loop
      if tt[c] is not null and k = any(ks[c:c][1:3]) then
        st[k] := greatest(st[k], case when tt[c] >= 100000 then 1000 when tt[c] >= 10000 then 10 else 1 end);
      end if;
    end loop;
    g[k] := round(round((f[k] * 10)::numeric) / st[k]) * st[k];
  end loop;
  -- a card's rows above its total: the flow that rounded up most gives a step back, until none is over
  n := 0;
  while over and n < 50 loop
    over := false; n := n + 1;
    for c in 1 .. 6 loop
      continue when tt[c] is null;
      sm := 0;
      for j in 1 .. 3 loop if ks[c][j] > 0 then sm := sm + g[ks[c][j]]; end if; end loop;
      extra := sm - tt[c];
      while extra > 0 loop
        best := null;
        for j in 1 .. 3 loop
          k := ks[c][j];
          continue when k = 0 or g[k] <= 0;
          if best is null or g[k]::float8 - f[k] * 10 > g[best]::float8 - f[best] * 10 then best := k; end if;
        end loop;
        exit when best is null;
        g[best] := g[best] - st[best]; extra := extra - st[best]; over := true;
      end loop;
    end loop;
  end loop;
  for c in 1 .. 4 loop
    rows := '[]'; sm := 0;
    for j in 1 .. 3 loop
      k := ks[c][j];
      continue when k = 0;
      sm := sm + g[k];
      -- a row shows only once it holds something: 0.0 kWh is said better by its absence
      continue when g[k] = 0;
      rows := rows || jsonb_build_array(jsonb_build_array(nm[c][j], (g[k]::numeric / 10)::float8));
    end loop;
    tots := tots || jsonb_build_object(cards[c], (coalesce(tt[c], sm)::numeric / 10)::float8);
    if coalesce(tt[c], sm) > sm then
      rows := rows || jsonb_build_array(jsonb_build_array('Not measured', ((tt[c] - sm)::numeric / 10)::float8));
    end if;
    out := out || jsonb_build_object(cards[c], rows);
  end loop;
  return out || jsonb_build_object('total', tots);
end $function$;

;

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
      cur := array[coalesce(p_raw[1], td[1], 0), coalesce(p_raw[2], td[2], 0), coalesce(p_raw[3], td[3], 0)];
      -- to 0.01, as today's (now_build) is, so two equal slices compare equal (SOLAR-794)
      prv := array[round(mat.pv::numeric, 2), round(mat.load::numeric, 2), round(mat.imp::numeric, 2)]::float8[];
      -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
      -- so at a clock change it is not the same clock time (SOLAR-713)
      trs := trs || jsonb_build_object(k, jsonb_build_object('cut', a_cut) || plants.figure_trends(cur, prv, rate));
  end loop;

  -- today as now_build has it; each period its finished days plus today. A month with no day rows
  -- yet (a fresh link) counts the larger of the brand's month row and today (mrow)
  -- trends: week, month and year kept by now_build between 5-minute ticks (its p_trends), today's
  -- fresh; the answer carries each in its period
  -- unit: the one unit the period's energy cards share (plants.shown_unit)
  out := jsonb_build_object('today', case when t is not null then t || jsonb_build_object('trend', case when td is not null then trs->'today' end,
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
;

revoke all on function public.plant_days(bigint, date, date, boolean) from public, anon, authenticated;
grant execute on function public.plant_days(bigint, date, date, boolean) to service_role;

-- every plant's answer built again at the job's next run, with the new rounding, its trends too
update plants.now set due_at = least(due_at, now()), trends_at = null;

commit;
