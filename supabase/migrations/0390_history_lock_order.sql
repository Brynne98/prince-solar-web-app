-- SOLAR-815: one lock order for History's queue (history.days queued rows): plant id up, then newest
-- day first, kept by every writer, so two never each hold a row the other waits on. Seen: a turn-on
-- (billing.request_history, plants in the order given) beside the history check (plants in an hourly
-- order) deadlocked. history.check_queue queues the days it finds after its loop, with the give-ups,
-- in that order (a locked row waited on 0.5 s / 0.1 s, then left; the first day found is always
-- tried); request_history starts its plants id up; history.start and history.gap_queue add days
-- newest first; poll_commit saves, plant_config_seed starts, history.totals_queue queues and
-- history.tidy stops their plants id up. history.take, whose logins come in a random order, skips an
-- import, day or totals row another writer holds instead of waiting on it (both an import and its
-- day locked before either changes). Test: scripts/history-lock-order-test.mjs.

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
     -- ones out each time; newest day first per plant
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

CREATE OR REPLACE FUNCTION billing.request_history(p_account uuid, p_plants bigint[], p_at timestamp with time zone, p_counts boolean DEFAULT false, p_reason text DEFAULT 'switch'::text)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  n int;
  target int;
  counted boolean;
  pl bigint;
begin
  if coalesce(cardinality(p_plants), 0) = 0 then return; end if;
  select (after->>'fetch_no')::int, coalesce((after->>'counted')::boolean, true) into n, counted from billing.account_events
   where account = p_account and kind = 'history_fetch' and at = p_at order by id limit 1;
  if n is null then
    counted := p_counts;
    n := case when counted then
           1 + (select count(*) from billing.account_events
                 where account = p_account and kind = 'history_fetch' and at > p_at - interval '7 days' and at < p_at
                   and coalesce((after->>'counted')::boolean, true))
         else 0 end;
    perform billing.log_event(p_account, p_at, 'system', 'history_fetch', null,
                              jsonb_build_object('fetch_no', n, 'counted', counted, 'plants', to_jsonb(p_plants)));
  end if;
  target := case when n <= 3 then 0 else least(1200 * power(2, least(n - 4, 10)), 86400)::int end;
  -- History's queue (SOLAR-686 H4): this account's pace on each plant's import. Plant id up: the
  -- queue's one lock order (SOLAR-815, history.check_queue)
  for pl in select distinct x from unnest(p_plants) x order by 1 loop
    perform history.start(pl, p_account, p_reason, target, n, p_at);
  end loop;
end $function$;

CREATE OR REPLACE FUNCTION history.start(p_plant bigint, p_account uuid, p_reason text, p_pace_s integer DEFAULT 0, p_fetch_no integer DEFAULT 0, p_at timestamp with time zone DEFAULT now())
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  accs uuid[];
  imp bigint;
  tz text := plants.tz(p_plant);
  top date;
  n int := history.days_back();
  gone timestamptz;
  want text[];
