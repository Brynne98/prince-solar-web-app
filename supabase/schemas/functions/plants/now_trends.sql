CREATE OR REPLACE FUNCTION plants.now_trends(p_plant bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- D4: so far this period against the same slice of the one before, up to the same plant minute.
-- Shown only when the matching day has 90% of its minutes up to now from every inverter (and the
-- finished days before it have figures); else "none". kWh in place of % at 200% or more.
declare
  tz text := plants.tz(p_plant);
  now_s bigint := extract(epoch from p_at)::bigint;
  d date := (p_at at time zone tz)::date;
  lo bigint := public.day_start_epoch_tz(d, tz);
  cut_s bigint := now_s - lo;
  rate double precision := (select c.tariff_import from public.plant_config c where c.plant_id = p_plant);
  k text;
  cs date; ps date; pa date;
  a_lo bigint; a_cut bigint; w int;
  cur record; prv record; ok boolean;
  out jsonb := '{}'::jsonb;
  fig jsonb;
begin
  foreach k in array array['today', 'week', 'month', 'year'] loop
    cs := case k when 'today' then d when 'week' then date_trunc('week', d)::date
                 when 'month' then date_trunc('month', d)::date else date_trunc('year', d)::date end;
    -- the matching day, and the start of the period before
    pa := case k when 'today' then d - 1 when 'week' then d - 7
                 when 'month' then case when extract(day from (d - interval '1 month'))::int = extract(day from d)::int
                                        then (d - interval '1 month')::date end
                 else case when extract(day from (d - interval '1 year'))::int = extract(day from d)::int
                           then (d - interval '1 year')::date end end;
    ps := case k when 'today' then d - 1 when 'week' then cs - 7
                 when 'month' then (cs - interval '1 month')::date else (cs - interval '1 year')::date end;
    if pa is null then out := out || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;
    a_lo := public.day_start_epoch_tz(pa, tz);
    a_cut := a_lo + cut_s;
    w := (cut_s / 60)::int + 1;

    -- coverage of the matching day: every known inverter's minutes plus the brand's refilled ones
    select coalesce(bool_and(n.n + rec.n >= 0.9 * w), false) into ok
      from plants.inverter_info i
      cross join lateral (select count(*) as n from public.readings r
                           where r.sn = i.sn and r.plant_id = p_plant and r.ts >= a_lo and r.ts <= a_cut) n
      cross join lateral (select count(*) as n from public.agg_minute a
                           where a.plant_id = p_plant and a.ts >= a_lo and a.ts <= a_cut and a.source in ('plantfeed', 'invhistory')) rec
     where i.plant_id = p_plant;
    -- the finished days before it need figures too
    if ok and pa > ps then
      ok := (select count(*) from public._plant_day_energy(p_plant, ps, pa - 1) e where e.pv_kwh is not null) >= pa - ps;
    end if;
    if not ok then out := out || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;

    select coalesce(sum(e.pv_kwh), 0) as pv, coalesce(sum(e.load_kwh), 0) as load, coalesce(sum(e.imp_kwh), 0) as imp
      into cur from (
        select e.pv_kwh, e.load_kwh, e.imp_kwh from public._plant_day_energy(p_plant, cs, d - 1) e where cs < d
        union all
        select sum(a.pv_w) / 60000.0, sum(a.load_w) / 60000.0, sum(greatest(a.grid_w, 0)) / 60000.0
          from public.agg_minute a where a.plant_id = p_plant and a.ts >= lo and a.ts <= now_s) e;
    select coalesce(sum(e.pv_kwh), 0) as pv, coalesce(sum(e.load_kwh), 0) as load, coalesce(sum(e.imp_kwh), 0) as imp
      into prv from (
        select e.pv_kwh, e.load_kwh, e.imp_kwh from public._plant_day_energy(p_plant, ps, pa - 1) e where ps < pa
        union all
        select sum(a.pv_w) / 60000.0, sum(a.load_w) / 60000.0, sum(greatest(a.grid_w, 0)) / 60000.0
          from public.agg_minute a where a.plant_id = p_plant and a.ts >= a_lo and a.ts <= a_cut) e;

    fig := jsonb_build_object(
      'pv', plants.now_change(cur.pv, prv.pv),
      'load', plants.now_change(cur.load, prv.load),
      'imp', plants.now_change(cur.imp, prv.imp),
      'saved', case when rate > 0 then plants.now_change(greatest(cur.load - cur.imp, 0) * rate,
                                                         greatest(prv.load - prv.imp, 0) * rate) end,
      -- Independence: the change in its % (never "pts")
      'independence', case when cur.load > 0 and prv.load > 0 then jsonb_build_object('as', 'pct', 'pct',
                        round((least(100, greatest(0, 100 * (1 - cur.imp / cur.load)))
                             - least(100, greatest(0, 100 * (1 - prv.imp / prv.load))))::numeric, 1)) end);
    out := out || jsonb_build_object(k, fig);
  end loop;
  return out;
end $function$;
