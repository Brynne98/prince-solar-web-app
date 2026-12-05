-- SOLAR-793: week, month and year trends compare whole finished days only, both sides: this period
-- to yesterday against the one before to the day before the matching day. Today's partial slice
-- never counts in them, so they no longer read the matching day's minute rows. The SOLAR-792 path
-- (taken only when the matching day had no rows) is now the only one for them. On a period's first
-- day there is no finished day: none, why 'first-day' (the card's (?) says so). Today's trend vs
-- yesterday is unchanged.
-- One rule for the app and the emails: public.period_trends gives none unless every day of both
-- spans has figures (the app's rule; the emails used 90% of the period before), and
-- plants.now_figures calls it for week, month and year.
--   plants.now_base: tr keeps today's matching day (pa) and, for week, month, year, the period
--   before's last day (pz): yesterday a week, a month, a year back (on 31 May, 30 Apr; on 31 Mar
--   there was no 30 Feb: none, why 'no-day'). Its sums went to period_trends.
--   plants.now_figures: week, month, year send that day as 'to' for the card's (?), not a second.
-- Read time only; no stored row changes. Going back: now_base and now_figures in 0361,
-- period_trends in 0310.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.period_trends(p_plant bigint, p_from date, p_to date, p_prev_from date, p_prev_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-793: the one trend of finished days, for the app's week, month and year (plants.now_figures)
  -- and the emails: null unless every day of both spans has figures
  select case when c.n = p_to - p_from + 1 and p.n = p_prev_to - p_prev_from + 1 and c.n > 0 and p.n > 0
              then plants.figure_trends(array[c.pv, c.load, c.imp], array[p.pv, p.load, p.imp],
                     (select g.tariff_import from public.plant_cfg(p_plant) g)) end
    from plants.period_figures(p_plant, p_from, p_to) c, plants.period_figures(p_plant, p_prev_from, p_prev_to) p
$function$;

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
--   tr    today: the matching day (pa), yesterday. week, month, year: the period before's last day
--         (pz), yesterday a week, a month, a year back; null where there is no such day (on 31 Mar,
--         no 30 Feb; on 1 Mar after a 29 Feb, none a year back). plants.now_figures compares from them (SOLAR-793)
--   days  the 29 days before p_day: date, 6 totals, 7 flows, measured
declare
  d date := p_day;
  w0 date := date_trunc('week', p_day)::date; m0 date := date_trunc('month', p_day)::date; y0 date := date_trunc('year', p_day)::date;
  mrow double precision[]; since date; tot jsonb; tr jsonb;
begin
  select array[pe.pv_kwh, coalesce(pe.load_kwh, 0), coalesce(pe.imp_kwh, 0), coalesce(pe.exp_kwh, 0),
               coalesce(pe.chg_kwh, 0), coalesce(pe.dischg_kwh, 0)] into mrow
    from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period = m0 and pe.pv_kwh is not null
     and not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day >= m0 and e.day < d and e.pv is not null);

  -- one row for this week and one a month, their 13 figures in x; then each period's sum of them
  with spans as (
    select w0 as a, d as z, true as wk
    union all
    select m.a, least((m.a + interval '1 month')::date, d), false
      from (select m0 as a
            union select date_trunc('month', e.day)::date from plants.day_energy e where e.plant_id = p_plant and e.day < m0
            union select pe.period from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period < m0 and pe.pv_kwh is not null) m),
  rows as materialized (
    select s.a, s.wk, case when pe.period is not null and f.n < s.z - s.a
                           then array[pe.pv_kwh, coalesce(pe.load_kwh, 0), coalesce(pe.imp_kwh, 0), coalesce(pe.exp_kwh, 0),
                                      coalesce(pe.chg_kwh, 0), coalesce(pe.dischg_kwh, 0), 0, 0, 0, 0, 0, 0, 0]
                           else array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f end as x
      from spans s
      cross join lateral plants.period_figures(p_plant, s.a, s.z - 1) f
      left join public.plant_energy pe on pe.plant_id = p_plant and pe.bucket = 'month' and pe.period = s.a and pe.pv_kwh is not null
                                      and not s.wk and s.a < m0)
  select (select jsonb_object_agg(q.k, q.s) from (
            select p.k, (select jsonb_agg(u.v order by u.i) from (
                     select i, sum(r.x[i]) as v from rows r, generate_series(1, 13) i where r.wk = (p.k = 'week') and r.a >= p.a group by i) u) as s
              from (values ('week', w0), ('month', m0), ('year', y0), ('lifetime', '-infinity'::date)) p(k, a)) q),
         least((select min(r.a) from rows r where not r.wk and r.a < m0 and r.x[1] > 0),
               (select min(e.day) from plants.day_energy e where e.plant_id = p_plant and e.day >= m0 and e.day < d and e.pv > 0))
    into tot, since;

  -- D4's matching day (today) and each period before's last day, from yesterday (no such day: none)
  select jsonb_object_agg(x.k, case when x.k = 'today' then jsonb_build_object('pa', x.back)
           else jsonb_build_object('pz', case when x.k = 'week' or extract(day from x.back) = extract(day from d - 1) then x.back end) end)
    into tr
    from (values ('today', d - 1), ('week', d - 8), ('month', (d - 1 - interval '1 month')::date), ('year', (d - 1 - interval '1 year')::date)) x(k, back);

  return jsonb_build_object('day', d, 'v', plants.base_version(p_plant), 'since', since, 'mrow', to_jsonb(mrow),
    'tot', tot,
    'tr', tr,
    'days', coalesce((select jsonb_agg(jsonb_build_array(e.day,
              round(e.pv::numeric, 4), round(e.load::numeric, 4), round(e.imp::numeric, 4), round(e.exp::numeric, 4),
              round(e.chg::numeric, 4), round(e.dischg::numeric, 4),
              round(e.pv_home::numeric, 4), round(e.pv_batt::numeric, 4), round(e.pv_grid::numeric, 4),
              round(e.batt_home::numeric, 4), round(e.batt_grid::numeric, 4), round(e.grid_home::numeric, 4),
              round(e.grid_batt::numeric, 4), e.measured::int) order by e.day)
                        from plants.day_energy e
                       where e.plant_id = p_plant and e.day between d - 29 and d - 1 and e.pv is not null), '[]'::jsonb));
end $function$;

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
--   today, week, month, year, lifetime  pv, load, imp, exp, chg, dischg, flows, saved, independence
--   lifetime.own  the Lifetime tiles' 6 totals: the inverters' own lifetime counters (p_life,
--           plants.inverter_counters), since each was installed; absent when one has none. The rest
--           of lifetime (Where it went) stays the day and month rows it can split (SOLAR-789)
--   days    the last 30 days, today last: [date, 6 totals, 7 flows, measured]
--   trends  D4 (p_trends: the ones worked out before, kept between 5-minute ticks). kWh in place of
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
      -- SOLAR-793: week, month, year compare whole finished days only, both sides: this period to
      -- yesterday against the one before to yesterday a week, a month, a year back (pz); today's
      -- slice never counts. public.period_trends, as the emails: none unless every one of those
      -- days has figures. to: pz, for the card's (?). The first day has no finished day yet; no such
      -- day before (on 31 Mar, no 30 Feb): 'why' tells the card's (?) (SOLAR-713). A base built
      -- before 0364 has the matching day (pa) in place of pz
      if k <> 'today' then
        pz := coalesce((e->>'pz')::date, (e->>'pa')::date - 1);
        if date_trunc(k, d)::date = d then
          trs := trs || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'first-day'));
        elsif pz is null then
          trs := trs || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'no-day'));
        else
          e := public.period_trends(p_plant, date_trunc(k, d)::date, d - 1, date_trunc(k, pz)::date, pz);
          trs := trs || jsonb_build_object(k, case when e is null then jsonb_build_object('none', true)
                                                    else jsonb_build_object('to', pz) || e end);
        end if;
        continue;
      end if;
      pa := (e->>'pa')::date;
      a_lo := public.day_start_epoch_tz(pa, tz);
      -- today: so far against yesterday up to the same plant minute, never past yesterday's end (a
      -- day 23 h long at a clock change)
      a_cut := least(a_lo + (now_s - lo), public.day_start_epoch_tz(pa + 1, tz) - 1);
      w := ((a_cut - a_lo) / 60)::int + 1;
      -- coverage of yesterday so far: every known inverter's minutes plus the brand's refilled ones,
      -- from the minute rows or, where they are gone (kept 31 days), the five-minute rows (SOLAR-708).
      -- Counted from the day's 5th minute: a 5-minute logger's first upload of a day lands at ~00:04,
      -- so a day filled from history may start there (SOLAR-789)
      select coalesce(bool_and(c.n >= 0.9 * greatest(w - 5, 0)), false)
        into ok from plants.slice_coverage(p_plant, a_lo, a_cut) c;
      if not ok then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
      select * into mat from plants.slice_energy(p_plant, a_lo, a_cut);
      cur := array[coalesce(p_raw[1], td[1], 0), coalesce(p_raw[2], td[2], 0), coalesce(p_raw[3], td[3], 0)];
      prv := array[mat.pv, mat.load, mat.imp];
      -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
      -- so at a clock change it is not the same clock time (SOLAR-713)
      trs := trs || jsonb_build_object(k, jsonb_build_object('cut', a_cut) || plants.figure_trends(cur, prv, rate));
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
  if p_life is not null then
    out := jsonb_set(out, '{lifetime,own}', jsonb_build_object(
      'pv', round(p_life[1]::numeric, 4), 'load', round(p_life[2]::numeric, 4), 'imp', round(p_life[3]::numeric, 4),
      'exp', round(p_life[4]::numeric, 4), 'chg', round(p_life[5]::numeric, 4), 'dischg', round(p_life[6]::numeric, 4)));
  end if;
  -- the 30 days' bars: the 29 before and today (0 before its first reading, as Power flow's Today)
  out := out || jsonb_build_object('days', (b->'days') || jsonb_build_array(
    jsonb_build_array(d) || coalesce((select jsonb_agg(round(coalesce(td[i], 0)::numeric, 4) order by i) from generate_series(1, 13) i), '[]'::jsonb)
    || jsonb_build_array((t is not null)::int)));
  return out;
end $function$;

commit;
