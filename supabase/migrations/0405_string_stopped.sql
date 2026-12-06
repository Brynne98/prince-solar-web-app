-- SOLAR-805: a stopped string in the app. api_string_health gives each string's deadSince (the
-- alert step's dead string, the "Panels stopped" mail's, since when, still out; listed however long ago it last made power); plants.string_check gives
-- daysToGo (the app's "String checks start in N days"). "Less than usual" stays app-only: no new mail.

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
    -- day's block that time falls in counts for its part up to it, as today's open block does
    select d.k, b.sn, b.no, sum(b.wh * case when d.k = 0 then 1.0 else least(1.0, (d.d0 + (select len from w) - b.ts) / 300.0) end) / 1000.0 as kwh
      from days d
      join plants.string_5m b on b.plant_id = (select id from pl) and b.ts >= d.d0 and b.ts < d.d0 + (select len from w)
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

CREATE OR REPLACE FUNCTION plants.string_check(p jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-794: the string check (was the app's panelsVerdict), on api_string_health's figures as
  -- sent. Judged with 2+ strings, 7 days of history and 2 kWh today. An inverter with 2+ strings
  -- compares each string's share of it with usual, else its share of the plant. A string usually
  -- under 2% is not judged. Under 0.05 kWh today: made nothing; under two thirds of its usual share:
  -- low, except on a one-string inverter whose battery was full (it turns the panels down).
  -- Adds each string's alert (nothing, low or null), minDays, minKwh and check: none, single (one
  -- string), learning, dim (under minKwh today), alert, unchecked (no string judged: full
  -- batteries), ok. And the panels' state (SOLAR-817), from check, silent (the inverters not
  -- reporting, plants.now's) and night (plants.now's): none, silent, early or dull (dim by day or
  -- night), normal or resting (ok by day or night), else check.
  -- SOLAR-802: each string's usual kWh by now (usualKwh): its usual share of today's kWh of what it
  -- is compared with (its inverter, or the plant), the "Usually X by now" the app shows.
  with lim as (select 7 as min_days, 2 as min_kwh,
                      coalesce((p->>'historyDays')::int, 0) as hist, coalesce((p->>'todayKwh')::numeric, 0) as today),
  st as (
    select i.ord, i.v as inv, s.ord as sord, s.v as str,
           jsonb_array_length(i.v->'strings') >= 2 as multi,
           coalesce((i.v->>'battFull')::boolean, false) as full
      from jsonb_array_elements(coalesce(p->'inverters', '[]')) with ordinality i(v, ord),
           jsonb_array_elements(coalesce(i.v->'strings', '[]')) with ordinality s(v, ord)
  ),
  j as (
    select st.*, (st.str->>'todayKwh')::numeric as kwh,
           sum((st.str->>'todayKwh')::numeric) over (partition by st.ord) as inv_kwh,
           (st.str->>case when st.multi then 'usualInvShare' else 'usualPlantShare' end)::numeric as usual,
           (st.str->>case when st.multi then 'todayInvShare' else 'todayPlantShare' end)::numeric as tod,
           not st.multi and st.full as skip,
           (select count(*) from st) > 1 and l.hist >= l.min_days and l.today >= l.min_kwh as judged
      from st, lim l
  ),
  v as (
    select j.*, case when not j.judged or j.usual is null or j.usual < 0.02 then null
                     when j.kwh < 0.05 then 'nothing'
                     when not j.skip and j.tod is not null and j.tod / j.usual < 2.0 / 3 then 'low' end as alert,
           j.judged and j.usual >= 0.02 and not j.skip as compared
      from j
  )
  ,
  c as (
    select case when a.n = 0 then 'none' when a.n = 1 then 'single'
                when l.hist < l.min_days then 'learning'
                when l.today < l.min_kwh then 'dim'
                when a.alerts > 0 then 'alert'
                when a.compared = 0 and a.skipped > 0 then 'unchecked'
                else 'ok' end as v,
           jsonb_array_length(coalesce(p->'silent', '[]')) > 0 as silent,
           coalesce((p->>'night')::boolean, false) as night
      from (select count(*) as n, count(v.alert) as alerts, count(*) filter (where v.compared) as compared,
                   count(*) filter (where v.skip) as skipped from v) a, lim l
  )
  select p || jsonb_build_object(
    'minDays', l.min_days, 'minKwh', l.min_kwh,
    -- days of history still to come before strings are checked (SOLAR-805: was the app's sum)
    'daysToGo', greatest(0, l.min_days - l.hist),
    'check', c.v,
    'state', case when c.v = 'none' then 'none' when c.silent then 'silent'
                  when c.v = 'dim' then case when c.night then 'dull' else 'early' end
                  when c.v = 'ok' then case when c.night then 'resting' else 'normal' end
                  else c.v end,
    'silent', coalesce(p->'silent', '[]'), 'night', c.night,
    'inverters', coalesce((select jsonb_agg(x.inv || jsonb_build_object('strings', x.strings) order by x.ord)
        from (select v.ord, v.inv, jsonb_agg(v.str || jsonb_build_object('alert', v.alert,
                                     'usualKwh', v.usual * case when v.multi then v.inv_kwh else l.today end) order by v.sord) as strings
                from v group by v.ord, v.inv) x), p->'inverters', '[]'))
    from lim l, c
$function$;
