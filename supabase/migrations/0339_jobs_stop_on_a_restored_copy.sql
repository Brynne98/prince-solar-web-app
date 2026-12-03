-- 0339: a switch that survives a restore (SOLAR-760). A restored or cloned database starts its cron jobs by
-- itself, on old state: deletes run and production's functions are called with the copied key.
-- Now cron's calls out (private.call_fn: renewals, emails, reader, history) and the jobs that delete (history, due plants, old
-- raw days and minutes, old error reports) run only
-- while private.jobs_lease is in the future. Only our edge functions renew it, by calling a database function
-- (job-check every 5 minutes, first and on its own; the reader every minute): 20 minutes each time.
--   A clone: its calls reach production's functions, which renew production's row. The clone's stays old: off.
--   A restore in place: the backup's row is old. job-check alone goes out; with the function secret JOBS_OFF=1
--   (outside the database, so a restore leaves it) the functions refuse it and the jobs stay off. Unset: on
--   within 5 minutes.
--   Production: functions unreachable for 20 minutes pause these jobs; the first job-check that gets through
--   turns them on again, nobody has to act. No row: on. By hand: delete from private.jobs_lease.

begin;

create table private.jobs_lease (
  id    boolean primary key default true check (id),
  until timestamptz not null
);
alter table private.jobs_lease enable row level security;
-- on Supabase the row is there from the start, so every backup from here on holds one; a local database has
-- none until a function reaches it
insert into private.jobs_lease (until)
select now() + interval '20 minutes'
 where exists (select 1 from vault.decrypted_secrets v where v.name = 'functions_url' and v.decrypted_secret like '%.supabase.co%');

CREATE OR REPLACE FUNCTION private.jobs_on()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- no row (a database no function has reached yet): on
  select coalesce((select l.until > clock_timestamp() from private.jobs_lease l), true)
$function$;
CREATE OR REPLACE FUNCTION public.jobs_renew()
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- written only once 5 of the 20 minutes are used: a fresh row is only read, never locked
  insert into private.jobs_lease as l (until)
  select clock_timestamp() + interval '20 minutes'
   where not exists (select 1 from private.jobs_lease f where f.until >= clock_timestamp() + interval '15 minutes')
  on conflict (id) do update set until = excluded.until where l.until < clock_timestamp() + interval '15 minutes'
$function$;
revoke all on function private.jobs_on() from public;
revoke all on function public.jobs_renew() from public, anon, authenticated;
grant execute on function public.jobs_renew() to service_role;

CREATE OR REPLACE FUNCTION private.call_fn(p_path text, p_body jsonb DEFAULT '{}'::jsonb, p_timeout_ms integer DEFAULT 55000)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare rid bigint;
begin
  -- a restored or cloned database calls nothing until our functions answer it (private.jobs_on, 0339);
  -- job-check still goes out: the functions' answer to it is what turns the jobs on
  if p_path <> 'job-check' and not private.jobs_on() then return null; end if;
  -- The function answers at once (x-run-background, serve() in errors.ts) and works on in the
  -- background, and no call waits more than 5 s: pg_net held a minute's other requests behind one
  -- that hung for its 60 s timeout, and the reader's groups with them (29 Nov 01:47 SAST, SOLAR-690).
  p_timeout_ms := least(p_timeout_ms, 5000);
  rid := net.http_post(
    url := private.functions_url() || '/' || p_path,
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || (select decrypted_secret from vault.decrypted_secrets where name = 'service_role_key'),
      'Content-Type', 'application/json',
      'x-run-background', '1'),
    body := p_body,
    timeout_milliseconds := p_timeout_ms);
  insert into private.fn_calls (id, fn, shard, timeout_ms)
  values (rid, split_part(split_part(p_path, '?', 1), '/', 1) || coalesce(':' || (p_body ->> 'task'), ''), (p_body ->> 'shard')::int, p_timeout_ms)
  on conflict (id) do nothing;
  return rid;
end $function$;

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
  if not private.jobs_on() then return jsonb_build_object('off', true); end if;   -- a restored copy deletes nothing (0339)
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
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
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

CREATE OR REPLACE FUNCTION public.job_check_inputs()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  d    date := (now() at time zone plants.market_tz())::date;
  m    private.job_check_mark;
  c    bigint; f bigint;
  jobs jsonb := '[]';
  fn_calls_state jsonb := '[]';