begin
  if p_reason not in ('link', 'restart', 'switch') then
    raise exception 'history.start: unknown reason %', p_reason;
  end if;
  if private.history_deleting(p_plant) then return null; end if;
  if p_account is null then
    accs := array(select distinct r.account from billing.reading_routes(p_at) r where r.plant = p_plant order by 1);
  elsif billing.holds_plant(p_account, p_plant, p_at) then
    accs := array[p_account];
  end if;
  if coalesce(cardinality(accs), 0) = 0 then return null; end if;
  top := (p_at at time zone tz)::date - 1;

  select i.id into imp from history.imports i where i.plant = p_plant and i.status = 'open' for update;
  if imp is null then
    -- the kWh totals back to the first year (H2), queued whether or not a day is left below
    insert into history.totals as t (plant, full_sweep, due_at) values (p_plant, true, p_at)
    on conflict (plant) do update set full_sweep = true, due_at = least(t.due_at, excluded.due_at);
    -- a day already fetched in full is not asked for again (SOLAR-780): a second account turning
    -- the plant on found every day there and fetched all 60 anew. Only an import's done row
    -- counts: it asked for the whole day (history.missing); a gap or check row may have asked for
    -- part of it. Done rows live 7 days (history.clean); one closed before the plant's history
    -- was last deleted does not count, nor a day that holds no reading (the cloud may have had
    -- none then and send it later). Nothing left to fetch: no import, so no "Loading history".
    gone := (select max(l.at) from private.history_delete_log l where l.plant_id = p_plant);
    want := array(select (top - g)::text || ':' || x.k
                    from generate_series(0, n - 1) g cross join (values ('minutes')) x(k)
                   where not exists (select 1 from history.days d
                                      where d.plant = p_plant and d.day = top - g and d.kind = x.k
                                        and d.status = 'done' and not d.grid_only and d.import is not null
                                        and d.closed_at > coalesce(gone, '-infinity'))
                     or not exists (select 1 from public.agg_minute a
                                     where a.plant_id = p_plant
                                       and a.ts >= public.day_start_epoch_tz(top - g, tz)
                                       and a.ts <  public.day_start_epoch_tz(top - g + 1, tz))
                        and not exists (select 1 from public.agg_5m f
                                         where f.plant_id = p_plant
                                           and f.ts >= public.day_start_epoch_tz(top - g, tz)
                                           and f.ts <  public.day_start_epoch_tz(top - g + 1, tz)));
    if cardinality(want) = 0 then return null; end if;
    insert into history.imports (plant, reason, requested_at, floor_day, top_day)
    values (p_plant, p_reason, p_at, top - (n - 1), top) returning id into imp;
    -- newest first (H5): the walk orders by day; a gap or check row already open joins the import
    insert into history.days as d (plant, import, day, kind, why, due_at)
    select p_plant, imp, split_part(w, ':', 1)::date, split_part(w, ':', 2), 'import', p_at
      from unnest(want) w
     -- newest day first, the queue's one lock order (SOLAR-815, history.check_queue)
     order by split_part(w, ':', 1)::date desc
    on conflict (plant, day, kind) where status = 'queued'
    do update set import = excluded.import, why = 'import', grid_only = false;
  end if;
  insert into history.import_accounts as a (import, account, reason, pace_s, fetch_no, requested_at)
  select imp, x, p_reason, greatest(coalesce(p_pace_s, 0), 0), coalesce(p_fetch_no, 0), p_at from unnest(accs) x
  on conflict (import, account) do update
     set reason = excluded.reason, pace_s = excluded.pace_s, fetch_no = excluded.fetch_no,
         requested_at = excluded.requested_at, left_at = null;
  -- the fastest account on it sets the pace (H3): one at full speed brings the next step in now
  if coalesce(p_pace_s, 0) = 0 then
    update history.imports set next_at = least(next_at, p_at) where id = imp and started_at is not null;
  end if;
  return imp;
end $function$;

