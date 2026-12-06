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
