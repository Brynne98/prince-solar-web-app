CREATE OR REPLACE FUNCTION plants.inverter_counters(p_plant bigint, p_from bigint, p_to bigint DEFAULT NULL::bigint)
 RETURNS TABLE(chg double precision, dischg double precision, life double precision[])
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
#variable_conflict use_column
begin
  -- SOLAR-742: plpgsql with one generic plan, so a run of builds plans it once (as a SQL function
  -- its three lookups were planned over the 39 day tables at every call, ~25 ms a build)
  return query
  -- SOLAR-789: the inverters' own kWh counters, summed per inverter, never netted across them
  -- (parallel inverters can charge and discharge at once; a sum of plant minutes nets that away).
  --   chg, dischg  today's battery in and out: each inverter's newest row since p_from (the plant's
  --                midnight), as the brand's day rows sum them, so today matches the finished days;
  --                null unless every inverter has a row today (a partial sum is worse than the minutes');
  --                p_to: a past day's end, for that day's (plants.day_figures, SOLAR-715): then no life
  --   life         lifetime pv, load, imp, exp, chg, dischg: each inverter's newest row however old,
  --                grid x the CT scale (q_grid_feed_scale); null unless every inverter has one
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select coalesce(t.c, t5.c) as c, coalesce(t.d, t5.d) as d, coalesce(l.pv, o.pv, f.pv) as pv, coalesce(l.ld, o.ld, f.ld) as ld, coalesce(l.imp, o.imp, f.imp) as imp,
           coalesce(l.ex, o.ex, f.ex) as ex, coalesce(l.lc, o.lc, f.lc) as lc, coalesce(l.lx, o.lx, f.lx) as lx
      from inv
      left join lateral (
        select r.batt_chg_today_kwh as c, r.batt_dischg_today_kwh as d from public.readings r
         where r.sn = inv.sn and r.plant_id = p_plant and r.ts >= p_from and r.ts < coalesce(p_to, 9223372036854775807)
           and r.batt_chg_today_kwh is not null and r.batt_dischg_today_kwh is not null
         order by r.ts desc limit 1) t on true
      -- a past day (p_to) past the 8 days of minutes: its lifetime battery counters' rise over the day, from
      -- its blocks (the last block with the counters in the day's last hour, less the last one in the hour
      -- before the day): the day's counter at its end, as the brand counts it (SOLAR-790 plan 2)
      left join lateral (
        select round((z.lc::float8 - y.lc::float8)::numeric, 1)::float8 as c, round((z.lx::float8 - y.lx::float8)::numeric, 1)::float8 as d
          from (select b.batt_chg_total as lc, b.batt_dis_total as lx from plants.inverter_5m b
                 where t.c is null and p_to is not null and b.plant_id = p_plant and b.sn = inv.sn
                   and b.ts >= p_to - 3600 and b.ts < p_to and b.batt_chg_total is not null and b.batt_dis_total is not null
                 order by b.ts desc limit 1) z,
               (select b.batt_chg_total as lc, b.batt_dis_total as lx from plants.inverter_5m b
                 where t.c is null and p_to is not null and b.plant_id = p_plant and b.sn = inv.sn
                   and b.ts >= p_from - 3600 and b.ts < p_from and b.batt_chg_total is not null and b.batt_dis_total is not null
                 order by b.ts desc limit 1) y
         where z.lc >= y.lc and z.lx >= y.lx) t5 on true
      -- the newest row: today's (the usual case opens today's rows only), else however old, asked
      -- only when today has none
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings r
         where p_to is null and r.sn = inv.sn and r.plant_id = p_plant and r.pv_total_kwh is not null and r.ts >= p_from
         order by r.ts desc limit 1) l on true
      left join lateral (
        select r.pv_total_kwh as pv, r.load_total_kwh as ld, r.grid_import_total_kwh as imp, r.grid_export_total_kwh as ex,
               r.batt_chg_total_kwh as lc, r.batt_dischg_total_kwh as lx
          from public.readings r
         where p_to is null and l.pv is null and r.sn = inv.sn and r.plant_id = p_plant and r.pv_total_kwh is not null and r.ts < p_from
         order by r.ts desc limit 1) o on true
      -- past the 8 days of minutes, its newest block with the counters (SOLAR-790 plan 2)
      left join lateral (
        select r.pv_total as pv, r.load_total as ld, r.grid_in_total as imp, r.grid_out_total as ex,
               r.batt_chg_total as lc, r.batt_dis_total as lx
          from plants.inverter_5m r
         where p_to is null and l.pv is null and o.pv is null and r.plant_id = p_plant and r.sn = inv.sn and r.pv_total is not null
         order by r.ts desc limit 1) f on true
  ),
  -- each figure only when every inverter has it: a partial sum is worse than the brand's rows
  s as (
    select count(*) as n,
           case when count(x.c) = count(*) then sum(x.c) end as c, case when count(x.d) = count(*) then sum(x.d) end as d,
           case when count(x.pv) = count(*) then sum(x.pv) end as pv, case when count(x.ld) = count(*) then sum(x.ld) end as ld,
           case when count(x.imp) = count(*) then sum(x.imp) end as imp, case when count(x.ex) = count(*) then sum(x.ex) end as ex,
           case when count(x.lc) = count(*) then sum(x.lc) end as lc, case when count(x.lx) = count(*) then sum(x.lx) end as lx
      from x)
  select s.c, s.d,
         case when s.n > 0 and s.pv is not null then
           array[s.pv, s.ld, s.imp * coalesce(g.k, 1), s.ex * coalesce(g.k, 1), s.lc, s.lx] end
    from s
    -- grid x the CT scale (the one rule, q_grid_feed_scale), asked only when there is a lifetime grid to scale
    left join lateral (select public.q_grid_feed_scale(p_plant) as k where s.imp is not null or s.ex is not null) g on true;
end
$function$;
