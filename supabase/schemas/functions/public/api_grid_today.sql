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
    select z.id, extract(epoch from coalesce(p_date, (now() at time zone z.tz)::date)::timestamp at time zone z.tz)::bigint as t0,
           least(extract(epoch from (coalesce(p_date, (now() at time zone z.tz)::date) + 1)::timestamp at time zone z.tz)::bigint,
                 extract(epoch from now())::bigint + 60) as t1
      from z
  ),
  m as (
    select g.ts, g.present
      from lo, private.grid_minutes(lo.id, lo.t0, lo.t1) g
  ),
  v as (
    select ((r.ts - lo.t0) / 300)::int as b,
           avg(r.grid_volt_v) filter (where public.grid_live(r.grid_volt_v)) as volt
      from lo join public.readings r on r.plant_id = lo.id and r.ts >= lo.t0 and r.ts < lo.t1
     group by 1
    union all
    -- past 31 days the minutes are rolled up: the 5-minute rows' voltage (SOLAR-783). A slot with
    -- a dead minute has its average pulled down: its live top stands in
    select ((f.ts - lo.t0) / 300)::int,
           avg(case when public.grid_live(f.grid_volt_v_min) then f.grid_volt_v_avg else f.grid_volt_v_max end)
             filter (where public.grid_live(f.grid_volt_v_max))
      from lo join public.readings_5m f on f.plant_id = lo.id and f.ts >= lo.t0 and f.ts < lo.t1
     where lo.t0 < extract(epoch from now())::bigint - 30 * 86400
       and not exists (select 1 from public.readings r where r.plant_id = lo.id and r.ts >= f.ts and r.ts < f.ts + 300)
     group by 1
  ),
  o as (
    select ((m.ts - lo.t0) / 300)::int as b, bool_or(not m.present) as off
      from m, lo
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
    'offMinutes', (select count(*) from m where not m.present),
    -- the off 5-minute slots as runs [first, last], the server's (SOLAR-818): the page draws them as given
    'offRuns', coalesce((select jsonb_agg(jsonb_build_array(q.a, q.z) order by q.a)
                           from (select min(r.b) as a, max(r.b) as z
                                   from (select o.b, o.b - row_number() over (order by o.b) as k from o where o.off) r
                                  group by r.k) q), '[]'::jsonb),
    'asOf', extract(epoch from now())::bigint                                    -- 0167
  )
$function$;
