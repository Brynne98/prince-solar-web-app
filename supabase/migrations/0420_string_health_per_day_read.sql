-- SOLAR-852: api_string_health reads each day's string blocks by the key, not one read of all 15 days
-- held and gone through once a day (spilled to disk on a big plant: 2.2 s cold on 495944)
begin;

CREATE OR REPLACE FUNCTION public.api_string_health(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with pl as (select public.my_plant(p_plant) as id),
  z as (select public.plant_tz((select id from pl)) as tz),
  t as (
    select public.day_start_epoch_tz(public.today_tz((select tz from z)), (select tz from z)) as t0,
           extract(epoch from now())::bigint as nw
  ),
  w as (select greatest((select nw from t) - (select t0 from t), 60) as len),
  days as (
    select g as k, public.day_start_epoch_tz(public.today_tz((select tz from z)) - g, (select tz from z)) as d0
      from generate_series(0, 14) g
  ),
  used as (
    select b.sn, b.no
      from plants.string_5m b
     where b.plant_id = (select id from pl)
       and b.ts >= (select d0 from days where k = 14)
       and b.max_w >= 50
     group by b.sn, b.no
  ),
  s as (
    -- each day's kWh to the same time of day as now, from the 5-minute blocks (SOLAR-790): a past
    -- day's block that time falls in counts for its part up to it, as today's open block does.
    -- Each day reads its own blocks by the key (offset 0 keeps the lateral a per-day read): one read
    -- of all 15 days held for every day spilled to disk on a big plant, 2.2 s cold (SOLAR-852)
    -- summed as numeric (exact in any order, so the read's plan can never move the last digits), then
    -- rounded to a millionth of a Wh: a block's leftover float digits can't tip 0.05 kWh below the check's floor
    select d.k, b.sn, b.no, trim_scale(round(sum((b.wh * case when d.k = 0 then 1.0 else least(1.0, (d.d0 + (select len from w) - b.ts) / 300.0) end)::numeric) * 0.001, 9)) as kwh
      from days d
      cross join lateral (select x.sn, x.no, x.ts, x.wh from plants.string_5m x
                           where x.plant_id = (select id from pl) and x.ts >= d.d0 and x.ts < d.d0 + (select len from w)
                          offset 0) b
      join used u on u.sn = b.sn and u.no = b.no
     group by d.k, b.sn, b.no
  ),
  tot as (
    select k, sn, kwh,
           sum(kwh) over (partition by k, sn) as inv_kwh,
           sum(kwh) over (partition by k) as plant_kwh,
           no
      from s
  ),
  shares as (
    select k, sn, no, kwh, plant_kwh,
           case when inv_kwh > 0 then kwh / inv_kwh end as inv_share,
           case when plant_kwh > 0 then kwh / plant_kwh end as plant_share
      from tot
  ),
  usual as (
    select sn, no, avg(inv_share) as inv_share, avg(plant_share) as plant_share
      from shares
     where k between 1 and 14 and plant_kwh > 1
     group by sn, no
  ),
  hist as (
    select count(distinct k) as n from shares where k between 1 and 14 and plant_kwh > 1
  ),
  batt as (
    select r.sn, max(r.batt_soc) >= 98 as full
      from public.readings r
     where r.plant_id = (select id from pl) and r.ts >= (select t0 from t)
     group by r.sn
  ),
  last as (
    select st.sn, max(st.ts) as ts
      from public.strings st
     where st.plant_id = (select id from pl) and st.ts >= (select t0 from t)
     group by st.sn
  ),
  inv as (
    select u.sn,
           jsonb_agg(jsonb_build_object(
             'no', u.no,
             'todayKwh', coalesce(td.kwh, 0)::numeric,   -- whole, rounded once where shown (SOLAR-802)
             'todayInvShare', round(td.inv_share::numeric, 4),
             'todayPlantShare', round(td.plant_share::numeric, 4),
             'usualInvShare', round(us.inv_share::numeric, 4),
             'usualPlantShare', round(us.plant_share::numeric, 4),
             -- stopped right now: the alert step's dead string (the "Panels stopped" mail), since when;
             -- one back while the rest of its group is still out (clear_at) is not
             'deadSince', da.dead_since) order by u.no) as strings
      from used u
      left join shares td on td.k = 0 and td.sn = u.sn and td.no = u.no
      left join usual us on us.sn = u.sn and us.no = u.no
      left join private.string_alert_state da on da.plant_id = (select id from pl) and da.sn = u.sn and da.no = u.no and da.dead and da.clear_at is null
     group by u.sn
  ),
  -- a string still stopped with no power in the 15 days: shown, added after the check so it never
  -- changes what the others are compared with (SOLAR-805)
  gone as (
    select da.sn, jsonb_agg(jsonb_build_object('no', da.no, 'todayKwh', 0, 'deadSince', da.dead_since) order by da.no) as strings
      from private.string_alert_state da
     where da.plant_id = (select id from pl) and da.dead and da.clear_at is null
       and not exists (select 1 from used u where u.sn = da.sn and u.no = da.no)
     group by da.sn
  ),
  chk as (
  -- the check itself: plants.string_check (SOLAR-794); the inverters not reporting and night are
  -- the plant's answer's, as the page shows them (SOLAR-817): of the inverters the page lists (a
  -- reading in 2 days, api_inverters), one the answer does not name yet is not reporting, as on the page
  select plants.string_check(jsonb_build_object(
    -- the plant's day the figures are for: a page past midnight does not show yesterday's (SOLAR-802)
    'day', public.today_tz((select tz from z))::text,
    'silent', coalesce((select jsonb_agg(i.sn order by i.sn) from plants.inverter_info i
                         left join plants.now n on n.plant = i.plant_id
                        where i.plant_id = (select id from pl)
                          and coalesce(n.answer->'inverters'->i.sn->>'state', 'not_reporting') = 'not_reporting'
                          and exists (select 1 from public.readings r where r.sn = i.sn and r.plant_id = i.plant_id
                                         and r.ts > (select nw from t) - 2 * 86400)), '[]'::jsonb),
    'night', (select (n.answer->>'night')::boolean from plants.now n where n.plant = (select id from pl)),
    'historyDays', (select n from hist),
    'todayKwh', coalesce((select max(plant_kwh) from shares where k = 0), 0)::numeric,   -- unrounded: usualKwh is a share of it (SOLAR-802)
    'inverters', coalesce((select jsonb_agg(jsonb_build_object(
        'sn', i.sn,
        'battFull', coalesce(b.full, false),
        'lastTs', l.ts,
        'strings', i.strings) order by i.sn)
      from inv i left join batt b on b.sn = i.sn left join last l on l.sn = i.sn), '[]'::jsonb))) as r
  )
  select case when not exists (select 1 from gone) then c.r
              else c.r || jsonb_build_object('inverters', (
                select jsonb_agg(case when e.v is null then jsonb_build_object('sn', g.sn, 'strings', g.strings)
                                      when g.sn is null then e.v
                                      else e.v || jsonb_build_object('strings', (e.v->'strings') || g.strings) end
                                 order by coalesce(e.v->>'sn', g.sn))
                  from (select v from jsonb_array_elements(c.r->'inverters') v) e
                  full join gone g on g.sn = e.v->>'sn')) end
    from chk c
$function$;

commit;