CREATE OR REPLACE FUNCTION history.gap_queue(p_plant bigint, p_from bigint, p_to bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  insert into history.days (plant, day, kind, why, due_at)
  select p_plant, d::date, 'minutes', 'gap', p_at
    from generate_series((to_timestamp(p_from) at time zone plants.tz(p_plant))::date,
                         (to_timestamp(p_to) at time zone plants.tz(p_plant))::date, interval '1 day') d
   -- newest day first, the queue's one lock order (SOLAR-815, history.check_queue)
   order by d desc
  on conflict (plant, day, kind) where status = 'queued' do nothing
$function$;

CREATE OR REPLACE FUNCTION public.poll_commit(p_account uuid, p_ts bigint, p_readings jsonb, p_strings jsonb, p_agg jsonb, p_meta jsonb, p_inverters jsonb, p_access text, p_expires bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_temp'
AS $function$
declare
  n_readings int := 0;
  n_strings  int := 0;
  gaps       bigint[] := '{}';
  plant_list     bigint[] := '{}';
  a          record;
  prev_ts    bigint;
begin
  if to_regclass('pg_temp._rd') is not null then drop table _rd; end if;
  if to_regclass('pg_temp._st') is not null then drop table _st; end if;

  create temp table _rd on commit drop as
    select * from jsonb_populate_recordset(null::public.readings, coalesce(p_readings, '[]'::jsonb))
     where plant_id is not null;
  delete from public.readings r using _rd where r.ts = p_ts and r.ts = _rd.ts and r.sn = _rd.sn;
  insert into public.readings select * from _rd on conflict do nothing;
  select count(*) into n_readings from _rd;

  create temp table _st on commit drop as
    select * from jsonb_populate_recordset(null::public.strings, coalesce(p_strings, '[]'::jsonb))
     where plant_id is not null;
  -- Remember every input that has ever produced, and how many inputs each inverter
  -- reports (0061). An input that has never produced is not wired to anything: its
  -- all-zero row is dropped rather than stored every minute. An input that has
  -- produced keeps every row, zeros included, so a string that dies still shows.
  update private.meta m
     set used_strings = (select array_agg(distinct x order by x)
                           from unnest(m.used_strings || array(
                             select t.no from _st t
                              where t.sn = m.sn and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh))) x)
   where exists (select 1 from _st t
                  where t.sn = m.sn and not (t.no = any(m.used_strings))
                    and private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh));
  update private.meta m set string_slots = c.n
    from (select sn, count(*)::int as n from _st group by sn) c
   where m.sn = c.sn and m.string_slots is distinct from c.n;
  delete from _st t
   where not private.string_live(t.volt_v, t.current_a, t.power_w, t.today_kwh)
     and not exists (select 1 from plants.meta_info m where m.sn = t.sn and t.no = any(m.used_strings));
  delete from public.strings s using _st where s.ts = p_ts and s.ts = _st.ts and s.sn = _st.sn and s.no = _st.no;
  insert into public.strings select * from _st on conflict do nothing;
  select count(*) into n_strings from _st;


  for a in
    select (r->>'plant_id')::bigint as plant_id,
           nullif(r->>'pv_w',   '')::int as pv_w,
           nullif(r->>'load_w', '')::int as load_w,
           nullif(r->>'batt_w', '')::int as batt_w,
           nullif(r->>'grid_w', '')::int as grid_w,
           nullif(r->>'soc',    '')::int as soc,
           coalesce((r->>'partial')::boolean, false) as partial
      from jsonb_array_elements(coalesce(p_agg, '[]'::jsonb)) r
     where r->>'plant_id' is not null
     -- plant id up: History's queue's one lock order (SOLAR-815, history.gap_queue below)
     order by (r->>'plant_id')::bigint
  loop
    plant_list := plant_list || a.plant_id;

    select max(ts) into prev_ts from public.agg_minute where plant_id = a.plant_id;
    if prev_ts is not null and p_ts - prev_ts > 90 then
      insert into private.gaps (plant_id, from_ts, to_ts) values (a.plant_id, prev_ts, p_ts)
      on conflict (plant_id, from_ts) do nothing;
      gaps := gaps || a.plant_id;
      -- SOLAR-378: a hole over 10 minutes is refilled by History (SOLAR-686 H11).
      if p_ts - prev_ts > 600 then
        perform history.gap_queue(a.plant_id, prev_ts, p_ts);
      end if;
    end if;

    insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source)
    values (a.plant_id, p_ts, a.pv_w, a.load_w, a.batt_w, a.grid_w, a.soc,
            case when a.partial then 'poller_partial' else 'poller' end)
    on conflict (plant_id, ts) do nothing;
  end loop;

  perform public.meta_upsert(coalesce(p_meta, '[]'::jsonb));
  perform public.inverters_seed(coalesce(p_inverters, '[]'::jsonb));
  -- the newer token wins: a shard that started on an older token (it slept up to 20 s)
  -- must not overwrite one renewed since (SOLAR-649)
  perform plants.tokens_saved(jsonb_build_array(jsonb_build_object('account', p_account, 'access', p_access, 'expires', p_expires)));
  -- The other logins that can see these plant_list were served this minute too.
  perform plants.logins_served(plant_list, array[p_account]);

  -- SOLAR-790: the 5-minute blocks these readings touch, from each inverter's reading before; after
  -- the inverter list is saved, so a new plant's first minute counts all its inverters. A failed
  -- build must not lose the minute: the nightly rebuild (plants.blocks_nightly) redoes it.
  begin
    -- an inverter whose hold is not learned yet (no row, or under 50 gaps and 10 minutes old), or
    -- whose row is over 2 hours old (back after a silence the hourly job skipped), has it worked out
    -- again first (SOLAR-790; the rest by the hourly job)
    perform private.holds_refresh(x.plant_id)
       from (select distinct r.plant_id from _rd r order by 1) x
      -- the inverters in this save only: a replaced one that never reports again refreshes nothing
      where exists (select 1 from _rd i
                     where i.plant_id = x.plant_id
                       and not exists (select 1 from plants.inverter_holds h
                                        where h.plant_id = x.plant_id and h.sn = i.sn
                                          and h.at > now() - case when h.live_n >= 50 then interval '2 hours' else interval '10 minutes' end));
  exception when others then
    raise warning 'holds_refresh failed: %', sqlerrm;
  end;
  -- each plant's blocks on their own. A plant another build holds is skipped, not waited for (the
  -- next minute's save builds from 30 min back), so the save never runs out of time on it
  for a in select r.plant_id, min(r.ts - 1800) as lo, max(r.ts) + 1 as hi
             -- from 30 min back: an upload is timed by its device time up to 30 min before the read
             -- (blocks_build), so a late one lands in a block that far back
             from _rd r group by r.plant_id order by r.plant_id loop
    if not pg_try_advisory_xact_lock(hashtext('plants.blocks'), hashtext(a.plant_id::text)) then
      raise warning 'blocks_build % skipped: another build holds it', a.plant_id;
      continue;
    end if;
    begin
      perform plants.blocks_build(a.plant_id, a.lo, a.hi);
    exception when others then
      raise warning 'blocks_build % failed: %', a.plant_id, sqlerrm;
    end;
  end loop;

  return jsonb_build_object(
    'readings', n_readings,
    'strings',  n_strings,
    'plants',   to_jsonb(plant_list),
    'gaps',     to_jsonb(gaps));
