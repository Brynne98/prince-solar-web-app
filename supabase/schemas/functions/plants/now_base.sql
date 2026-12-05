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
