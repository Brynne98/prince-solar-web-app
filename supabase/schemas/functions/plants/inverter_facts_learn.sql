CREATE OR REPLACE FUNCTION plants.inverter_facts_learn(p_plant bigint)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-790: how long each inverter's reading is trusted: the 95th percentile of its own gaps
  -- between fresh uploads over the raw readings kept, plus a minute (a reading lands on the next
  -- minute's read); 360 s until 50 gaps are seen. Live and history apart. Gaps over an hour are
  -- outages, not the upload rhythm.
  with lv as (
    select x.sn, x.ts - lag(x.ts) over (partition by x.sn order by x.ts) as gap
      from (select r.sn, r.ts, r.device_time, lag(r.device_time) over (partition by r.sn order by r.ts) as prev_dt
              from public.readings r
             where r.plant_id = p_plant and r.ts >= extract(epoch from now())::bigint - 8 * 86400) x
     where x.device_time is null or x.device_time is distinct from x.prev_dt
  ),
  hv as (
    select h.sn, h.ts - lag(h.ts) over (partition by h.sn order by h.ts) as gap
      from public.inverter_history h
     where h.plant_id = p_plant and h.pv_w is not null
  ),
  l as (select sn, count(*)::int as n, percentile_cont(0.95) within group (order by gap) as p95
          from lv where gap > 0 and gap <= 3600 group by sn),
  h as (select sn, count(*)::int as n, percentile_cont(0.95) within group (order by gap) as p95
          from hv where gap > 0 and gap <= 3600 group by sn)
  insert into plants.inverter_facts (sn, plant_id, live_cap_s, live_gaps, hist_cap_s, hist_gaps, updated_at)
  select coalesce(l.sn, h.sn), p_plant,
         case when l.n >= 50 then ceil(l.p95)::int + 60 end, coalesce(l.n, 0),
         case when h.n >= 50 then ceil(h.p95)::int + 60 end, coalesce(h.n, 0), now()
    from l full join h on h.sn = l.sn
  on conflict (sn) do update set
    plant_id = excluded.plant_id,
    -- a count that dropped (raw readings aged out) keeps what was learned
    live_cap_s = case when excluded.live_gaps >= 50 then excluded.live_cap_s else plants.inverter_facts.live_cap_s end,
    live_gaps = greatest(excluded.live_gaps, plants.inverter_facts.live_gaps),
    hist_cap_s = case when excluded.hist_gaps >= 50 then excluded.hist_cap_s else plants.inverter_facts.hist_cap_s end,
    hist_gaps = greatest(excluded.hist_gaps, plants.inverter_facts.hist_gaps),
    updated_at = now()
$function$;
