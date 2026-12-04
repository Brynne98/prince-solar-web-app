-- SOLAR-788: small reading fixes from the 4 Dec audit (the database part).
--   public.q_grid_feed_scale: counts the plant's inverters from its inverter list and finds the
--     CT inverter by each one's newest reading, however old (was: readings of the last 3 days).
--     A first link (totals queued before any reading) or a slave quiet for 3 days dropped the
--     x inverters rule to x1, storing past months' Bought/Sold at half on a parallel plant.
--     Scale = inverters read / those with a grid counter. A parallel plant with no CT inverter read
--     yet gives null: the totals step waits for one.
--   public.battery_banks_detect: pairs each row with the other inverter's nearest row within
--     150 s, not the same second, so two 5-minute uploaders on different minutes pair.
-- Read time only; no stored row changes. Going back: both functions in their last migration.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.q_grid_feed_scale(p_plant bigint)
 RETURNS double precision
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- the plant's inverters from its inverter list, each by its newest reading, however old (the last
  -- 2 days first, so the usual call opens 2 days of rows): a slave quiet for days still counts.
  -- Scale = inverters read / those with a grid counter; a parallel plant with no CT inverter read
  -- yet (a new link, or only the slave so far) gives null and the totals step waits for one
  with inv as (select i.sn from public.plant_inverters(p_plant) i),
  x as (
    select coalesce(
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
                 and r.ts > extract(epoch from now())::bigint - 2 * 86400 order by r.ts desc limit 1),
             (select r.grid_import_total_kwh from public.readings r
               where r.sn = inv.sn and r.plant_id = p_plant and r.grid_import_total_kwh is not null
               order by r.ts desc limit 1)) as imp
      from inv
  ),
  n as (select count(*) as inv, count(x.imp) filter (where x.imp > 0) as ct, count(x.imp) as seen from x)
  select case when inv <= 1 then 1
              when ct > 0 then seen::double precision / ct
              when seen < inv then null   -- the unread one may hold the CT
              else 1 end
    from n
$function$;

CREATE OR REPLACE FUNCTION public.battery_banks_detect(p_plant bigint, p_dry boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  cur      text;
  n_pairs  bigint;
  p_close  double precision;
  p_apart  double precision;
  detected text;
begin
  select battery_banks into cur from public.plant_config where plant_id = p_plant;

  with r as (
    select ts, sn, batt_soc as soc, batt_voltage_v as v
      from public.readings
     where plant_id = p_plant
       and ts > extract(epoch from now())::bigint - 86400
       and not carried
       and batt_soc between 1 and 100
  ),
  -- each row against the other inverter's nearest row within 150 s, not the same second: two
  -- 5-minute uploaders on different minutes never share one (SOLAR-788)
  sns as (select distinct sn from r),
  p as (
    select abs(a.soc - b.soc) as ds, abs(a.v - b.v) as dv
      from r a
      join sns o on o.sn > a.sn
      cross join lateral (
        select x.batt_soc as soc, x.batt_voltage_v as v
          from public.readings x
         where x.sn = o.sn and x.plant_id = p_plant and x.ts between a.ts - 150 and a.ts + 150
           and not x.carried and x.batt_soc between 1 and 100
         order by abs(x.ts - a.ts), x.ts
         limit 1) b
  )
  select count(*),
         avg((ds <= 2 and coalesce(dv, 0) <= 1)::int),
         avg((ds > 5)::int)
    into n_pairs, p_close, p_apart
    from p;

  if n_pairs < 60 then
    return jsonb_build_object('plant', p_plant, 'pairs', n_pairs, 'decided', false);
  end if;
  if p_close >= 0.95 then detected := 'shared';
  elsif p_apart >= 0.20 then detected := 'per-inverter';
  else
    return jsonb_build_object('plant', p_plant, 'pairs', n_pairs, 'close', round(p_close::numeric, 3),
                              'apart', round(p_apart::numeric, 3), 'decided', false, 'reason', 'unclear');
  end if;

  if not p_dry and detected is distinct from cur then
    update public.plant_config set battery_banks = detected where plant_id = p_plant;
  end if;

  return jsonb_build_object('plant', p_plant, 'detected', detected, 'was', cur, 'pairs', n_pairs,
                            'close', round(p_close::numeric, 3), 'apart', round(p_apart::numeric, 3),
                            'decided', true, 'dry', p_dry);
end $function$;

commit;
