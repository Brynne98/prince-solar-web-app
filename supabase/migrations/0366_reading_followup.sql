-- Follow-up review (Sol) of v0.78.3 / v0.78.5, fixed forward:
--   public.q_grid_feed_scale: null while a listed inverter has not read and the plant is new (no
--     reading over 2 days old). On a fresh parallel link the CT inverter often reads first; x1 then
--     banked its grid at half. Past 2 days an inverter that never reads no longer holds totals up.
--   plants.now_figures: today's trend needs some rows in yesterday's slice; in the first minutes the
--     90% asked for none and today was compared against 0.
-- (Also in this release, outside the database: battery day/lifetime counters a reply leaves out stay
-- unknown, not 0 kWh; one battery sign helper for live and history; the day-totals backfill goes on
-- when a step's calls all went to the years and recent months.)
-- Read time only; no stored row changes. Going back: both functions in their last migration.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.q_grid_feed_scale(p_plant bigint)
 RETURNS double precision
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- the plant's inverters from its inverter list, each by its newest reading, however old (the last
  -- 2 days first, so the usual call opens 2 days of rows): a slave quiet for days still counts.
  -- Scale = inverters read / those with a grid counter. Null (the totals step waits) while a listed
  -- inverter has not read and the plant is new (no reading over 2 days old): on a fresh link the CT
  -- inverter often reads first, and x1 would bank a parallel plant's grid at half. Past 2 days an
  -- inverter that never reads (gone) no longer holds the totals up
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select coalesce(
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
                 and r.ts > extract(epoch from now())::bigint - 2 * 86400 order by r.ts desc limit 1),
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1)) as imp
      from inv
  ),
  n as (select count(*) as inv, count(x.imp) filter (where x.imp > 0) as ct, count(x.imp) as seen from x)
  select case when inv <= 1 then 1
              when seen < inv and not exists (select 1 from public.readings r where r.plant_id = p_plant
                                               and r.ts < extract(epoch from now())::bigint - 2 * 86400) then null
              when ct > 0 then seen::double precision / ct
              when seen < inv then null   -- the unread one may hold the CT
              else 1 end
    from n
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
