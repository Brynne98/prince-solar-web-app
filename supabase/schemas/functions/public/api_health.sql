CREATE OR REPLACE FUNCTION public.api_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- the caller's right to the plant, checked once whatever rows there are (public.my_plant raises)
  with p as materialized (select public.my_plant(p_plant) as id where p_plant is not null),
  s as (
    -- the last minute read (the raw readings, SOLAR-790 plan 3b); one plant's past their 8 days, its
    -- newest block read live's last minute. All plants' (stale or not) needs only the readings
    select coalesce((select max(r.ts) from public.readings r where p_plant is null or r.plant_id = (select id from p)),
                    (select max(k.ts) + 240 from plants.inverter_5m k
                      where k.plant_id = (select id from p) and k.sn <> '' and k.live_s > 0)) as last_ts
  ),
  a as (
    select s.last_ts,
           s.last_ts is null
           or (extract(epoch from now())::bigint - s.last_ts) > 900 as stale
      from s
  )
  select case when p_plant is null
    then jsonb_build_object('stale', a.stale)
    else jsonb_build_object(
      'lastTs', a.last_ts,
      'ageSeconds', case when a.last_ts is null then null
                         else extract(epoch from now())::bigint - a.last_ts end,
      'stale', a.stale,
      'expectedIntervalSeconds', 60,
      'scope', 'plant')
  end
  from a left join p on true
$function$;
