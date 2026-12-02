CREATE OR REPLACE FUNCTION plants.now_figures(p_plant bigint, p_at timestamp with time zone, p_base jsonb, p_today jsonb, p_trends jsonb, p_raw double precision[], p_slices jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: every energy figure a plant shows, from one place. The finished days come from
-- plants.now_base (p_base, whose day is the answer's), today from plants.now_build's minute sums
-- (p_today: answer.today; p_raw: its pv, load, imp unrounded, for the trends, as the matching slice is).
-- Saved and independence: plants.day_ratios only, from the kWh as shown (SOLAR-729).
--   today, week, month, year, lifetime  pv, load, imp, exp, chg, dischg, flows, saved, independence
--   days    the last 30 days, today last: [date, 6 totals, 7 flows, measured]
--   trends  D4: so far this period against the same slice of the one before, up to the same plant
--           minute (p_trends: the ones worked out before, kept between 5-minute ticks; p_slices:
--           plants.trend_slices, when read already). kWh in place of % at 200% or more.
declare
  d date := p_base->>'day';
  rate double precision := (select c.tariff_import from public.plant_config c where c.plant_id = p_plant);
  b jsonb := p_base;
  t jsonb := p_today;
  td double precision[];
  x double precision[];
  k text; e jsonb; s jsonb; mat jsonb;
  r record;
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
    s := coalesce(p_slices, plants.trend_slices(p_plant, p_at, b->'tr', public.day_start_epoch_tz(d, plants.tz(p_plant))));
    foreach k in array array['today', 'week', 'month', 'year'] loop
      e := b->'tr'->k; mat := s->k->'mat';
      if s->k ? 'none' then trs := trs || jsonb_build_object(k, s->k); continue; end if;
      cur := array[(e->'cur'->>0)::float8 + coalesce(p_raw[1], td[1], 0), (e->'cur'->>1)::float8 + coalesce(p_raw[2], td[2], 0),
                   (e->'cur'->>2)::float8 + coalesce(p_raw[3], td[3], 0)];
      prv := array[(e->'prev'->>0)::float8 + (mat->>0)::float8, (e->'prev'->>1)::float8 + (mat->>1)::float8, (e->'prev'->>2)::float8 + (mat->>2)::float8];
      -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
      -- so at a clock change it is not the same clock time (SOLAR-713)
      trs := trs || jsonb_build_object(k, jsonb_build_object('cut', s->k->'cut') || plants.figure_trends(cur, prv, rate));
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
