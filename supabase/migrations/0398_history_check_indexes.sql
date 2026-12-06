-- SOLAR-832: the history check (history.check_queue) reached ~20 of ~110 plant-days a run on production
-- and never remembered a whole day (history.minute_days empty). Each day it reads that day's minutes,
-- and history.block_gap reads the day's blocks and samples. The rows of one plant sit one to a page
-- (every plant's minute is written at the same time), and the filters (source, covered_s, pv_w) are
-- not in the indexes, so each read went to the table: a day's minutes, cold, read 767 pages and took
-- 1.6 s (6 Dec, 495944, 25 Nov); the same count from the index alone read 12 pages, 46 ms. block_gap's
-- search for the plant's first inverter block walked 4,908 to 10,939 index entries a call, every day.
-- These indexes answer the check's reads from the index alone. Built CONCURRENTLY, each on its own
-- (the CLI runs such a statement outside the file's transaction), so the poller's writes never wait.
-- A build cut short leaves an invalid index, which "if not exists" would then skip: the check at the end
-- fails the migration on it; drop that index (drop index concurrently <name>) and push again. The
-- builds that finished stay and are skipped on the next push.
-- check_queue: real plants before test (mock) plants, so a run cut by its budget reaches them first.
-- Going back: drop the four indexes; check_queue as 0390.

create index concurrently if not exists agg_minute_whole on public.agg_minute (plant_id, ts) where source <> 'poller_partial';
create index concurrently if not exists inverter_5m_plant_sn_ts on plants.inverter_5m (plant_id, sn, ts) include (covered_s);
create index concurrently if not exists inverter_5m_first_block on plants.inverter_5m (plant_id, ts) where sn <> '' and covered_s > 0;
create index concurrently if not exists inverter_history_pv on public.inverter_history (plant_id, ts) include (sn) where pv_w is not null;

do $$
begin
  -- each index valid, ready and on its own table
  if (select count(*) from pg_index x join pg_class c on c.oid = x.indexrelid
       where x.indisvalid and x.indisready
         and (c.oid, x.indrelid) in (('public.agg_minute_whole'::regclass, 'public.agg_minute'::regclass),
                                     ('plants.inverter_5m_plant_sn_ts'::regclass, 'plants.inverter_5m'::regclass),
                                     ('plants.inverter_5m_first_block'::regclass, 'plants.inverter_5m'::regclass),
                                     ('public.inverter_history_pv'::regclass, 'public.inverter_history'::regclass))) <> 4 then
    raise exception 'SOLAR-832: an index build did not finish (invalid or not ready); drop it concurrently and push again';
  end if;
end $$;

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
-- SOLAR-813 (2): the days are checked one at a time, newest first per plant, each remembered as found
-- (a day to queue is queued after the loop, SOLAR-815 below), and the check stops after p_budget: the caller's 8 s statement limit cancelled the whole
-- pass (and so every remembered day with it) while the first run had all 14 days of every plant to
-- check. What is left is checked by the next run. left: the days not reached (or whose row was locked).
-- A day already queued is not checked: the day step fills it. Plants come in an order that changes every
-- hour, so with many plants a cut run doesn't leave the same ones out every time.
declare
  t0 timestamptz := clock_timestamp();
  now_ts bigint := extract(epoch from p_at)::bigint;
  hi_all bigint := ((extract(epoch from p_at)::bigint - 600) / 60) * 60;
  lt text := current_setting('lock_timeout'); queued int := 0; given_up int := 0; cur bigint; can_keep boolean; n_left int := 0; n_done int := 0; dd record; gap boolean; have bigint;
  gp bigint[] := '{}'; gd date[] := '{}'; qr record; tried boolean := false;
begin
  -- a lock held by a day step or history.start is waited on 0.5 s at most, then that day is left for
  -- the next run: a wait must not run the pass into the caller's 8 s limit (which loses all of it)
  perform set_config('lock_timeout', '500ms', true);
  for dd in
    with pz as materialized (
      select r.p, plants.tz(r.p) as tz, (p_at at time zone plants.tz(r.p))::date as today, history.floor_ts(r.p) as fl,
             coalesce((select i.brand = 'mock' from plants.plant_info i where i.id = r.p), false) as mock
        from (select distinct x.plant as p from billing.reading_routes(p_at) x) r),
    pd as materialized (
      select pz.p, pz.tz, pz.mock, g.d, pz.today,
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
     -- real plants before test (mock) plants (SOLAR-832: at 04:06 on 6 Dec the four test plants came first
     -- and no real plant was reached); then plants in an order that changes every hour, so with many plants
     -- a cut run never leaves the same ones out each time; newest day first per plant
     order by todo.mock, md5(todo.p::text || ':' || (now_ts / 3600)::text), todo.p, todo.d desc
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
    if gap then
      -- queued after the loop, in the one lock order (below)
      gp := gp || dd.p; gd := gd || dd.d;
    elsif dd.whole and can_keep then
      insert into history.minute_days (plant_id, day_start, day_end) values (dd.p, dd.lo, dd.hi) on conflict do nothing;
    end if;
  end loop;
  -- SOLAR-815: the queue's rows are locked in one order by every writer: plant id up, then newest day
  -- first (history.start, history.gap_queue, billing.request_history), so two writers never each hold
  -- a row the other waits on. The days found above (in the hourly plant order) are queued here, and the
  -- days that left the 14-day window are given up, in that order. A row still locked after 0.5 s
  -- (queueing) or 0.1 s (giving up) is left for the next run, as is all of it past the budget + 2 s.
  for qr in
    select u.p, u.d, null::bigint as id from unnest(gp, gd) u(p, d)
    union all
    select x.plant, x.day, x.id from history.days x
     where clock_timestamp() - t0 < p_budget + interval '1 s'
       and x.status = 'queued' and x.why in ('gap', 'check')
       and x.day < (p_at at time zone plants.tz(x.plant))::date - 13
       and (x.claimed_until is null or x.claimed_until <= p_at)
     order by 1, 2 desc
  loop
    -- the first day found is always tried, so a slow check never stops all progress
    if clock_timestamp() - t0 > p_budget + interval '2 s' and not (qr.id is null and not tried) then
      if qr.id is null then n_left := n_left + 1; end if;
      continue;
    end if;
    begin
      if qr.id is null then
        tried := true;
        perform set_config('lock_timeout', '500ms', true);
        insert into history.days (plant, day, kind, why, due_at) values (qr.p, qr.d, 'minutes', 'check', p_at)
        on conflict (plant, day, kind) where status = 'queued' do nothing;
        queued := queued + 1;
      else
        perform set_config('lock_timeout', '100ms', true);
        update history.days x set status = 'given_up', note = 'left the 14-day window', closed_at = p_at,
                                  claim = null, claimed_until = null
         where x.id = qr.id and x.status = 'queued' and x.why in ('gap', 'check') and (x.claimed_until is null or x.claimed_until <= p_at);
        if found then given_up := given_up + 1; end if;
      end if;
    exception when lock_not_available then
      if qr.id is null then n_left := n_left + 1; end if;
    end;
  end loop;
  -- house-keeping only while time is left (a run cut by its budget leaves it to the next), each lock
  -- waited on 0.1 s at most: past the 8 s limit the whole run is lost
  perform set_config('lock_timeout', '100ms', true);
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
