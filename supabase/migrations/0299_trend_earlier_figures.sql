-- SOLAR-713: each trend carries what it compares with, so an Overview card's (?) can say it
-- ("Last week up to Mon 21:23: 34.0 kWh"). Trends are worked out every 5 minutes and the figures
-- every minute, so the app cannot take the earlier figure from the shown one less the change.
--   prev  the earlier figure (kWh, money or Independence %), beside pct and delta
--   cut   where the matching slice ends, epoch seconds
--   why   'no-day' on a none with no such day before (31 Oct has no 31 Sep)
-- The stored answers pick these up at their next 5-minute refresh.
begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION plants.now_change(p_cur double precision, p_prev double precision)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- D4: % change, or the kWh (or money) change when the % is 200 or more or the base was 0;
  -- prev: the earlier figure (SOLAR-713)
  select case
    when p_prev = 0 and p_cur = 0 then jsonb_build_object('as', 'pct', 'pct', 0, 'delta', 0)
    when p_prev = 0 or abs((p_cur - p_prev) / p_prev) >= 2
      then jsonb_build_object('as', 'delta', 'pct', case when p_prev <> 0 then round((100 * (p_cur - p_prev) / p_prev)::numeric, 1) end,
                              'delta', round((p_cur - p_prev)::numeric, 2))
    else jsonb_build_object('as', 'pct', 'pct', round((100 * (p_cur - p_prev) / p_prev)::numeric, 1),
                            'delta', round((p_cur - p_prev)::numeric, 2)) end
  || jsonb_build_object('prev', round(p_prev::numeric, 2))
$function$;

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
    -- no such day before (31 Oct has no 31 Sep): 'why' tells the card's (?) (SOLAR-713)
    if pa is null then out := out || jsonb_build_object(k, jsonb_build_object('none', true, 'why', 'no-day')); continue; end if;
    a_lo := public.day_start_epoch_tz(pa, tz);
    -- never past the matching day's end (a day 23 h long at a clock change)
    a_cut := least(a_lo + cut_s, public.day_start_epoch_tz(pa + 1, tz) - 1);
    w := ((a_cut - a_lo) / 60)::int + 1;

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

    -- cut: where the matching slice ends (epoch s), for the card's (?): elapsed time from midnight,
    -- so at a clock change it is not the same clock time (SOLAR-713)
    fig := jsonb_build_object(
      'cut', a_cut,
      'pv', plants.now_change(cur.pv, prv.pv),
      'load', plants.now_change(cur.load, prv.load),
      'imp', plants.now_change(cur.imp, prv.imp),
      'saved', case when rate > 0 then plants.now_change(greatest(cur.load - cur.imp, 0) * rate,
                                                         greatest(prv.load - prv.imp, 0) * rate) end,
      -- Independence: the change in its % (never "pts")
      'independence', case when cur.load > 0 and prv.load > 0 then jsonb_build_object('as', 'pct', 'pct',
                        round((least(100, greatest(0, 100 * (1 - cur.imp / cur.load)))
                             - least(100, greatest(0, 100 * (1 - prv.imp / prv.load))))::numeric, 1),
                        'prev', round(least(100, greatest(0, 100 * (1 - prv.imp / prv.load)))::numeric, 1)) end);
    out := out || jsonb_build_object(k, fig);
  end loop;
  return out;
end $function$;

commit;
