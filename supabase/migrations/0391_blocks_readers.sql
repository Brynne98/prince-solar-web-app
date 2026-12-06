-- SOLAR-790 step 3: the day graph (api_day), the day lists (api_data_days, api_plant_days) and the
-- Grid screen's day band (api_grid_today) read the 5-minute blocks, through one slot reader
-- (plants.block_slots, over plants.block_rows, which now also gives live_s and soc_last). Slots by the
-- local clock (a repeated hour keeps its first pass). A slot without a top moment (history summed
-- into blocks) gives its average as its peak. api_grid_today no longer reads public.readings_5m: it
-- had no row at any summed block's time on production (6 Dec: 0 of 50,745).
-- public.api_db_stats and public.q_stats had no caller: dropped.
drop function plants.block_rows(bigint, bigint, bigint);
CREATE OR REPLACE FUNCTION plants.block_rows(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, sn text, covered_s smallint, pv_wh real, load_wh real, chg_wh real, dis_wh real, live_s smallint, soc_last real)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790: the one read of a plant's inverter blocks that start in [p_from, p_to), as every figure
  -- counts them. A block of history stored summed (sn = '') stands for the plant's whole 5 minutes
  -- while it is there; the inverters' own blocks at that time wait (plants.blocks_build drops the
  -- summed block once every inverter covers as much). Battery in (chg) and out (dis): an inverter's
  -- block by the plant's sign setting; a summed block is stored "+ = charging" whatever the setting.
  -- live_s: the seconds read live (the rest the brand's history); soc_last: the block's last charge.
  -- No search_path and no security definer, so the callers' queries take it in
  select b.ts, b.sn, b.covered_s, b.pv_wh, b.load_wh,
         case when b.sn <> '' and o.pos_out then b.batt_neg_wh else b.batt_pos_wh end,
         case when b.sn <> '' and o.pos_out then b.batt_pos_wh else b.batt_neg_wh end,
         b.live_s, b.soc_last
    from plants.inverter_5m b,
         (select coalesce((select s.batt_positive_means from plants.settings s where s.plant_id = p_plant), 'discharging') = 'discharging' as pos_out) o
   where b.plant_id = p_plant and b.ts >= p_from and b.ts < p_to
     and (b.sn = '' or not exists (select 1 from plants.inverter_5m x where x.plant_id = p_plant and x.ts = b.ts and x.sn = ''))
$function$;

CREATE OR REPLACE FUNCTION plants.block_slots(p_plant bigint, p_from bigint, p_to bigint)
 RETURNS TABLE(ts bigint, pv_w double precision, load_w double precision, batt_w double precision, grid_w double precision, soc double precision, est boolean, pv_max real, pv_max_ts bigint, load_max real, load_max_ts bigint, grid_max real, grid_max_ts bigint)
 LANGUAGE sql
 STABLE
AS $function$
  -- SOLAR-790 step 3: a plant's 5-minute slots that start in [p_from, p_to), as the day graph and the
  -- CSV show them, from the blocks (plants.block_rows, the one read). Each inverter's watts are its
  -- average over the seconds its block covers, the plant's their sum; battery + = charging. The grid
  -- from the plant's net grid (plants.plant_5m), as the figures. soc: the inverters' last charges'
  -- mean. est: no second of the slot read live (the brand's history only). The peaks: the slot's top
  -- moment with every inverter known, and when (plants.plant_5m); a slot without one (history summed
  -- into blocks) its average, at its start. A slot with nothing covered is not returned.
  -- No search_path and no security definer, so the callers' queries take it in
  with b as (
    select b.ts, sum(b.pv_wh * 3600.0 / b.covered_s) as pv_w, sum(b.load_wh * 3600.0 / b.covered_s) as load_w,
           sum((coalesce(b.chg_wh, 0) - coalesce(b.dis_wh, 0)) * 3600.0 / b.covered_s)
             filter (where b.chg_wh is not null or b.dis_wh is not null) as batt_w,
           avg(b.soc_last) as soc, coalesce(sum(b.live_s), 0) = 0 as est
      from plants.block_rows(p_plant, p_from, p_to) b
     where b.covered_s > 0
     group by b.ts
  )
  select b.ts, b.pv_w, b.load_w, b.batt_w,
         (g.bought_wh - g.sold_wh) * 3600.0 / nullif(g.covered_s, 0), b.soc, b.est,
         coalesce(g.pv_max_w, b.pv_w::real), b.ts + case when g.pv_max_w is not null then g.pv_max_s else 0 end,
         coalesce(g.load_max_w, b.load_w::real), b.ts + case when g.load_max_w is not null then g.load_max_s else 0 end,
         coalesce(g.grid_max_w, ((g.bought_wh - g.sold_wh) * 3600.0 / nullif(g.covered_s, 0))::real),
         b.ts + case when g.grid_max_w is not null then g.grid_max_s else 0 end
    from b left join plants.plant_5m g on g.plant_id = p_plant and g.ts = b.ts
$function$;

CREATE OR REPLACE FUNCTION public.api_day(p_date date DEFAULT NULL::date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- The day graph (SOLAR-717): everything one day's screens show, today's when no date. One read
  -- of the day's 5-minute blocks (plants.block_slots, SOLAR-790 step 3): each slot and its top
  -- moment, so a peak is the day's top moment, the earliest of equals. Definer: the blocks are not
  -- the caller's to read; my_plant is the check. One array per series, one value a slot from 00:00 (null:
  -- nothing read); today's end at its newest slot. batt: + the house is using it. est: the slots
  -- only the brand's cloud filled. split: a past day's Where it went as every card shows it
  -- (public.where_it_went, SOLAR-800); none for today (the plant's answer has today's).
  with pl as (select public.my_plant(p_plant) as id),
  pz as (select public.plant_tz((select id from pl)) as tz),
  d as (select coalesce(p_date, public.today_tz((select tz from pz))) as day),
  bd as (select public.day_start_epoch_tz((select day from d), (select tz from pz)) as lo,
                public.day_start_epoch_tz((select day from d) + 1, (select tz from pz)) as hi),
  -- a slot by the local clock, as the graph's 288 (SOLAR-794): a clock change's lost hour is empty;
  -- a repeated hour keeps its first pass
  a as materialized (
    select distinct on (k) * from (
      select (extract(hour from lt) * 12 + extract(minute from lt)::int / 5)::int as k, q.ts,
             round(q.pv_w::numeric) as pv_w, round(q.load_w::numeric) as load_w,
             round(q.batt_w::numeric) as batt_w, round(q.grid_w::numeric) as grid_w, round(q.soc::numeric) as soc, q.est,
             q.pv_max, q.pv_max_ts, q.load_max, q.load_max_ts, q.grid_max, q.grid_max_ts
        from bd, plants.block_slots((select id from pl), bd.lo, bd.hi) q,
             lateral (select public.local_ts_tz(q.ts, (select tz from pz)) as lt) l) x
     order by k, ts
  ),
  n as (select count(*) as c,
               case when (select day from d) = public.today_tz((select tz from pz)) then coalesce(max(k), 0) else 287 end as lb
          from a),
  s as (select g.i, a.* from n, generate_series(0, n.lb) as g(i) left join a on a.k = g.i),
  pk as (
    select 'pv' as key, (select jsonb_build_array(round(pv_max), pv_max_ts) from a where pv_max is not null order by pv_max desc, pv_max_ts limit 1) as v
    union all
    select 'load', (select jsonb_build_array(round(load_max), load_max_ts) from a where load_max is not null order by load_max desc, load_max_ts limit 1)
    union all
    select 'grid', (select jsonb_build_array(round(grid_max), grid_max_ts) from a where grid_max is not null order by grid_max desc, grid_max_ts limit 1)
  )
  select jsonb_build_object('date', (select day from d)::text, 'split', public.where_it_went((select id from pl), (select day from d)))
         || case when (select c from n) = 0 then jsonb_build_object('approx', true)
            else jsonb_build_object(
              'peak', (select coalesce(jsonb_object_agg(pk.key, jsonb_build_object('w', pk.v -> 0,
                         'time', to_char(public.local_ts_tz((pk.v ->> 1)::bigint, (select tz from pz)), 'HH24:MI'))), '{}'::jsonb)
                         from pk where pk.v is not null))
              || (select jsonb_build_object(
                   'pv', jsonb_agg(case when s.k is not null then coalesce(s.pv_w, 0) end order by s.i),
                   'load', jsonb_agg(case when s.k is not null then coalesce(s.load_w, 0) end order by s.i),
                   'batt', jsonb_agg(case when s.k is not null then -coalesce(s.batt_w, 0) end order by s.i),
                   'grid', jsonb_agg(case when s.k is not null then coalesce(s.grid_w, 0) end order by s.i),
                   'soc', jsonb_agg(case when s.k is not null then s.soc end order by s.i),
                   'est', coalesce(jsonb_agg(s.i order by s.i) filter (where s.est), '[]'::jsonb))
                 from s)
            end
$function$;

CREATE OR REPLACE FUNCTION public.api_data_days(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  tz as (select public.plant_tz((select id from pl)) as tz),
  -- the 5-minute blocks with something covered (SOLAR-790 step 3)
  b as (select distinct k.ts / 300 as k from plants.inverter_5m k where k.plant_id = (select id from pl) and k.covered_s > 0),
  days as (
    select distinct public.local_ts_tz(b.k * 300, (select tz from tz))::date as d from b
  )
  select coalesce(jsonb_agg(to_char(d, 'YYYY-MM-DD') order by d), '[]'::jsonb) from days
$function$;

CREATE OR REPLACE FUNCTION public.api_plant_days(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  -- plant and day bounds as variables: planned with fixed values, the
  -- (plant_id, ts) keys are used rather than a walk of the ts index
  v_plant bigint := public.my_plant(p_plant);
  v_tz    text   := public.plant_tz(v_plant);
  v_today date   := public.today_tz(v_tz);
  v_lo    bigint := public.day_start_epoch_tz(v_today - 60, v_tz);
  v_days  bigint;
begin
  -- the 5-minute blocks with something covered (SOLAR-790 step 3)
  if exists (select 1 from plants.inverter_5m k where k.plant_id = v_plant and k.ts < v_lo and k.covered_s > 0) then
    return jsonb_build_object('days', 61);
  end if;
  select count(*) into v_days
    from generate_series(0, 60) g(i)
   where exists (select 1 from plants.inverter_5m k
                  where k.plant_id = v_plant and k.covered_s > 0
                    and k.ts >= public.day_start_epoch_tz(v_today - g.i, v_tz)
                    and k.ts <  public.day_start_epoch_tz(v_today - g.i + 1, v_tz));
  return jsonb_build_object('days', v_days);
end $function$;

CREATE OR REPLACE FUNCTION public.api_grid_today(p_plant bigint DEFAULT NULL::bigint, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with p as (select public.my_plant(p_plant) as id),
  z as (
    select p.id, plants.tz(p.id) as tz
      from p
  ),
  lo as (
    select z.id, z.tz, extract(epoch from coalesce(p_date, (now() at time zone z.tz)::date)::timestamp at time zone z.tz)::bigint as t0,
           least(extract(epoch from (coalesce(p_date, (now() at time zone z.tz)::date) + 1)::timestamp at time zone z.tz)::bigint,
                 extract(epoch from now())::bigint + 60) as t1
      from z
  ),
  -- the day's 5-minute blocks (SOLAR-790 step 3): the plant's grid off seconds (plants.plant_5m, the
  -- grid rule's minutes as built) and its inverters' grid voltage (history summed into blocks has
  -- none). A block with a dead moment has its average pulled down: its live top stands in. A bucket
  -- by the local clock, as the day graph's slots (public.api_day): a repeated hour shares them
  o as (
    select x.b, bool_or(x.grid_off_s > 0) as off, sum(x.grid_off_s) as grid_off_s from (
      select (extract(hour from l.lt) * 12 + extract(minute from l.lt)::int / 5)::int as b, g.grid_off_s
        from lo join plants.plant_5m g on g.plant_id = lo.id and g.ts >= lo.t0 and g.ts < lo.t1
             cross join lateral (select public.local_ts_tz(g.ts, lo.tz) as lt) l
       where g.voted_s > 0) x
     group by x.b
  ),
  v as (
    select (extract(hour from l.lt) * 12 + extract(minute from l.lt)::int / 5)::int as b,
           avg(case when public.grid_live(k.grid_v_min) then k.grid_v_avg else k.grid_v_max end)
             filter (where public.grid_live(k.grid_v_max)) as volt
      from lo join plants.inverter_5m k on k.plant_id = lo.id and k.ts >= lo.t0 and k.ts < lo.t1
           cross join lateral (select public.local_ts_tz(k.ts, lo.tz) as lt) l
     group by 1
  )
  select jsonb_build_object(
    'buckets', coalesce((
      select jsonb_agg(jsonb_build_object(
               'i', coalesce(v.b, o.b),
               'v', round(v.volt::numeric, 1),
               'off', coalesce(o.off, false))
             order by coalesce(v.b, o.b))
        from v full join o on o.b = v.b), '[]'::jsonb),
    'offMinutes', (select round(coalesce(sum(o.grid_off_s), 0) / 60.0) from o),
    'asOf', extract(epoch from now())::bigint                                    -- 0167
  )
$function$;

drop function public.api_db_stats(bigint);
drop function public.q_stats(bigint);
