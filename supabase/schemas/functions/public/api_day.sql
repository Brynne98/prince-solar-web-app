CREATE OR REPLACE FUNCTION public.api_day(p_date date DEFAULT NULL::date, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- The day graph (SOLAR-717): everything one day's screens show, today's when no date. One read
  -- of the day (q_day_agg): the 5-minute slots and each slot's top minute, so a peak is the day's
  -- top minute, the earliest of equals. One array per series, one value a slot from 00:00 (null:
  -- nothing read); today's end at its newest slot. batt: + the house is using it. est: the slots
  -- only the brand's cloud filled. figures: a past day's row (public.day_row); none for today.
  -- flows: a past day with no row, its flows from its readings (public.day_flows, SOLAR-794).
  with pl as (select public.my_plant(p_plant) as id),
  pz as (select public.plant_tz((select id from pl)) as tz),
  d as (select coalesce(p_date, public.today_tz((select tz from pz))) as day),
  a as materialized (
    select split_part(q.hm, ':', 1)::int * 12 + split_part(q.hm, ':', 2)::int / 5 as k, q.*
      from public.q_day_agg((select id from pl), (select day from d), null, true) q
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
  , fr as materialized (select public.day_row((select id from pl), (select day from d)) as f)
  select jsonb_build_object('date', (select day from d)::text, 'figures', (select f from fr))
         || case when (select f from fr) is null and (select c from n) > 0 and (select day from d) < public.today_tz((select tz from pz))
                 then jsonb_strip_nulls(jsonb_build_object('flows', public.day_flows((select id from pl), (select day from d))))
                 else '{}' end
         || case when (select c from n) = 0 then jsonb_build_object('approx', true)
            else jsonb_build_object(
              'peak', (select coalesce(jsonb_object_agg(pk.key, jsonb_build_object('w', pk.v -> 0,
                         'time', to_char(public.local_ts_tz((pk.v ->> 1)::bigint, (select tz from pz)), 'HH24:MI'))), '{}'::jsonb)
                         from pk where pk.v is not null))
              || (select jsonb_build_object(
                   'pv', jsonb_agg(case when s.row_n is not null then coalesce(s.pv_w, 0) end order by s.i),
                   'load', jsonb_agg(case when s.row_n is not null then coalesce(s.load_w, 0) end order by s.i),
                   'batt', jsonb_agg(case when s.row_n is not null then -coalesce(s.batt_w, 0) end order by s.i),
                   'grid', jsonb_agg(case when s.row_n is not null then coalesce(s.grid_w, 0) end order by s.i),
                   'soc', jsonb_agg(case when s.row_n is not null then s.soc end order by s.i),
                   'est', coalesce(jsonb_agg(s.i order by s.i) filter (where s.feed_n > 0 and s.feed_n >= s.row_n), '[]'::jsonb))
                 from s)
            end
$function$;
