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
end $function$;
