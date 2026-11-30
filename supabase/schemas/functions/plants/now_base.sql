CREATE OR REPLACE FUNCTION plants.now_base(p_plant bigint, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- SOLAR-715: what a plant's figures need from the days before p_day, worked out once a day and
-- again when a day row changes (v: the newest day row's built_at). plants.now_figures adds today.
--   tot   week, month, year, lifetime: the 6 totals and 7 flows of the finished days. Year and
--         lifetime take the brand's month rows before the day rows begin (lt), as the brand's
--         history reaches further back than its day rows
--   tr    each trend's finished days: this period's before today (cur), and the period before's
--         up to the matching day (prev, with ok: every one of them has figures)
--   days  the 29 days before p_day: date, 6 totals, 7 flows, measured
declare
  d date := p_day;
  first date; lt date; v timestamptz; since date;
  k text; cs date; pa date; ps date; mon date;
  wk double precision[]; mo double precision[]; yr double precision[]; lf double precision[];
  x double precision[]; bl double precision[]; bm double precision[];
  c record; p record;
  tr jsonb := '{}'::jsonb;
begin
  select max(e.built_at) into v from plants.day_energy e where e.plant_id = p_plant;
  select min(e.day) into first from plants.day_energy e where e.plant_id = p_plant and e.day < d and e.pv is not null;
  -- the day rows count from the first whole month they cover; never later than this month
  lt := least(date_trunc('month', d)::date,
              case when first is null or extract(day from first) = 1 then coalesce(first, d)
                   else (date_trunc('month', first) + interval '1 month')::date end);

  select array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f into wk
    from plants.period_figures(p_plant, date_trunc('week', d)::date, d - 1) f;
  select array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f into mo
    from plants.period_figures(p_plant, date_trunc('month', d)::date, d - 1) f;
  -- the days from lt; the brand's months before it, or that month's days where the brand has none
  select array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f into lf from plants.period_figures(p_plant, lt, d - 1) f;
  select array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f into yr
    from plants.period_figures(p_plant, greatest(lt, date_trunc('year', d)::date), d - 1) f;
  for mon in select g::date from generate_series(least(date_trunc('month', coalesce(first, lt))::date, lt),
                                                 (lt - interval '1 month')::date, interval '1 month') g
  loop
    continue when exists (select 1 from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month'
                            and pe.period = mon and pe.pv_kwh is not null);
    select array[f.pv, f.load, f.imp, f.exp, f.chg, f.dischg] || f.f into x
      from plants.period_figures(p_plant, mon, (mon + interval '1 month')::date - 1) f;
    lf := array(select a + b from unnest(lf, x) u(a, b));
    if mon >= date_trunc('year', d)::date then yr := array(select a + b from unnest(yr, x) u(a, b)); end if;
  end loop;
  select array[coalesce(sum(pe.pv_kwh), 0), coalesce(sum(pe.load_kwh), 0), coalesce(sum(pe.imp_kwh), 0),
               coalesce(sum(pe.exp_kwh), 0), coalesce(sum(pe.chg_kwh), 0), coalesce(sum(pe.dischg_kwh), 0)]
           || array_fill(0::double precision, array[7]),
         array[coalesce(sum(pe.pv_kwh) filter (where pe.period >= date_trunc('year', d)), 0),
               coalesce(sum(pe.load_kwh) filter (where pe.period >= date_trunc('year', d)), 0),
               coalesce(sum(pe.imp_kwh) filter (where pe.period >= date_trunc('year', d)), 0),
               coalesce(sum(pe.exp_kwh) filter (where pe.period >= date_trunc('year', d)), 0),
               coalesce(sum(pe.chg_kwh) filter (where pe.period >= date_trunc('year', d)), 0),
               coalesce(sum(pe.dischg_kwh) filter (where pe.period >= date_trunc('year', d)), 0)]
           || array_fill(0::double precision, array[7]),
         min(pe.period) filter (where pe.pv_kwh > 0)
    into bl, bm, since
    from public.plant_energy pe
   where pe.plant_id = p_plant and pe.bucket = 'month' and pe.period < lt and pe.pv_kwh is not null;
  lf := array(select a + b from unnest(lf, bl) u(a, b));
  yr := array(select a + b from unnest(yr, bm) u(a, b));
  since := least(since, (select min(e.day) from plants.day_energy e where e.plant_id = p_plant and e.day < d and e.pv > 0));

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

  return jsonb_build_object('day', d, 'v', v, 'lt', lt, 'since', since,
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
end $function$;
