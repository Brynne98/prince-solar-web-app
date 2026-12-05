-- SOLAR-813 (2): history.check_queue checks one plant-day at a time inside a time budget (p_budget,
-- default 4 s) and keeps each day as found. The 22:06 UTC run on 5 Dec, like the 16:06 one, was
-- cancelled at the caller's 8 s limit: reading each plant's 14 days of minutes at once took ~0.5 s a
-- plant cold, and a cancelled pass lost every remembered day. Days not reached are counted in 'left'
-- for the next run. A locked row is waited on 0.5 s at most, then left. Days already queued are skipped.
-- history.build_day clears the remembered days within 2 days of the day it builds.
-- The signature changed, so the old one goes first (public.history_jobs calls it with no arguments).
drop function if exists history.check_queue(timestamptz);

-- a remembered day now also means no block gap, over 7 days old (0382 remembered whole minutes only): count again
delete from history.minute_days;

CREATE OR REPLACE FUNCTION history.check_queue(p_at timestamp with time zone DEFAULT now(), p_budget interval DEFAULT '00:00:04'::interval)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- Every read plant's last 14 days: a day with a hole in its minutes or in its blocks (SOLAR-790,
-- history.block_gap) is queued for the day step, which fills both; so is yesterday when its
-- temperatures are missing (one call per inverter). Up to 10 minutes ago, from the plant's first
-- minute (history.floor_ts), which bounds the window: no minute is older, so a quarter hour cut by it counts whole.
-- A whole past day over 7 days old found with every minute and no block gap is remembered
-- (history.minute_days, by its exact bounds, so a changed time zone counts again) and not checked again:
-- its minutes are kept 31 days and only a history delete takes them (which clears it too); its blocks
-- only gain once the raw readings' 7 days are past.
-- SOLAR-813 (2): the days are checked one at a time, newest first per plant, each queued or remembered as
-- it is found, and the check stops after p_budget: the caller's 8 s statement limit cancelled the whole
-- pass (and so every remembered day with it) while the first run had all 14 days of every plant to
-- check. What is left is checked by the next run. left: the days not reached (or whose row was locked).
-- A day already queued is not checked: the day step fills it. Plants come in an order that changes every
-- hour, so with many plants a cut run doesn't leave the same ones out every time.
declare
  t0 timestamptz := clock_timestamp();
  now_ts bigint := extract(epoch from p_at)::bigint;
  hi_all bigint := ((extract(epoch from p_at)::bigint - 600) / 60) * 60;
  lt text := current_setting('lock_timeout'); queued int := 0; given_up int := 0; cur bigint; can_keep boolean; n_left int := 0; n_done int := 0; dd record; gap boolean; have bigint;