end;
$function$;

CREATE OR REPLACE FUNCTION history.take(p_shard integer DEFAULT 0, p_shards integer DEFAULT 1, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  cap int := ceil(history.setting('HISTORY_CALLS_PER_MINUTE', 600)::numeric / greatest(p_shards, 1));
  used int;
  used0 int;
  out jsonb := '[]';
  ln uuid;
  r record;
  imp bigint;
  c int;
  cl uuid;
  got boolean;
begin
  if p_shards < 1 or p_shard < 0 or p_shard >= p_shards then
    raise exception 'history.take: shard % of %', p_shard, p_shards;
  end if;
  if p_shard = 0 then perform history.tidy(p_at); end if;
  used := coalesce((select hc.calls from history.calls hc where hc.minute = date_trunc('minute', p_at) and hc.shard = p_shard), 0);
  used0 := used;

  -- the routes and the plants' versions in one statement (one snapshot): a step carries the version
  -- its route was read at, so a route that changes before the write is refused (H8)
  create temp table if not exists _ht_route (plant bigint primary key, account uuid, lane uuid, version bigint) on commit drop;
  truncate _ht_route;
  -- one route per plant first, then this group's logins: a plant two accounts read is in one group
  insert into _ht_route
  select x.plant, x.account, x.lane, x.version from (
    select distinct on (rr.plant) rr.plant, rr.account, rr.lane, p.version
      from billing.reading_routes(p_at) rr
      join plants.login_info l on l.id = rr.lane and l.status = 'ok'
      join plants.plant_info p on p.id = rr.plant
     where not private.history_deleting(rr.plant)
     order by rr.plant,
              exists (select 1 from history.import_accounts ia join history.imports i on i.id = ia.import
                       where i.plant = rr.plant and i.status = 'open' and ia.left_at is null and ia.account = rr.account) desc,
              rr.via_share, rr.since, rr.account, rr.lane) x
   where abs(hashtext(x.lane::text)) % p_shards = p_shard
     and not plants.throttled(x.lane, p_at - interval '2 minutes')
     and not exists (select 1 from history.lanes hl where hl.lane = x.lane and hl.backoff_until > p_at);

  -- the logins in a new order each call, so the share of the cap is not always spent on the same ones
  for ln in select y.lane from (select distinct x.lane from _ht_route x) y order by random() loop
    exit when used >= cap;
    -- a take overlapping this one (a slow call into the next minute) leaves this login alone
    continue when not pg_try_advisory_xact_lock(hashtext('history.lane'), hashtext(ln::text));
    continue when exists (select 1 from history.days d where d.lane = ln and d.status = 'queued' and d.claimed_until > p_at)
               or exists (select 1 from history.totals t where t.lane = ln and t.claimed_until > p_at);
    -- the import this login is walking, when its next step is due; else a new one
    imp := null;
    select i.id into imp from history.imports i join _ht_route x on x.plant = i.plant and x.lane = ln
     where i.status = 'open' and i.started_at is not null and i.next_at <= p_at
       and exists (select 1 from history.import_accounts a where a.import = i.id and a.left_at is null and a.account = x.account)
     order by i.started_at, i.id limit 1;
    if imp is null and not exists (select 1 from history.imports i join _ht_route x on x.plant = i.plant and x.lane = ln
                                    where i.status = 'open' and i.started_at is not null and i.next_at <= p_at + interval '5 seconds'
                                      and exists (select 1 from history.import_accounts a
                                                   where a.import = i.id and a.left_at is null and a.account = x.account)) then
      select i.id into imp from history.imports i join _ht_route x on x.plant = i.plant and x.lane = ln
       where i.status = 'open' and i.started_at is null
         and exists (select 1 from history.import_accounts a where a.import = i.id and a.left_at is null and a.account = x.account)
       order by (select max(o.started_at) from history.imports o join history.import_accounts oa on oa.import = o.id
                  where o.lane = ln and o.id <> i.id
                    and oa.account in (select a.account from history.import_accounts a where a.import = i.id)) nulls first,
                i.requested_at, i.id
       limit 1;
    end if;

    -- the candidates, the one due longest ago first; a hole before totals before an import on a tie
    got := false;
    for r in
      select * from (
        (select 'day' as k, d.id, d.plant, d.kind, d.grid_only, false as full_sweep, d.due_at as due, 0 as pri, d.import
           from history.days d join _ht_route x on x.plant = d.plant and x.lane = ln
          where d.status = 'queued' and d.import is null and d.due_at <= p_at
            and (d.claimed_until is null or d.claimed_until <= p_at)
          order by (d.why = 'gap') desc, d.day desc, (d.kind = 'minutes') desc, d.id limit 1)
        union all
        (select 'totals', t.plant, t.plant, 'totals', false, t.full_sweep, t.due_at, 1, null::bigint
           from history.totals t join _ht_route x on x.plant = t.plant and x.lane = ln
          where t.due_at <= p_at and (t.claimed_until is null or t.claimed_until <= p_at)
          order by t.due_at, t.plant limit 1)
        union all
        (select 'day', d.id, d.plant, d.kind, d.grid_only, false, coalesce((select i.next_at from history.imports i where i.id = d.import), d.due_at), 2, d.import
           from history.days d
          where imp is not null and d.import = imp and d.status = 'queued' and d.due_at <= p_at
            and (d.claimed_until is null or d.claimed_until <= p_at)
          order by d.day desc, (d.kind = 'minutes') desc, d.id limit 1)) cand
      order by due, pri
    loop
      c := history.cost(r.kind, r.plant, r.grid_only, r.full_sweep);
      -- within the group's share: a step that does not fit gives way to this login's next one; the
      -- first step of a minute always goes, so a dear one (kWh totals, many inverters) is never
      -- shut out (the logins come in a new order each call)
      continue when used > 0 and used + c > cap;
      cl := gen_random_uuid();
      if r.k = 'day' then
        -- the import first, then the day (one lock order with step_done and stop: import, then day)
        -- a row another writer holds (history.start, the check) is skipped, never waited on: take
        -- would wait holding the rows it claimed before, in its own order (SOLAR-815)
        -- (both locked before either is changed, so a skipped day leaves its import untouched)
        if r.import is not null then
          perform 1 from history.imports where id = r.import for update skip locked;
          continue when not found;
        end if;
        perform 1 from history.days y where y.id = r.id and y.status = 'queued'
           and (y.claimed_until is null or y.claimed_until <= p_at) for update skip locked;
        continue when not found;
        if r.import is not null then
          update history.imports set started_at = coalesce(started_at, p_at), next_at = coalesce(next_at, p_at), lane = ln
           where id = r.import and status = 'open';
        end if;
        update history.days d set claim = cl, claimed_until = p_at + interval '90 seconds', lane = ln, calls = c, shard = p_shard, taken_at = p_at,
                                  version = (select x.version from _ht_route x where x.plant = d.plant)
         where d.id = r.id;
      else
        update history.totals t set claim = cl, claimed_until = p_at + interval '90 seconds', lane = ln, calls = c, shard = p_shard, taken_at = p_at,
                                    version = (select x.version from _ht_route x where x.plant = t.plant)
         where t.plant = (select y.plant from history.totals y where y.plant = r.id
                             and (y.claimed_until is null or y.claimed_until <= p_at) for update skip locked);
      end if;
      continue when not found;   -- another run took or closed it in the meantime
      used := used + c;
      got := true;
      out := out || jsonb_build_array((
        select jsonb_build_object(
          'step', r.k, 'id', r.id, 'claim', cl, 'plant', r.plant, 'version', x.version, 'kind', r.kind,
          'day', d.day, 'why', d.why, 'tries', coalesce(d.tries, 0), 'grid_only', r.grid_only, 'full', r.full_sweep, 'calls', c,
          -- the plant feed fills what inverter history cannot, for the days it still holds (H11)
          'feed', coalesce(d.why <> 'import' or d.day >= (p_at at time zone plants.tz(r.plant))::date - 13, false),
          'timezone', plants.tz(r.plant), 'brand', p.brand, 'vendor_plant_id', p.vendor_id,
          'login', jsonb_build_object('id', l.id, 'user_id', l.user_id, 'username', l.username, 'brand', l.brand,
                                      'access_token', tk.access_token, 'access_expires_at', tk.access_expires_at))
          from _ht_route x
          join plants.plant_info p on p.id = x.plant
          join plants.login_info l on l.id = ln
          join plants.login_tokens tk on tk.id = l.id
          left join history.days d on r.k = 'day' and d.id = r.id
         where x.plant = r.plant));
      exit;   -- one step per login
    end loop;
  end loop;
  insert into history.calls as hc (minute, shard, calls) values (date_trunc('minute', p_at), p_shard, used - used0)
  on conflict (minute, shard) do update set calls = hc.calls + excluded.calls;
  if p_shard = 0 then
    perform billing.heartbeat('history', p_at, jsonb_build_object('handed_out', jsonb_array_length(out)));
  end if;
  return out;
end $function$;

CREATE OR REPLACE FUNCTION history.totals_queue(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- run hourly; each plant once per local day, at the first run after 00:10 there (by date, not by
  -- hour: a day with a clock change or a missed run still gets its fetch)
  with due as (
    select r.plant, (p_at at time zone plants.tz(r.plant))::date as day
      from (select distinct plant from billing.reading_routes(p_at)) r
     where (p_at at time zone plants.tz(r.plant))::time >= time '00:10'
  ),
  mark as (
    insert into history.totals_days as d (plant_id, day)
    -- plant id up, here and below: the one lock order on History's rows (SOLAR-815)
    select plant, day from due order by plant
    on conflict (plant_id) do update set day = excluded.day where d.day < excluded.day
    returning d.plant_id as plant
  ),
  ins as (
    insert into history.totals as t (plant, full_sweep, due_at)
    -- this year and the last 2 months; in full while a finished month lacks its day rows
    -- (SOLAR-790: finished months are not fetched again, so no weekly sweep)
    select m.plant, history.months_missing(m.plant, p_at), p_at
      from mark m order by m.plant
    on conflict (plant) do update set full_sweep = t.full_sweep or excluded.full_sweep, due_at = least(t.due_at, excluded.due_at)
    returning 1)
  select count(*)::integer from ins
$function$;

CREATE OR REPLACE FUNCTION public.plant_config_seed(p_rows jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- the brand's zone for the plant, when it gives a real one (R26); else the plant keeps its market's
  with z as (update plants.plants p set time_zone = r->>'timezone'
               from jsonb_array_elements(p_rows) r
              where p.id = (r->>'plant_id')::bigint and plants.tz_valid(nullif(r->>'timezone', ''))
                and p.time_zone is distinct from r->>'timezone' returning p.id)
  insert into public.plant_config (plant_id, currency, lat, lon, panel_azimuth, geometry_source)
  select (r->>'plant_id')::bigint,
         coalesce(nullif(upper(r->>'currency'), ''), 'ZAR'),
         nullif(r->>'lat', '')::double precision,
         nullif(r->>'lon', '')::double precision,
         case when nullif(r->>'lat', '')::double precision > 0 then 180 else 0 end,
         'default'
    from jsonb_array_elements(p_rows) r
  on conflict (plant_id) do nothing;
  -- the 60 days, for a plant that is read now (SOLAR-686 H8: History checks that); not paused
  select history.start((r->>'plant_id')::bigint, null, 'link')
    from jsonb_array_elements(p_rows) r
   where not coalesce((r->>'paused')::boolean, false)
   -- plant id up: the one lock order on History's rows (SOLAR-815)
   order by (r->>'plant_id')::bigint
$function$;

CREATE OR REPLACE FUNCTION history.tidy(p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  update history.import_accounts a set left_at = p_at
    from history.imports i
   where i.id = a.import and i.status = 'open' and a.left_at is null
     and not billing.has_seat(a.account, i.plant, p_at);
  perform history.stop_import(i.id, case when private.history_deleting(i.plant) then 'deleted' else 'switched_out' end, p_at)
     from history.imports i
    where i.status = 'open'
      and (private.history_deleting(i.plant)
           or not exists (select 1 from history.import_accounts a where a.import = i.id and a.left_at is null))
    -- plant id up: the one lock order on History's rows (SOLAR-815)
    order by i.plant;
end $function$;

