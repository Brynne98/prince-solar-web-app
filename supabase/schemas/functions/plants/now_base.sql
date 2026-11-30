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
end $function$;
