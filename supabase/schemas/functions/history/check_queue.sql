CREATE OR REPLACE FUNCTION history.check_queue(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- Every read plant's last 14 days: a day with a hole in its minutes or in its blocks (SOLAR-790,
-- history.block_gap) is queued for the day step, which fills both; so is yesterday when its
-- temperatures are missing (one call per inverter). Up to 10 minutes ago, from the plant's first
-- minute (history.floor_ts). SOLAR-813: one pass for all plants, the minutes counted in one scan per
-- plant (a count per plant-day took 3 ms each and timed the check out at 8 s). The plant's first
-- minute bounds the window, and no minute is older (history.floor_ts), so a quarter hour cut by it counts whole.
-- A whole past day found with every minute is remembered (history.minute_days, by its exact bounds, so a
-- changed time zone counts again) and not counted again:
-- its minutes are kept 31 days and only a history delete takes them (which clears it too).
declare
  now_ts bigint := extract(epoch from p_at)::bigint;
  hi_all bigint := ((extract(epoch from p_at)::bigint - 600) / 60) * 60;
  queued int; given_up int;
begin
  update history.days x set status = 'given_up', note = 'left the 14-day window', closed_at = p_at,
                            claim = null, claimed_until = null
   where x.status = 'queued' and x.why in ('gap', 'check')
     and x.day < (p_at at time zone plants.tz(x.plant))::date - 13
     and (x.claimed_until is null or x.claimed_until <= p_at);
  get diagnostics given_up = row_count;
  with pz as materialized (
    select r.p, plants.tz(r.p) as tz, (p_at at time zone plants.tz(r.p))::date as today, history.floor_ts(r.p) as fl
      from (select distinct x.plant as p from billing.reading_routes(p_at) x) r),
  pd as materialized (
    select pz.p, pz.tz, g.d,
           greatest(public.day_start_epoch_tz(g.d, pz.tz), (ceil(pz.fl / 60.0) * 60)::bigint) as lo,
           least(public.day_start_epoch_tz(g.d + 1, pz.tz), hi_all) as hi
      from pz cross join lateral (select pz.today - x as d from generate_series(0, 13) x) g
     where pz.fl is not null),
  -- the minutes per quarter hour, one scan per plant (every zone's day starts on a quarter hour;
  -- none before the first minute, none counted after 10 minutes ago), then per plant-day
  todo as materialized (
    select pd.* from pd
     where pd.hi > pd.lo and not exists (select 1 from history.minute_days m where m.plant_id = pd.p and m.day_start = pd.lo and m.day_end = pd.hi)),
  q as (
    -- each plant's own range (a join let the planner read the whole table)
    select t.p, x.qh, x.n
      from (select todo.p, min(todo.lo) as lo, max(todo.hi) as hi from todo group by 1) t
     cross join lateral (
       select a.ts / 900 as qh, count(*) as n from public.agg_minute a
        where a.plant_id = t.p and a.ts >= t.lo and a.ts < t.hi and a.source <> 'poller_partial' and a.ts % 60 = 0
        group by 1) x),
  cnt as (
    select todo.p, todo.d, todo.lo, todo.hi, coalesce(sum(q.n), 0) as have
      from todo left join q on q.p = todo.p and q.qh * 900 >= todo.lo - todo.lo % 900 and q.qh * 900 < todo.hi
     group by 1, 2, 3, 4),
  ok as (
    -- a whole past day with every minute
    insert into history.minute_days (plant_id, day_start, day_end)
    select cnt.p, cnt.lo, cnt.hi from cnt join pd on pd.p = cnt.p and pd.d = cnt.d
     where cnt.have >= (cnt.hi - cnt.lo) / 60 and cnt.lo = public.day_start_epoch_tz(cnt.d, pd.tz)
       and cnt.hi = public.day_start_epoch_tz(cnt.d + 1, pd.tz)
    on conflict do nothing),
  due as (
    select pd.p, pd.d from pd left join cnt on cnt.p = pd.p and cnt.d = pd.d
     where pd.hi > pd.lo and (coalesce(cnt.have, (pd.hi - pd.lo) / 60) < (pd.hi - pd.lo) / 60 or history.block_gap(pd.p, pd.d, p_at))
    union
    -- yesterday's temperatures: the same day step brings them (one call per inverter, SOLAR-790)
    select pz.p, pz.today - 1 from pz where pz.fl is not null and not history.has_extras(pz.p, pz.today - 1)),
  ins as (
    insert into history.days (plant, day, kind, why, due_at)
    -- newest day first per plant, as history.start queues (one lock order: no deadlock between them)
    select due.p, due.d, 'minutes', 'check', p_at from due order by 1, 2 desc
    on conflict (plant, day, kind) where status = 'queued' do nothing)
  select count(*) into queued from due;
  -- out of the 14 days
  delete from history.minute_days m where m.day_end < now_ts - 15 * 86400;
  perform history.clean(p_at);
  return jsonb_build_object('minute_days', queued, 'given_up', given_up);
end $function$;
