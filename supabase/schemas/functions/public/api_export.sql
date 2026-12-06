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
  -- block's average while read (each inverter over the seconds it covered, the inverters added; a
  -- block with the plant feed's rest, SOLAR-811: its energy over the time it covers, as plants.block_slots).
  with r as (
    select b.ts, b.sn, nullif(b.covered_s, 0) as cs, b.covered_s, b.pv_wh::numeric as pv_wh, b.load_wh::numeric as load_wh,
           b.chg_wh::numeric as chg_wh, b.dis_wh::numeric as dis_wh, b.soc_last, b.rest
      from plants.block_rows(pid, lo, hi) b where b.covered_s > 0 or b.rest
  ),
  u as (
    select r.ts, case when bool_or(r.rest)
                      then nullif(least(300, coalesce(max(r.covered_s) filter (where not r.rest), 0)
                                             + coalesce(sum(r.covered_s) filter (where r.rest), 0)), 0) end as u
      from r group by r.ts
  ),
  i as (
    select r.ts, sum(r.pv_wh) as pv, sum(r.load_wh) as home, sum(r.chg_wh) as chg, sum(r.dis_wh) as dis,
           case when u.u is null then sum(r.pv_wh * 3600.0 / r.cs) else sum(r.pv_wh) * 3600.0 / u.u end as pv_w,
           case when u.u is null then sum(r.load_wh * 3600.0 / r.cs) else sum(r.load_wh) * 3600.0 / u.u end as home_w,
           case when u.u is null then sum(r.chg_wh * 3600.0 / r.cs) else sum(r.chg_wh) * 3600.0 / u.u end as chg_w,
           case when u.u is null then sum(r.dis_wh * 3600.0 / r.cs) else sum(r.dis_wh) * 3600.0 / u.u end as dis_w,
           coalesce(avg(r.soc_last) filter (where not r.rest), avg(r.soc_last)) as soc
      from r join u on u.ts = r.ts
     group by r.ts, u.u
  ),
  g as (
    select g.ts, g.bought_wh::numeric as grid, g.bought_wh::numeric * 3600 / g.covered_s as grid_w
      from plants.plant_5m g where g.plant_id = pid and g.ts >= lo and g.ts < hi and g.covered_s > 0
  ),
  j as (
    select coalesce(i.ts, g.ts) as ts, i.pv, i.home, g.grid, i.chg, i.dis,
           i.pv_w, i.home_w, g.grid_w, i.chg_w, i.dis_w, i.soc
      from i full join g on g.ts = i.ts
  ),
  -- each row's kWh is the step in the running total, rounded: any run of rows adds up to its own
  -- total within 0.0001 kWh, however long (rounding each row alone drifts over a year)
  c as (
    select j.*, round(sum(coalesce(j.pv, 0)) over w / 1000, 4) as c_pv, round(sum(coalesce(j.home, 0)) over w / 1000, 4) as c_home,
           round(sum(coalesce(j.grid, 0)) over w / 1000, 4) as c_grid, round(sum(coalesce(j.chg, 0)) over w / 1000, 4) as c_chg,
           round(sum(coalesce(j.dis, 0)) over w / 1000, 4) as c_dis
      from j window w as (order by j.ts)
  ),
  x as (
    select c.*, c.c_pv - coalesce(lag(c.c_pv) over w, 0) as k_pv, c.c_home - coalesce(lag(c.c_home) over w, 0) as k_home,
           c.c_grid - coalesce(lag(c.c_grid) over w, 0) as k_grid, c.c_chg - coalesce(lag(c.c_chg) over w, 0) as k_chg,
           c.c_dis - coalesce(lag(c.c_dis) over w, 0) as k_dis
      from c window w as (order by c.ts)
  )
  select string_agg(
           -- not concat_ws: it drops a null and shifts the columns left
           to_char(public.local_ts_tz(x.ts, tz), 'YYYY-MM-DD HH24:MI')
             || ',' || coalesce(round(x.pv_w::numeric)::text, '')   || ',' || case when x.pv is not null then x.k_pv::text else '' end
             || ',' || coalesce(round(x.home_w::numeric)::text, '') || ',' || case when x.home is not null then x.k_home::text else '' end
             || ',' || coalesce(round(x.grid_w::numeric)::text, '') || ',' || case when x.grid is not null then x.k_grid::text else '' end
             || ',' || coalesce(round(x.chg_w::numeric)::text, '')  || ',' || case when x.chg is not null then x.k_chg::text else '' end
             || ',' || coalesce(round(x.dis_w::numeric)::text, '')  || ',' || case when x.dis is not null then x.k_dis::text else '' end
             || ',' || coalesce(round(x.soc::numeric)::text, ''),
           e'\n' order by x.ts)
    into body
    from x;

  return 'Time,Solar (W),Solar (kWh),Home (W),Home (kWh),From grid (W),From grid (kWh),'
         || 'Battery charging (W),Battery charging (kWh),Battery discharging (W),Battery discharging (kWh),Battery (%)'
         || e'\n' || coalesce(body || e'\n', '');
end $function$;