begin
  select x.calls, x.failed into c, f from plants.calls_on(d) x;
  select * into m from private.job_check_mark for update;
  insert into private.job_check_mark as t values (true, now(), d, c, f)
    on conflict (id) do update set at = excluded.at, day = excluded.day, calls = excluded.calls, failed = excluded.failed;

  if to_regclass('cron.job') is not null then
    with starts as (                                                     -- 0234
      select r.jobid, max(r.start_time) as last_start from cron.job_run_details r group by r.jobid
    ), ends as (                                                         -- 0234; the last two (0306)
      select r.jobid, r.status, r.end_time, r.return_message,
             row_number() over (partition by r.jobid order by r.start_time desc) as rn
        from cron.job_run_details r
       where r.status in ('succeeded', 'failed')
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'job', j.jobname, 'schedule', j.schedule, 'active', j.active,
             'last_start', s.last_start,                                 -- 0234
             'last_status', l.status,
             'prev_status', p.status,                                    -- 0306: a job fails on two runs in a row
             'last_end', l.end_time,
             'message', left(regexp_replace(coalesce(l.return_message, ''), '[^\s"''<>@]+@[^\s"''<>@]+\.[a-z]{2,}', '[email]', 'gi'), 200))
             order by j.jobname), '[]')
      into jobs
      from cron.job j
      left join starts s on s.jobid = j.jobid                            -- 0234
      left join ends l on l.jobid = j.jobid and l.rn = 1                 -- 0234
      left join ends p on p.jobid = j.jobid and p.rn = 2;
  end if;

  delete from private.fn_calls where at < now() - interval '2 days';
  if to_regclass('net._http_response') is not null then
    fn_calls_state := private.fn_call_states();
  end if;

  -- a function reached this database: its jobs may run (0339). Last, so the row is not held through the scans
  perform public.jobs_renew();
  return jsonb_build_object(
    'now', now(),
    'shards', (select coalesce(jsonb_agg(jsonb_build_object('shard', s.shard,
                 'last_at', plants.run_last_at(s.shard, d - 1))
                 order by s.shard), '[]')
                 from private.poll_shards() s),
    'jobs', jobs,
    'calls', fn_calls_state,
    'vendor', jsonb_build_object(
      'calls', case when m.day = d then c - m.calls else c end,
      'failed', case when m.day = d then f - m.failed else f end,
      'since', m.at),
    -- kinds with no msg.kinds row for a channel (SOLAR-672): msg.route_event leaves their email
    -- 'queued' and an alert's pop-up unhandled (pushed_at null), and nothing sends them. Rows
    -- over a day (email) or an hour (pop-up) old drop out, so a kind set up again clears.
    'unset_kinds', (select coalesce(jsonb_agg(jsonb_build_object('channel', u.channel, 'kind', u.kind,
                      'waiting', u.waiting, 'oldest', u.oldest) order by u.channel, u.kind), '[]')
                      from (select 'email' as channel, q.kind, count(*) as waiting, min(q.due_at) as oldest
                              from public.email_queue q
                             where q.status = 'queued' and q.due_at <= now() - interval '10 minutes'
                               and q.due_at > now() - interval '1 day'
                             group by q.kind
                            union all
                            select 'push', q.kind, count(*), min(q.created_at)
                              from public.email_queue q
                             where q.pushed_at is null and q.user_id is not null and private.is_alert(q.kind)
                               and q.created_at > now() - interval '1 hour' and q.created_at <= now() - interval '5 minutes'
                             group by q.kind) u),
    -- reader groups called again by reader_watch in the last hour (SOLAR-690)
    'reader_recalls', (select count(*) from private.reader_starts r where r.recalled_at > now() - interval '1 hour'),
    -- the check longest due for its email and not sent (SOLAR-758); error-alert mails every minute
    'mail_due', (select min(due_at) from private.checks_due(now())),
    'checks', (select coalesce(jsonb_object_agg(name, jsonb_build_object('failing', failing, 'since', since)), '{}')
                 from private.job_checks));
end $function$;

