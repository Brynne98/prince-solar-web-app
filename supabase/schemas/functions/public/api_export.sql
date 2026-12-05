CREATE OR REPLACE FUNCTION public.api_export(p_from date, p_to date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  pid bigint := public.my_plant(p_plant);
  tz  text;
  lo  bigint;
  hi  bigint;
  body text;
begin
  if pid is null then
    raise exception 'no plant' using errcode = '42501';
  end if;
  if p_from is null or p_to is null or p_to < p_from then
    raise exception 'bad range' using errcode = '22023';
  end if;
  if p_to - p_from > 365 then
    raise exception 'range too long' using errcode = '22023';
  end if;

  tz := public.plant_tz(pid);
  lo := public.day_start_epoch_tz(p_from, tz);
  hi := public.day_start_epoch_tz(p_to + 1, tz);

  -- SOLAR-808: one row per 5-minute block, read as every figure reads them (plants.block_rows, the
  -- plant's grid from plants.plant_5m), so the kWh columns add up to the app's figures. Watts: the
  -- block's average while read (each inverter over the seconds it covered, the inverters added).
  with r as (
    select b.ts, b.sn, b.covered_s, b.pv_wh, b.load_wh, b.chg_wh, b.dis_wh
      from plants.block_rows(pid, lo, hi) b where b.covered_s > 0
  ),
  i as (
    select r.ts, sum(r.pv_wh) as pv, sum(r.load_wh) as home, sum(r.chg_wh) as chg, sum(r.dis_wh) as dis,
           sum(r.pv_wh * 3600.0 / r.covered_s) as pv_w, sum(r.load_wh * 3600.0 / r.covered_s) as home_w,
           sum(r.chg_wh * 3600.0 / r.covered_s) as chg_w, sum(r.dis_wh * 3600.0 / r.covered_s) as dis_w,
           avg(k.soc_last) as soc
      from r join plants.inverter_5m k on k.plant_id = pid and k.ts = r.ts and k.sn = r.sn
     group by r.ts
  ),
  g as (
    select g.ts, g.bought_wh as grid, g.bought_wh * 3600.0 / g.covered_s as grid_w
      from plants.plant_5m g where g.plant_id = pid and g.ts >= lo and g.ts < hi and g.covered_s > 0
  ),
  x as (
    select coalesce(i.ts, g.ts) as ts, i.pv, i.home, g.grid, i.chg, i.dis,
           i.pv_w, i.home_w, g.grid_w, i.chg_w, i.dis_w, i.soc
      from i full join g on g.ts = i.ts
  )
  select string_agg(
           -- not concat_ws: it drops a null and shifts the columns left
           to_char(public.local_ts_tz(x.ts, tz), 'YYYY-MM-DD HH24:MI')
             || ',' || coalesce(round(x.pv_w::numeric)::text, '')   || ',' || coalesce(round(x.pv::numeric / 1000, 3)::text, '')
             || ',' || coalesce(round(x.home_w::numeric)::text, '') || ',' || coalesce(round(x.home::numeric / 1000, 3)::text, '')
             || ',' || coalesce(round(x.grid_w::numeric)::text, '') || ',' || coalesce(round(x.grid::numeric / 1000, 3)::text, '')
             || ',' || coalesce(round(x.chg_w::numeric)::text, '')  || ',' || coalesce(round(x.chg::numeric / 1000, 3)::text, '')
             || ',' || coalesce(round(x.dis_w::numeric)::text, '')  || ',' || coalesce(round(x.dis::numeric / 1000, 3)::text, '')
             || ',' || coalesce(round(x.soc::numeric)::text, ''),
           e'\n' order by x.ts)
    into body
    from x;

  return 'Time,Solar (W),Solar (kWh),Home (W),Home (kWh),From grid (W),From grid (kWh),'
         || 'Battery charging (W),Battery charging (kWh),Battery discharging (W),Battery discharging (kWh),Battery (%)'
         || e'\n' || coalesce(body || e'\n', '');
end $function$;
