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
    -- the off 5-minute slots as runs [first, last], the server's (SOLAR-818): the page draws them as given
    'offRuns', coalesce((select jsonb_agg(jsonb_build_array(q.a, q.z) order by q.a)
                           from (select min(r.b) as a, max(r.b) as z
                                   from (select o.b, o.b - row_number() over (order by o.b) as k from o where o.off) r
                                  group by r.k) q), '[]'::jsonb),
    'asOf', extract(epoch from now())::bigint                                    -- 0167
  )
$function$;