CREATE OR REPLACE FUNCTION public.poll_run_started(p_ts bigint, p_shard integer, p_shards integer DEFAULT NULL::integer, p_recall boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.jobs_renew();   -- a function reached this database: its jobs may run (0339)
  -- true for the first run to claim the group's minute, false for any other: a second copy of a
  -- call, an original after a re-call that started, a re-call after the original (two runs would
  -- both write the minute and the logins' outcomes, SOLAR-690 review). Whichever comes first
  -- reads, so a late original still saves a minute whose re-call was lost (SOLAR-711). p_recall is
  -- kept for the poll from before 0305. A run planned with another group count than the minute's
  -- first started run stops: its groups would overlap (the fleet grew or shrank meanwhile). One
  -- claim of a minute at a time, so two plans can't both pass this check.
  perform pg_advisory_xact_lock(711, (p_ts / 60)::int);
  if exists (select 1 from private.reader_starts y
              where y.minute = to_timestamp(p_ts) and y.started_at is not null and y.shards is distinct from p_shards) then
    return false;
  end if;
  insert into private.reader_starts as x (minute, shard, shards, started_at)
  values (to_timestamp(p_ts), p_shard, p_shards, now())
  on conflict (minute, shard) do update set started_at = excluded.started_at, shards = coalesce(x.shards, excluded.shards)
   where x.started_at is null and (x.shards is null or x.shards is not distinct from excluded.shards);
  return found;
end $function$;

CREATE OR REPLACE PROCEDURE private.rollup_old_days(IN p_days integer DEFAULT 31, IN p_cap interval DEFAULT '00:01:00'::interval, IN p_target_rows integer DEFAULT 25000, IN p_slow interval DEFAULT '00:00:02'::interval)
 LANGUAGE plpgsql
AS $procedure$
declare
  cutoff  bigint := extract(epoch from ((now() at time zone 'UTC')::date - p_days)::timestamp at time zone 'UTC')::bigint;
  started timestamptz := clock_timestamp();
  my_pid  integer := pg_backend_pid();
  my_qs   timestamptz;
  skip    oid[] := '{}';
  c record; pr record;
  est double precision; w integer; t_to bigint; n_in bigint; n_out bigint;
  p bigint; live boolean; got boolean;
  t_key timestamptz; slow_ms integer := 0; slow_part text; busy boolean; have boolean;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy keeps its raw days (0339)
  if p_days is null or p_days < 1 then
    raise exception 'rollup_old_days: p_days must be 1 or more, got %', p_days;
  end if;
  select query_start into my_qs from pg_stat_activity where pid = my_pid;

  -- register partitions past the line; forget rows whose partition is gone or changed
  -- a partition replaced under the same name after part of it was rolled up: the new
  -- rows can't overwrite the buckets already written (on conflict do nothing), so stop
  -- and alert rather than drop the new raw rows. Clear by hand once checked.
  if exists (select 1 from private.rollup_progress g
              where g.next_ts > g.lo and to_regclass(format('public.%I', g.part_name)) is not null
                and not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi)) then
    raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
      (select string_agg(g.part_name, ', ') from private.rollup_progress g
        where g.next_ts > g.lo and to_regclass(format('public.%I', g.part_name)) is not null
          and not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi));
  end if;
  delete from private.rollup_progress g
   where not private.rollup_part_ok(g.part_oid, g.part_name, g.parent, g.lo, g.hi);
  for c in
    select p.relname as parent, ch.oid, ch.relname as name, ch.reltuples,
           private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'FROM') as lo,
           private.partbound_epoch(pg_get_expr(ch.relpartbound, ch.oid), 'TO')   as hi
      from pg_inherits i
      join pg_class ch on ch.oid = i.inhrelid
      join pg_class p  on p.oid  = i.inhparent
     where i.inhparent in ('public.readings'::regclass, 'public.strings'::regclass)
     order by 6, 1
  loop
    continue when c.hi > cutoff;
    -- a monthly, default or open-ended partition: not this job's
    if c.lo is null or c.hi is null or c.hi - c.lo <> 86400 or c.lo % 300 <> 0 then
      raise notice 'rollup_old_days: % is not a day partition, skipped', c.name;
      continue;
    end if;
    continue when exists (select 1 from private.rollup_progress where part_oid = c.oid);
    -- rows a day: the planner's count, or the size on disk when it has none yet
    -- (pg_relation_size locks the table, so only for one not registered yet)
    est := greatest(c.reltuples, pg_relation_size(c.oid) / case when c.parent = 'readings' then 200 else 80 end, 1);
    w := least(86400, greatest(300, floor(p_target_rows * 86400.0 / est / 300) * 300))::integer;
    insert into private.rollup_progress (part_oid, part_name, parent, lo, hi, next_ts, width)
    values (c.oid, c.name, c.parent, c.lo, c.hi, c.lo, w)
    on conflict (part_oid) do nothing;
  end loop;
  commit;

  <<work>>
  loop
    exit when clock_timestamp() - started > p_cap;
    select * into pr from private.rollup_progress
     where hi <= cutoff and part_oid <> all (skip) order by lo, parent limit 1;
    exit when not found;

    if pr.next_ts < pr.hi or cardinality(pr.redo) > 0 then
      -- ── a slice or a redo: the key, then the partition as registered ──
      if not private.rollup_try_key() then exit work; end if;
      select * into pr from private.rollup_progress where part_oid = pr.part_oid;
      if not found then commit; continue; end if;
      -- never wait for the table while holding the key: a history delete waits on the key
      busy := false;
      begin
        execute format('lock table public.%I in access share mode nowait', pr.part_name);
      exception
        when undefined_table then null;
        when lock_not_available then busy := true;
      end;
      if busy then commit; exit work; end if;
      if not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
        if pr.next_ts > pr.lo and to_regclass(format('public.%I', pr.part_name)) is not null then
          raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
            pr.part_name;
        end if;
        -- dropped, or replaced before any slice: forget it; a new one registers next run
        raise notice 'rollup_old_days: % changed since it was registered, progress dropped', pr.part_name;
        delete from private.rollup_progress where part_oid = pr.part_oid;
        commit;
        continue;
      end if;
      -- another run finished it meanwhile: let go of the key before the drop
      if pr.next_ts >= pr.hi and cardinality(pr.redo) = 0 then commit; continue; end if;
    end if;

    if pr.next_ts < pr.hi then
      -- ── a slice: mark it, then do it ──
      w := pr.width;
      if pr.attempt_pid is not null then
        perform pg_stat_clear_snapshot();
        select exists (select 1 from pg_stat_activity
                        where pid = pr.attempt_pid and pid <> my_pid
                          and state = 'active' and query_start = pr.attempt_qstart) into live;
        if live then commit; exit work; end if;
        -- the last slice died: half as wide for the rest of this partition
        w := greatest(300, (pr.attempt_width / 2 / 300) * 300);
        raise notice 'rollup_old_days: % slice of % s died, now % s', pr.part_name, pr.attempt_width, w;
      end if;
      update private.rollup_progress
         set width = w, attempt_width = w, attempt_pid = my_pid, attempt_qstart = my_qs, updated_at = now()
       where part_oid = pr.part_oid;
      commit;

      if not private.rollup_try_key() then
        -- a history delete or the sign check came in between: undo our mark, try later
        update private.rollup_progress set attempt_width = null, attempt_pid = null, attempt_qstart = null
         where part_oid = pr.part_oid and attempt_pid = my_pid and attempt_qstart = my_qs;
        commit;
        exit work;
      end if;
      t_key := clock_timestamp();
      select * into pr from private.rollup_progress where part_oid = pr.part_oid;
      if not found or pr.attempt_pid is distinct from my_pid or pr.attempt_qstart is distinct from my_qs then
        commit; continue;
      end if;
      -- never wait for the table while holding the key: a history delete waits on the key
      busy := false;
      begin
        execute format('lock table public.%I in access share mode nowait', pr.part_name);
      exception
        when undefined_table then null;
        when lock_not_available then busy := true;
      end;
      if busy then
        update private.rollup_progress set attempt_width = null, attempt_pid = null, attempt_qstart = null
         where part_oid = pr.part_oid and attempt_pid = my_pid and attempt_qstart = my_qs;
        commit;
        exit work;
      end if;
      if not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
        commit; continue;   -- the check at the top of the next turn forgets it
      end if;
      t_to := least(pr.next_ts + pr.width, pr.hi);
      execute format('select count(*) from public.%I where ts >= %s and ts < %s', pr.part_name, pr.next_ts, t_to)
        into n_in;
      perform private.rollup_partition(pr.parent, pr.part_name, pr.next_ts, t_to);
      update private.rollup_progress
         set next_ts = t_to, rows_in = rows_in + n_in,
             attempt_width = null, attempt_pid = null, attempt_qstart = null, updated_at = now()
       where part_oid = pr.part_oid;
      commit;
      if clock_timestamp() - t_key > p_slow and pr.width > 300 then
        -- held the key too long: narrower from the next slice on
        update private.rollup_progress set width = greatest(300, (width / 2 / 300) * 300)
         where part_oid = pr.part_oid;
        commit;
      elsif pr.width = 300 and extract(epoch from clock_timestamp() - t_key) * 1000 > slow_ms then
        -- the slowest slice that can't get narrower: the early warning for SOLAR-659
        slow_ms := (extract(epoch from clock_timestamp() - t_key) * 1000)::integer;
        slow_part := pr.part_name;
      end if;

    elsif cardinality(pr.redo) > 0 then
      -- ── one plant again, from raw rows its sign check flipped (readings only) ──
      p := pr.redo[1];
      if pr.parent = 'readings' then
        delete from public.readings_5m where plant_id = p and ts >= pr.lo and ts < pr.hi;
        n_out := private.rollup_partition(pr.parent, pr.part_name, pr.lo, pr.hi, p);
        raise notice 'rollup_old_days: % redone for plant %, % buckets', pr.part_name, p, n_out;
      end if;
      update private.rollup_progress set redo = array_remove(redo, p), updated_at = now()
       where part_oid = pr.part_oid;
      commit;

    else
      -- ── the drop: every lock without waiting, a few tries ──
      got := false;
      for i in 1..10 loop
        begin
          execute format('lock table only public.%I in access exclusive mode nowait', pr.parent);
          if not pg_try_advisory_xact_lock(8, 651) then
            raise exception 'rollup key busy' using errcode = 'lock_not_available';
          end if;
          select * into pr from private.rollup_progress where part_oid = pr.part_oid;
          have := found;
          if have then
            -- the child too, before reading its bounds (that locks it), all without waiting
            begin
              execute format('lock table public.%I in access exclusive mode nowait', pr.part_name);
            exception when undefined_table then
              null;
            end;
          end if;
          if not have then
            null;   -- another run dropped it
          elsif not private.rollup_part_ok(pr.part_oid, pr.part_name, pr.parent, pr.lo, pr.hi) then
            if to_regclass(format('public.%I', pr.part_name)) is not null then
              raise exception 'rollup_old_days: % replaced after part of it was rolled up; check its 5-minute rows, then delete its rollup_progress row',
                pr.part_name;
            end if;
            delete from private.rollup_progress where part_oid = pr.part_oid;
          elsif pr.next_ts >= pr.hi and cardinality(pr.redo) = 0 then
            execute format('drop table public.%I', pr.part_name);
            insert into private.partitions_dropped (partition_name, upper_bound, rows_dropped)
            values (pr.part_name, to_timestamp(pr.hi), pr.rows_in)
            on conflict (partition_name) do update
              set dropped_at = now(), upper_bound = excluded.upper_bound, rows_dropped = excluded.rows_dropped;
            delete from private.rollup_progress where part_oid = pr.part_oid;
          end if;
          got := true;
        exception when lock_not_available then
          got := false;
        end;
        if got then commit; exit; end if;
        rollback;
        perform pg_sleep(0.2);
      end loop;
      if not got then
        raise notice 'rollup_old_days: % busy, drop left for the next run', pr.part_name;
        skip := skip || pr.part_oid;
      end if;
    end if;
  end loop;

  -- the slow-slice alarm stays up for 24 h, so the cron check can't miss a one-off
  if slow_ms > extract(epoch from p_slow) * 1000 then
    insert into private.rollup_slow (part_name, ms) values (slow_part, slow_ms);
  end if;
  delete from private.rollup_slow where at < now() - interval '30 days';
  commit;

  if exists (select 1 from private.rollup_progress where created_at < now() - interval '24 hours') then
    raise exception 'rollup_old_days: % waiting over 24 h, not yet rolled up and dropped',
      (select string_agg(part_name, ', ' order by lo, parent) from private.rollup_progress
        where created_at < now() - interval '24 hours');
  end if;
  select part_name, ms into slow_part, slow_ms from private.rollup_slow
   where at > now() - interval '24 hours' order by ms desc limit 1;
  if found then
    raise exception 'rollup_old_days: a 300 s slice of % held the rollup key % ms in the last 24 h; plants are near the limit, see SOLAR-659',
      slow_part, slow_ms;
  end if;
