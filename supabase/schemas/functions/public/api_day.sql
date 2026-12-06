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
  -- nothing read); today's end at its newest slot. batt: + = charging, as every battery figure (SOLAR-821). est: the slots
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
                   'batt', jsonb_agg(case when s.k is not null then coalesce(s.batt_w, 0) end order by s.i),
                   'grid', jsonb_agg(case when s.k is not null then coalesce(s.grid_w, 0) end order by s.i),
                   'soc', jsonb_agg(case when s.k is not null then s.soc end order by s.i),
                   'est', coalesce(jsonb_agg(s.i order by s.i) filter (where s.est), '[]'::jsonb))
                 from s)
            end
$function$;