begin
  -- a lock held by a day step or history.start is waited on 0.5 s at most, then that day is left for
  -- the next run: a wait must not run the pass into the caller's 8 s limit (which loses all of it)
  perform set_config('lock_timeout', '500ms', true);
  for dd in
    with pz as materialized (
      select r.p, plants.tz(r.p) as tz, (p_at at time zone plants.tz(r.p))::date as today, history.floor_ts(r.p) as fl
        from (select distinct x.plant as p from billing.reading_routes(p_at) x) r),
    pd as materialized (
      select pz.p, pz.tz, g.d, pz.today,
             greatest(public.day_start_epoch_tz(g.d, pz.tz), (ceil(pz.fl / 60.0) * 60)::bigint) as lo,
             least(public.day_start_epoch_tz(g.d + 1, pz.tz), hi_all) as hi
        from pz cross join lateral (select pz.today - x as d from generate_series(0, 13) x) g
       where pz.fl is not null),
    todo as materialized (
      select pd.* from pd
       where pd.hi > pd.lo and not exists (select 1 from history.minute_days m where m.plant_id = pd.p and m.day_start = pd.lo and m.day_end = pd.hi)
         -- a day already queued is not checked again: the day step fills it
         and not exists (select 1 from history.days q where q.plant = pd.p and q.day = pd.d and q.kind = 'minutes' and q.status = 'queued'))
    select todo.p, todo.d, todo.lo, todo.hi,
           -- a whole past day (not cut by the first minute or by now)
           todo.lo = public.day_start_epoch_tz(todo.d, todo.tz) and todo.hi = public.day_start_epoch_tz(todo.d + 1, todo.tz)
           -- and out of the raw readings' 7 days, where a rebuild may only add to its blocks (plants.blocks_build):
           -- inside them a rebuild can shorten them (a changed hold), so the day is checked again each run
           and todo.hi <= now_ts - 7 * 86400 as whole,
           todo.d = todo.today - 1 as yday
      from todo
     -- plants in an order that changes every hour, so with many plants a cut run never leaves the same
     -- ones out each time; newest day first per plant, as history.start queues (one lock order: no deadlock)
     order by md5(todo.p::text || ':' || (now_ts / 3600)::text), todo.p, todo.d desc
  loop
    -- at least one day a run, so a slow start never stops all progress
    if n_done > 0 and clock_timestamp() - t0 > p_budget then n_left := n_left + 1; continue; end if;
    n_done := n_done + 1;
    -- a day step building this plant's blocks (history.build_day) clears its marks when done: a mark
    -- judged on the old blocks must not land after that, so a plant being built is not marked this run
    if cur is distinct from dd.p then
      cur := dd.p;
      can_keep := pg_try_advisory_xact_lock(hashtext('history.minute_days'), hashtext(dd.p::text));
    end if;
    -- the day's minutes (every zone's day starts on a quarter hour; a quarter hour cut by the first
    -- minute or by 10 minutes ago counts whole): one index range a day, inside the budget (a plant's
    -- 14 days read at once took ~0.5 s a plant on production, before any day was kept)
    select count(*) into have from public.agg_minute a
     where a.plant_id = dd.p and a.ts >= dd.lo - dd.lo % 900 and a.ts < (dd.hi + 899) / 900 * 900
       and a.source <> 'poller_partial' and a.ts % 60 = 0;
    gap := have < (dd.hi - dd.lo) / 60 or history.block_gap(dd.p, dd.d, p_at)
           -- yesterday's temperatures: the same day step brings them (one call per inverter, SOLAR-790)
           or (dd.yday and not history.has_extras(dd.p, dd.d));
    begin
      if gap then
        insert into history.days (plant, day, kind, why, due_at) values (dd.p, dd.d, 'minutes', 'check', p_at)
        on conflict (plant, day, kind) where status = 'queued' do nothing;
        queued := queued + 1;
      elsif dd.whole and can_keep then
        insert into history.minute_days (plant_id, day_start, day_end) values (dd.p, dd.lo, dd.hi) on conflict do nothing;
      end if;
    exception when lock_not_available then n_left := n_left + 1;
    end;
  end loop;
  -- house-keeping only while time is left (a run cut by its budget leaves it to the next), each lock
  -- waited on 0.1 s at most: past the 8 s limit the whole run is lost
  perform set_config('lock_timeout', '100ms', true);
  if clock_timestamp() - t0 < p_budget + interval '1 s' then
  -- after the queueing, so this pass takes its locks newest day first, as history.start does (an old
  -- day locked first could deadlock with a start queueing yesterday)
  begin
    update history.days x set status = 'given_up', note = 'left the 14-day window', closed_at = p_at,
                              claim = null, claimed_until = null
     where x.status = 'queued' and x.why in ('gap', 'check')
       and x.day < (p_at at time zone plants.tz(x.plant))::date - 13
       and (x.claimed_until is null or x.claimed_until <= p_at);
    get diagnostics given_up = row_count;
  exception when lock_not_available then given_up := 0;
  end;
  end if;
  if clock_timestamp() - t0 < p_budget + interval '1 s' then
  begin
    -- out of the 14 days
    delete from history.minute_days m where m.day_end < now_ts - 15 * 86400;
    perform history.clean(p_at);
  exception when lock_not_available then null;
  end;
  end if;
  perform set_config('lock_timeout', lt, true);
  return jsonb_build_object('minute_days', queued, 'given_up', given_up, 'left', n_left);
end $function$;

CREATE OR REPLACE FUNCTION history.build_day(p_id bigint, p_claim uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '5s'
 SET statement_timeout TO '30s'
AS $function$
-- SOLAR-790: a day step's blocks, once its inverters' samples are banked (history.bank_extras): the
-- plant's whole day rebuilt from the raw readings and samples, by the one builder. Returns the
-- inverter blocks written.
declare
  pl bigint := history.held('day', p_id, p_claim, p_at);
  d date := (select x.day from history.days x where x.id = p_id);
  tz text := plants.tz(pl);
begin
  -- SOLAR-813 (2): days within 2 of it are checked again (history.check_queue): an inverter's new blocks
  -- here make it count on them (history.block_gap). The lock waits for a check that is judging this
  -- plant's days on the old blocks, so its marks land before this delete, not after it
  perform pg_advisory_xact_lock(hashtext('history.minute_days'), hashtext(pl::text));
  delete from history.minute_days m
   where m.plant_id = pl and m.day_end > public.day_start_epoch_tz(d - 2, tz) and m.day_start < public.day_start_epoch_tz(d + 3, tz);
  return plants.blocks_build(pl, public.day_start_epoch_tz(d, tz), public.day_start_epoch_tz(d + 1, tz));
end $function$;

revoke all on function history.check_queue(timestamptz, interval) from public, anon, authenticated;
grant execute on function history.check_queue(timestamptz, interval) to service_role;