end $procedure$;

CREATE OR REPLACE FUNCTION private.agg_minute_rollup(p_days integer DEFAULT 61)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  cutoff bigint := ((extract(epoch from now())::bigint - p_days * 86400) / 300) * 300;
  made bigint; gone bigint;
begin
  if not private.jobs_on() then return jsonb_build_object('off', true); end if;   -- a restored copy keeps its minutes (0339)
  perform private.history_fence();                                         -- 0277
  insert into public.agg_5m
    (plant_id, ts, n, n_poller, n_refill, refill_read,
     pv_w_avg, pv_w_min, pv_w_max, load_w_avg, load_w_min, load_w_max,
     batt_w_avg, batt_w_min, batt_w_max, grid_w_avg, grid_w_min, grid_w_max,
     soc_avg, soc_min, soc_max, grid_in_w_avg, grid_out_w_avg, batt_pos_w_avg, batt_neg_w_avg)
  select g.plant_id, g.b, g.n, g.n_poller,
         -- the minute readings already rolled up (this job missed its day): which inverter read a
         -- refilled minute is not known, so neither is kept and slice_coverage guesses, as before.
         -- No refill minute: nothing to know
         case when g.n_refill = 0 or r5.b is null then g.n_refill end,
         case when g.n_refill = 0 or r5.b is null then coalesce(o.m, '{}'::jsonb) end,
         g.pv_w_avg, g.pv_w_min, g.pv_w_max, g.load_w_avg, g.load_w_min, g.load_w_max,
         g.batt_w_avg, g.batt_w_min, g.batt_w_max, g.grid_w_avg, g.grid_w_min, g.grid_w_max,
         g.soc_avg, g.soc_min, g.soc_max, g.grid_in_w_avg, g.grid_out_w_avg, g.batt_pos_w_avg, g.batt_neg_w_avg
    from (
      select plant_id, (ts / 300) * 300 as b, count(*) as n,
             count(*) filter (where coalesce(source, 'poller') = 'poller') as n_poller,
             -- the brand's refill (SOLAR-732)
             count(*) filter (where source in ('plantfeed', 'invhistory')) as n_refill,
             avg(pv_w) as pv_w_avg, min(pv_w) as pv_w_min, max(pv_w) as pv_w_max,
             avg(load_w) as load_w_avg, min(load_w) as load_w_min, max(load_w) as load_w_max,
             avg(batt_w) as batt_w_avg, min(batt_w) as batt_w_min, max(batt_w) as batt_w_max,
             avg(grid_w) as grid_w_avg, min(grid_w) as grid_w_min, max(grid_w) as grid_w_max,
             avg(soc) as soc_avg, min(soc) as soc_min, max(soc) as soc_max,
             avg(greatest(grid_w, 0)) as grid_in_w_avg, avg(greatest(-grid_w, 0)) as grid_out_w_avg,
             avg(greatest(batt_w, 0)) as batt_pos_w_avg, avg(greatest(-batt_w, 0)) as batt_neg_w_avg
        from public.agg_minute
       where ts < cutoff and plant_id is not null
         and plant_id not in (select q.plant_id from private.history_delete_queue q)   -- 0277
       group by plant_id, (ts / 300) * 300) g
    -- of those refill minutes, the ones each inverter had also read itself (a refill can replace a
    -- minute read in part): its own five-minute row counts them already (SOLAR-732). The minute
    -- readings are still kept: they are rolled up a day later (rollup_old_days)
    left join (
      select x.plant_id, x.b, jsonb_object_agg(x.sn, x.n) as m
        from (select a.plant_id, (a.ts / 300) * 300 as b, r.sn, count(distinct a.ts / 60) as n
                from public.agg_minute a
                join public.readings r on r.plant_id = a.plant_id
                                      and r.ts >= a.ts - a.ts % 60 and r.ts < a.ts - a.ts % 60 + 60
               where a.ts < cutoff and r.ts < cutoff and a.plant_id is not null and a.source in ('plantfeed', 'invhistory')
               group by 1, 2, 3) x
       group by 1, 2) o on o.plant_id = g.plant_id and o.b = g.b
    -- by inverter, so each probe is a primary-key lookup (plant_id, sn, ts)
    left join lateral (select f.ts as b from plants.inverter_info i
                         join public.readings_5m f on f.plant_id = g.plant_id and f.sn = i.sn and f.ts = g.b
                        where i.plant_id = g.plant_id and g.n_refill > 0 limit 1) r5 on true
  on conflict do nothing;
  get diagnostics made = row_count;

  delete from public.agg_minute where ts < cutoff and plant_id is not null;
  get diagnostics gone = row_count;
  return jsonb_build_object('buckets', made, 'minutes', gone);
end $function$;

-- the error reports' nightly delete (0338) is held too
CREATE OR REPLACE PROCEDURE private.client_errors_trim(IN p_batch integer DEFAULT 5000)
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
declare n bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  loop
    delete from public.client_errors where id = any (array(
      select id from public.client_errors where at < now() - interval '364 days' order by at limit p_batch));
    get diagnostics n = row_count;
    commit;
    exit when n < p_batch;
  end loop;
end $procedure$;

commit;
