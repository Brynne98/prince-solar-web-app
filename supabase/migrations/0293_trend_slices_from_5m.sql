-- SOLAR-708: the trends' matching day 31 days back (a month after a 31-day month) is past what
-- agg_minute and readings keep (31 days). Its coverage and sums now come from the minute rows
-- where they are and the five-minute rows where they are gone, five minutes at a time, under
-- the same 90% rule. Today's slice reads through the same helper.
begin;
set local lock_timeout = '5s';

-- A slice of a plant's day [p_lo, p_cut] (epoch seconds), each five minutes from the minute rows
-- where they are, else from the five-minute row the rollup left (agg_minute and readings keep 31
-- days; agg_5m and readings_5m keep the rest). A five-minute row the slice's end cuts through
-- counts for the minutes inside it.
create function plants.slice_energy(p_plant bigint, p_lo bigint, p_cut bigint,
                                    out pv double precision, out load double precision, out imp double precision)
  language sql stable security definer set search_path to '' as $$
  with m as (
    select a.ts - a.ts % 300 as b, sum(a.pv_w)::double precision as pv, sum(a.load_w)::double precision as load,
           sum(greatest(a.grid_w, 0))::double precision as imp
      from public.agg_minute a where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut group by 1),
  f as (
    select f.pv_w_avg * f.n * k.k as pv, f.load_w_avg * f.n * k.k as load, f.grid_in_w_avg * f.n * k.k as imp
      from public.agg_5m f
      cross join lateral (select least(1.0, (p_cut - f.ts + 60) / 300.0) as k) k
     where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut
       and not exists (select 1 from m where m.b = f.ts))
  select coalesce(sum(x.pv), 0) / 60000.0, coalesce(sum(x.load), 0) / 60000.0, coalesce(sum(x.imp), 0) / 60000.0
    from (select m.pv, m.load, m.imp from m union all select f.pv, f.load, f.imp from f) x
$$;

-- Minutes of a slice per known inverter: its own readings plus the brand's refilled minutes
-- (invhistory, plantfeed), from the minute rows or the five-minute rows as above
create function plants.slice_coverage(p_plant bigint, p_lo bigint, p_cut bigint)
returns table(sn text, n double precision)
  language sql stable security definer set search_path to '' as $$
  with rec as (
    select coalesce(sum(greatest(coalesce(m.n, 0), coalesce(f.n, 0))), 0) as n
      from (select a.ts - a.ts % 300 as b, count(*)::double precision as n from public.agg_minute a
             where a.plant_id = p_plant and a.ts >= p_lo and a.ts <= p_cut and a.source in ('plantfeed', 'invhistory')
             group by 1) m
      full join (select f.ts as b, (f.n - f.n_poller) * least(1.0, (p_cut - f.ts + 60) / 300.0) as n from public.agg_5m f
                  where f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) f on f.b = m.b)
  select i.sn, own.n + rec.n
    from plants.inverter_info i
    cross join rec
    cross join lateral (
      select coalesce(sum(greatest(coalesce(m.n, 0), coalesce(f.n, 0))), 0) as n
        from (select r.ts - r.ts % 300 as b, count(*)::double precision as n from public.readings r
               where r.sn = i.sn and r.plant_id = p_plant and r.ts >= p_lo and r.ts <= p_cut group by 1) m
        full join (select f.ts as b, coalesce(f.n, 0) * least(1.0, (p_cut - f.ts + 60) / 300.0) as n from public.readings_5m f
                    where f.sn = i.sn and f.plant_id = p_plant and f.ts >= p_lo and f.ts <= p_cut) f on f.b = m.b) own
   where i.plant_id = p_plant
$$;
revoke all on function plants.slice_energy(bigint, bigint, bigint) from public, anon, authenticated;
revoke all on function plants.slice_coverage(bigint, bigint, bigint) from public, anon, authenticated;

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
  cur record; prv record; tdy record; mat record; ok boolean;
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

    -- coverage of the matching day: every known inverter's minutes plus the brand's refilled ones,
    -- from the minute rows or, where they are gone (kept 31 days), the five-minute rows (SOLAR-708)
    select coalesce(bool_and(c.n >= 0.9 * w), false) into ok from plants.slice_coverage(p_plant, a_lo, a_cut) c;
    -- the finished days before it need figures too
    if ok and pa > ps then
      ok := (select count(*) from public._plant_day_energy(p_plant, ps, pa - 1) e where e.pv_kwh is not null) >= pa - ps;
    end if;
    if not ok then out := out || jsonb_build_object(k, jsonb_build_object('none', true)); continue; end if;

    -- today so far and the matching day's slice, each from the rows that are kept
    select * into tdy from plants.slice_energy(p_plant, lo, now_s);
    select * into mat from plants.slice_energy(p_plant, a_lo, a_cut);
    select coalesce(sum(e.pv_kwh), 0) + tdy.pv as pv, coalesce(sum(e.load_kwh), 0) + tdy.load as load,
           coalesce(sum(e.imp_kwh), 0) + tdy.imp as imp
      into cur from public._plant_day_energy(p_plant, cs, d - 1) e where cs < d;
    select coalesce(sum(e.pv_kwh), 0) + mat.pv as pv, coalesce(sum(e.load_kwh), 0) + mat.load as load,
           coalesce(sum(e.imp_kwh), 0) + mat.imp as imp
      into prv from public._plant_day_energy(p_plant, ps, pa - 1) e where ps < pa;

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

commit;
