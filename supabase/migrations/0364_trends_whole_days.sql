-- SOLAR-793: week, month and year trends compare whole finished days only, both sides: this period
-- to yesterday against the one before to the day before the matching day. Today's partial slice
-- never counts in them, so they no longer read the matching day's minute rows. The SOLAR-792 path
-- (taken only when the matching day had no rows) is now the only one for them. On a period's first
-- day there is no finished day: none, why 'first-day' (the card's (?) says so). Today's trend vs
-- yesterday is unchanged. The same sums and rule as the emails (public.period_trends).
-- Read time only; no stored row changes. Going back: now_figures in 0361.

begin;
set local lock_timeout = '5s';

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
--           yesterday against the one before to the day before the matching day; shown only when
--           every one of those days has figures; else none. The period's first day has no finished
--           day: none, why 'first-day'. The same sums and rule as the emails (public.period_trends).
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
  k text; e jsonb; pa date; a_lo bigint; a_cut bigint; w int; ok boolean;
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
      -- no such day before (31 Oct has no 31 Sep): 'why' tells the card's (?) (SOLAR-713)
      if e->>'pa' is null then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'no-day')); continue; end if;
      pa := (e->>'pa')::date;
      a_lo := public.day_start_epoch_tz(pa, tz);
      -- SOLAR-793: week, month, year compare whole finished days only, both sides: this period to
      -- yesterday (cur) against the one before to the day before the matching day (prev), as
      -- plants.now_base summed them; today's slice never counts. cut: the last second of the day
      -- before the matching day, for the card's (?). okc: every one of this period's has figures (a
      -- base built before 0361 has none and counts as yes). The first day has no finished day yet
      if k <> 'today' then
        if date_trunc(k, d)::date = d then
          trs := trs || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'first-day'));
        elsif (e->>'ok')::boolean and coalesce((e->>'okc')::boolean, true) then
          trs := trs || jsonb_build_object(k, jsonb_build_object('cut', a_lo - 1)
                   || plants.figure_trends(array[(e->'cur'->>0)::float8, (e->'cur'->>1)::float8, (e->'cur'->>2)::float8],
                                           array[(e->'prev'->>0)::float8, (e->'prev'->>1)::float8, (e->'prev'->>2)::float8], rate));
        else
          trs := trs || jsonb_build_object(k, jsonb_build_object('none', true));
        end if;
        continue;
      end if;
      -- today: so far against yesterday up to the same plant minute, never past yesterday's end (a
      -- day 23 h long at a clock change)
      a_cut := least(a_lo + (now_s - lo), public.day_start_epoch_tz(pa + 1, tz) - 1);
      w := ((a_cut - a_lo) / 60)::int + 1;
      -- coverage of yesterday so far: every known inverter's minutes plus the brand's refilled ones,
      -- from the minute rows or, where they are gone (kept 31 days), the five-minute rows (SOLAR-708).
      -- Counted from the day's 5th minute: a 5-minute logger's first upload of a day lands at ~00:04,
      -- so a day filled from history may start there (SOLAR-789)
      ok := (e->>'ok')::boolean;
      if ok then
        select coalesce(bool_and(c.n >= 0.9 * greatest(w - 5, 0)), false)
          into ok from plants.slice_coverage(p_plant, a_lo, a_cut) c;
      end if;
      if not ok then trs := trs || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
      select * into mat from plants.slice_energy(p_plant, a_lo, a_cut);
      cur := array[(e->'cur'->>0)::float8 + coalesce(p_raw[1], td[1], 0), (e->'cur'->>1)::float8 + coalesce(p_raw[2], td[2], 0),
                   (e->'cur'->>2)::float8 + coalesce(p_raw[3], td[3], 0)];
      prv := array[(e->'prev'->>0)::float8 + mat.pv, (e->'prev'->>1)::float8 + mat.load, (e->'prev'->>2)::float8 + mat.imp];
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
