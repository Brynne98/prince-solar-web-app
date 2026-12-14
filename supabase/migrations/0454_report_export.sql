-- SOLAR-976: the report emails show Exported and Earned when the owner's "Show export" switch
-- (plant_config.show_export, SOLAR-884) is on. public.period_figures adds export_kwh (as shown),
-- earned_rand (that kWh at the export rate, as the app's Earned; null at no rate) and show_export.
-- unit_all: the tiles' one unit with Exported counted, as the app's. Every other field stays the same.
begin;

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
  -- SOLAR-976: Exported as shown, Earned from it at the export rate (plants.now_figures' rule) and
  -- the owner's switch; the email shows both only with the switch on
  select jsonb_build_object('made_kwh', plants.shown_kwh(f.pv), 'home_kwh', plants.shown_kwh(f.load),
           'import_kwh', plants.shown_kwh(f.imp), 'independence_pct', coalesce(r.independence, 0), 'saved_rand', r.saved,
           'currency', c.currency,
           'export_kwh', coalesce(plants.shown_kwh(f.exp), 0),
           'earned_rand', case when c.tariff_export > 0 then plants.shown_money(coalesce(plants.shown_kwh(f.exp), 0) * c.tariff_export) end,
           'show_export', coalesce((select s.show_export from public.plant_config s where s.plant_id = p_plant), false),
           'unit', plants.shown_unit(array[f.pv, f.load, f.imp]),
           -- the one unit the email's energy tiles share with Exported counted, as the app's
           -- (plants.now_figures); unit above stays for the function deployed before this
           'unit_all', plants.shown_unit(array[f.pv, f.load, f.imp, f.exp]),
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
    left join lateral (select g.tariff_import, g.tariff_export, g.currency from public.plant_cfg(p_plant) g) c on true
    cross join lateral plants.day_ratios(f.load, f.imp, c.tariff_import) r
$function$;

commit;
