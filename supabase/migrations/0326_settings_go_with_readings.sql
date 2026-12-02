-- SOLAR-749: when nobody keeps a plant any more, its settings, place, name, change log, inverters,
-- states and import records go with its readings. Before, only the readings went: the settings were
-- deleted by private.purge_plant alone, which does nothing since billing is live (0247) and which
-- nothing has filled the list of since (private.plant_purge has no writer).
--
-- One path: private.history_delete_run, after a plant's readings, calls plants.purge, which looks
-- again under the plant's lock (plants.unkept) and leaves a plant that is linked, claimed or chosen
-- by anyone. billing.delete_due (every 5 minutes) lists the plants whose readings went earlier and
-- that nobody keeps now: a locked plant of a removed login, a plant switched out before its login
-- went, and those left from before this.
--
-- Kept, as before: the settings while any owner's login lists the plant, or any account has it
-- claimed or chosen (an unpaid account, a plant switched out), or lost its claim because the share
-- went missing (the poller's release, not the owner's); the free-week record
-- (billing.plant_facts, with the plant's id in plants.plants); payments; billing.account_events.
-- Off until a person turns it on, so this deletes nothing from before by itself. With it off, the
-- readings go as before, no settings go, and nothing is listed. Read the list first, then turn it on:
--   select * from plants.unkept();                                    (reports/solar-749-first-run.sql)
--   update public.app_config set value = 1 where key = 'LET_GO_ON';
-- Off again: the same with 0.
-- Also gone: private.purge_plant, purge_plants, plant_purge and private.plant_readings_delete (only
-- they called it).

CREATE OR REPLACE FUNCTION history.forget(p_plant bigint)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a plant nobody keeps (plants.purge): its imports, their accounts, days and totals
  delete from history.imports where plant = p_plant;
  delete from history.days where plant = p_plant;
  delete from history.totals where plant = p_plant;
$function$;
revoke all on function history.forget(bigint) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION plants.unkept(p_plant bigint DEFAULT NULL::bigint)
 RETURNS SETOF bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-749: the plants nobody keeps that still have settings or import records (p_plant: that one only).
  -- Deletes nothing: the list a person can read before plants.purge is turned on (LET_GO_ON). All five:
  --   its readings were deleted (billing.purge_now: no account keeps it, or its time was up)
  --   no owner's login lists it, whatever the login's state, also when it is off the login now
  --   no account has claimed it, and none has it chosen, paid or not
  --   no account lost its claim to it because the share went missing (list_seen, 50 minutes: it may be
  --   the brand's fault), unless that account is deleted, or later gave the plant up or removed a
  --   login that had it. billing.account_events tells them apart: the poller's release is an unclaim by
  --   'share_gone', the owner's own is an unclaim by anyone else, or a remove_login
  --   no payment that names it, or of an account that chose it, is open
  with missing as materialized (
    select distinct x.plant::bigint as plant
      from billing.account_events e join billing.accounts a on a.id = e.account
     cross join jsonb_array_elements_text(e.after->'plants') x(plant)
     where e.kind = 'unclaim' and e.actor = 'share_gone' and (p_plant is null or x.plant::bigint = p_plant)
       and not exists (select 1 from billing.account_events o
                        where o.account = e.account and o.id > e.id and o.kind in ('unclaim', 'remove_login') and o.actor <> 'share_gone'
                          and case o.kind when 'unclaim' then o.after->'plants' else o.before->'plants' end @> to_jsonb(x.plant::bigint))
  ), u as materialized (
    select f.plant from billing.plant_facts f
     where f.history_purged_at is not null and (p_plant is null or f.plant = p_plant)
       and not exists (select 1 from plants.login_plants lp join plants.logins l on l.id = lp.login
                        where lp.plant = f.plant and l.kind = 'login')
       and not exists (select 1 from plants.claims c where c.plant = f.plant)
       and not exists (select 1 from billing.seats s where s.plant = f.plant and s.closed_at is null)
       and f.plant not in (select m.plant from missing m)
       and f.plant in (select x.plant_id from public.plant_config x union all select x.plant_id from public.config_changes x
                       union all select x.plant_id from private.meta x union all select x.plant_id from private.inverters x
                       union all select x.plant from plants.now x union all select x.plant from plants.login_plants x
                       union all select x.plant from history.imports x union all select x.plant from history.totals x)
  )
  select u.plant from u where not billing.payment_hold(u.plant, clock_timestamp())
$function$;
revoke all on function plants.unkept(bigint) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION plants.purge(p_plant bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '200ms'
AS $function$
declare n int; out jsonb := '{}';
begin
  -- off until a person has read plants.unkept() and turned it on (SOLAR-749). The row stays locked:
  -- turning it off waits for a delete under way, and nothing is deleted after
  perform 1 from public.app_config where key = 'LET_GO_ON' and value = 1 for share;
  if not found then return null; end if;
  -- The last step of a plant's delete (private.history_delete_run). Every link, claim and choice
  -- takes this row's lock before it writes, so what is read below holds until this commits.
  -- Never waits for it: a plant being written is left for the next run, and the rows' locks are
  -- waited for 200 ms only, under the 1 s in which a deadlock would fail the owner's own save.
  perform 1 from plants.plants where id = p_plant for update skip locked;
  if not found then
    if exists (select 1 from plants.plants where id = p_plant) then
      raise exception 'plant % is being written', p_plant using errcode = 'lock_not_available';
    end if;
    return null;
  end if;
  if not exists (select 1 from plants.unkept(p_plant)) then return null; end if;
  perform history.forget(p_plant);
  delete from plants.now            where plant = p_plant;    get diagnostics n = row_count; out := out || jsonb_build_object('now', n);
  -- its alert states go with it (their keys cascade)
  delete from public.plant_config   where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('plant_config', n);
  delete from public.config_changes where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('config_changes', n);
  delete from private.meta          where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('meta', n);
  delete from private.inverters     where plant_id = p_plant; get diagnostics n = row_count; out := out || jsonb_build_object('inverters', n);
  -- only the share login's rows are left (plants.unkept): they hold the name
  delete from plants.login_plants   where plant = p_plant;    get diagnostics n = row_count; out := out || jsonb_build_object('login_plants', n);
  -- the plant's id stays, for its free-week record; its zone is its market's again
  update plants.plants set time_zone = (select m.default_time_zone from billing.markets m order by m.code limit 1) where id = p_plant;
  return out;
end $function$;

CREATE OR REPLACE PROCEDURE private.history_delete_run(IN p_cap interval DEFAULT '00:00:45'::interval, IN p_batch integer DEFAULT 5000)
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
declare
  started timestamptz := clock_timestamp();
  q record;
  c record;
  t text;
  k text;
  n bigint;
  pass_rows bigint;
  t0 timestamptz;
  got boolean;
  no_fence boolean := false;
  busy bigint[] := '{}';   -- plants whose last step met a lock: the next run takes them
  details jsonb;
begin
  -- one run at a time; a session lock, as each commit lets transaction locks go
  if not pg_try_advisory_lock(8, 6590) then return; end if;

  <<plants>>
  loop
    exit when clock_timestamp() - started > p_cap;
    -- without the fence this run, only plants already fenced
    select * into q from private.history_delete_queue where (not no_fence or fenced_at is not null)
       and plant_id <> all (busy)
     order by queued_at, plant_id limit 1;
    exit when not found;

    -- the writers with no version check that began before the plant was listed end first;
    -- try, never queue for it (a queued take would stall every writer behind it)
    if q.fenced_at is null then
      t0 := clock_timestamp();
      got := false;
      for i in 1..50 loop
        if pg_try_advisory_xact_lock(8, 659) then got := true; exit; end if;
        perform pg_sleep(0.1);
      end loop;
      if not got then no_fence := true; continue; end if;
      update private.history_delete_queue
         set fenced_at = clock_timestamp(), wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
       where plant_id = q.plant_id;
      commit;
    end if;

    pass_rows := 0;
    -- raw minutes: one day partition at a time
    for c in select ch.oid::regclass::text as rel, pa.relname as parent
               from pg_inherits i join pg_class ch on ch.oid = i.inhrelid join pg_class pa on pa.oid = i.inhparent
              where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
              order by pa.relname, ch.relname loop
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        begin
          execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', c.rel, c.rel)
            using q.plant_id, p_batch;
          get diagnostics n = row_count;
        exception when undefined_table then
          n := 0;   -- the nightly rollup dropped the day meanwhile
        end;
        update private.history_delete_queue
           set raw_ms = raw_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(c.parent, coalesce((counts->>c.parent)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a rollup slice that read the raw rows before they went ends first, so its 5-minute
    -- rows are there to delete below (it holds (8, 651) exclusive; nothing is locked here).
    -- Tried, not waited for: the run keeps to its cap; the next run carries on.
    t0 := clock_timestamp();
    got := false;
    for i in 1..50 loop
      if pg_try_advisory_xact_lock_shared(8, 651) then got := true; exit; end if;
      perform pg_sleep(0.1);
    end loop;
    exit plants when not got;
    update private.history_delete_queue set wait_ms = wait_ms + round(extract(epoch from clock_timestamp() - t0) * 1000)
     where plant_id = q.plant_id;
    commit;

    -- sources before what is made from them
    foreach t in array array['public.agg_minute', 'public.inverter_history', 'public.readings_5m', 'public.strings_5m',
                             'public.agg_5m', 'public.inverter_history_5m', 'public.plant_energy', 'public.grid_off',
                             'private.gaps', 'private.grid_off_progress', 'plants.day_energy'] loop
      k := split_part(t, '.', 2);
      loop
        exit plants when clock_timestamp() - started > p_cap;
        t0 := clock_timestamp();
        execute format('delete from %s where ctid = any (array(select ctid from %s where plant_id = $1 limit $2))', t, t)
          using q.plant_id, p_batch;
        get diagnostics n = row_count;
        update private.history_delete_queue
           set rest_ms = rest_ms + round(extract(epoch from clock_timestamp() - t0) * 1000),
               counts = counts || jsonb_build_object(k, coalesce((counts->>k)::bigint, 0) + n)
         where plant_id = q.plant_id;
        commit;
        pass_rows := pass_rows + n;
        exit when n < p_batch;
      end loop;
    end loop;

    -- a whole pass found nothing: the last step takes the settings of a plant nobody keeps
    -- (SOLAR-749; plants.purge looks again, under the plant's lock), then it is done
    update private.history_delete_queue set passes = passes + 1 where plant_id = q.plant_id;
    if pass_rows = 0 then
      begin
        details := plants.purge(q.plant_id);
      exception when lock_not_available or deadlock_detected then
        busy := busy || q.plant_id;
      end;
    end if;
    if pass_rows = 0 and q.plant_id <> all (busy) then
      insert into private.history_delete_log (plant_id, caller, timeout, wait_ms, raw_ms, rest_ms, counts)
      select plant_id, 'worker', current_setting('statement_timeout', true), wait_ms, raw_ms, rest_ms, counts || coalesce(details, '{}')
        from private.history_delete_queue where plant_id = q.plant_id;
      delete from private.history_delete_queue where plant_id = q.plant_id;
    end if;
    commit;
  end loop;

  perform pg_advisory_unlock(8, 6590);
end $procedure$;

CREATE OR REPLACE FUNCTION billing.delete_due(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  p record;
  ps jsonb;
  deleted bigint[] := '{}';
  emptied bigint[] := '{}';
  held bigint[] := '{}';
  busy bigint[] := '{}';
  let_go bigint[] := '{}';
  counts jsonb;
  out jsonb;
  now_at timestamptz;
begin
  if not billing.is_live() then return jsonb_build_object('live', false); end if;
  if not pg_try_advisory_xact_lock(hashtext('billing.delete_due')) then return jsonb_build_object('busy', true); end if;
  for p in select pp.id from plants.plant_info pp left join billing.plant_facts f on f.plant = pp.id
            where f.history_purged_at is null order by pp.id loop
    ps := billing.plant_state(p.id, p_at);
    continue when ps->>'delete_at' is null or (ps->>'delete_at')::timestamptz > p_at;
    -- a plant being written now is left for the next run
    perform 1 from plants.plant_info where id = p.id for update skip locked;
    if not found then busy := busy || p.id; continue; end if;
    -- the clock moved while the job ran: one time from here on, after the lock, for every
    -- check and the delete itself; a seat opened since the job started keeps the plant
    now_at := greatest(p_at, clock_timestamp());
    ps := billing.plant_state(p.id, now_at);
    continue when ps->>'delete_at' is null or (ps->>'delete_at')::timestamptz > now_at;
    continue when exists (select 1 from billing.seats s where s.plant = p.id and s.closed_at is null and s.chosen_at > p_at);
    if billing.payment_hold(p.id, now_at) then held := held || p.id; continue; end if;
    -- the full routine every time; what went is read from its counts
    counts := billing.purge_now(p.id, now_at);
    continue when counts is null;
    if exists (select 1 from jsonb_each_text(counts) c where c.value::bigint > 0) then deleted := deleted || p.id;
    else emptied := emptied || p.id; end if;
  end loop;
  -- SOLAR-749: a plant whose readings went earlier and that nobody keeps now (its last login, share
  -- or account is gone) goes through the same run, which deletes its settings. Under the plant's
  -- lock, as above: a plant with a link or a choice under way is left for the next run.
  for p in select u as id from plants.unkept() u
            where coalesce(public.cfg('LET_GO_ON'), 0) = 1 and not private.history_deleting(u) order by 1 loop
    perform 1 from plants.plant_info where id = p.id for update skip locked;
    if not found then busy := busy || p.id; continue; end if;
    continue when not exists (select 1 from plants.unkept(p.id));
    insert into private.history_delete_queue (plant_id, queued_at) values (p.id, clock_timestamp())
    on conflict (plant_id) do nothing;
    let_go := let_go || p.id;
  end loop;
  out := jsonb_build_object('deleted', to_jsonb(deleted), 'empty', cardinality(emptied),
                            'held', to_jsonb(held), 'busy', to_jsonb(busy), 'let_go', to_jsonb(let_go));
  perform billing.heartbeat('delete', p_at, out);
  return out;
end $function$;

-- the poller's releases, read by plants.unkept
create index account_events_share_gone on billing.account_events (id) where kind = 'unclaim' and actor = 'share_gone';

insert into public.app_config (key, value, note)
values ('LET_GO_ON', 0, '1: the settings of a plant nobody keeps are deleted (SOLAR-749). Read plants.unkept() first.')
on conflict (key) do update set value = 0, note = excluded.note;

drop procedure private.purge_plants();
drop function private.purge_plant(bigint, boolean);
drop function private.plant_readings_delete(bigint);
drop table private.plant_purge;
