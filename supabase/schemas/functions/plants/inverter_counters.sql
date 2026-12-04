CREATE OR REPLACE FUNCTION plants.inverter_counters(p_plant bigint, p_from bigint)
 RETURNS TABLE(chg double precision, dischg double precision, life double precision[])
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-789: the inverters' own kWh counters, summed per inverter, never netted across them
  -- (parallel inverters can charge and discharge at once; a sum of plant minutes nets that away).
  --   chg, dischg  today's battery in and out: each inverter's newest row since p_from (the plant's
  --                midnight), as the brand's day rows sum them, so today matches the finished days;
  --                null unless every inverter has a row today (a partial sum is worse than the minutes')
  --   life         lifetime pv, load, imp, exp, chg, dischg: each inverter's newest row however old,
  --                grid x the CT scale (q_grid_feed_scale); null unless every inverter has one
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select t.c, t.d, l.pv, l.ld, l.imp, l.ex, l.lc, l.lx
      from inv
      left join lateral (
        select r.batt_chg_today_kwh as c, r.batt_dischg_today_kwh as d from public.readings r
         where r.sn = inv.sn and r.plant_id = p_plant and r.ts >= p_from
           and r.batt_chg_today_kwh is not null and r.batt_dischg_today_kwh is not null
         order by r.ts desc limit 1) t on true
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings r
         where r.sn = inv.sn and r.plant_id = p_plant and r.pv_total_kwh is not null
         order by r.ts desc limit 1) l on true
  )
  select case when count(x.c) = count(*) then sum(x.c) end, case when count(x.c) = count(*) then sum(x.d) end,
         case when count(*) > 0 and count(x.pv) = count(*) then
           array[sum(x.pv), sum(x.ld), sum(x.imp) * g.k, sum(x.ex) * g.k, sum(x.lc), sum(x.lx)] end
    from x, (select coalesce(public.q_grid_feed_scale(p_plant), 1) as k) g
   group by g.k
$function$;
