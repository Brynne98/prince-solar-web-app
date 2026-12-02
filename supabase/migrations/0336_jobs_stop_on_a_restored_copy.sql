-- 0336: a switch that survives a restore (SOLAR-760). A restored or cloned database starts its cron jobs by
-- itself, on old state: deletes run and production's functions are called with the copied key.
-- Now cron's calls out (private.call_fn: renewals, emails, reader, history) and the two delete jobs run only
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

CREATE OR REPLACE FUNCTION private.jobs_on()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- no row (a database no function has reached yet): on
  select coalesce((select l.until > clock_timestamp() from private.jobs_lease l), true)
$function$
;
CREATE OR REPLACE FUNCTION public.jobs_renew()
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- written only once 5 of the 20 minutes are used, so the reader's groups rarely meet on the row
  insert into private.jobs_lease as l (until) values (clock_timestamp() + interval '20 minutes')
  on conflict (id) do update set until = excluded.until where l.until < clock_timestamp() + interval '15 minutes'
$function$
;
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
  -- a restored or cloned database calls nothing until our functions answer it (private.jobs_on, 0336);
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
  counts jsonb;
  out jsonb;
  now_at timestamptz;
begin
  if not billing.is_live() then return jsonb_build_object('live', false); end if;
  if not private.jobs_on() then return jsonb_build_object('off', true); end if;   -- a restored copy deletes nothing (0336)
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
  out := jsonb_build_object('deleted', to_jsonb(deleted), 'empty', cardinality(emptied),
                            'held', to_jsonb(held), 'busy', to_jsonb(busy));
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
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0336)
  -- one run at a time; a session lock, as each commit lets transaction locks go
  if not pg_try_advisory_lock(8, 6590) then return; end if;

  <<plants>>
  loop
    exit when clock_timestamp() - started > p_cap;
    -- without the fence this run, only plants already fenced
    select * into q from private.history_delete_queue where not no_fence or fenced_at is not null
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

    -- a whole pass found nothing: done
    update private.history_delete_queue set passes = passes + 1 where plant_id = q.plant_id;
    if pass_rows = 0 then
      insert into private.history_delete_log (plant_id, caller, timeout, wait_ms, raw_ms, rest_ms, counts)
      select plant_id, 'worker', current_setting('statement_timeout', true), wait_ms, raw_ms, rest_ms, counts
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
  perform public.jobs_renew();   -- a function reached this database: its jobs may run (0336)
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
  perform public.jobs_renew();   -- a function reached this database: its jobs may run (0336)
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

commit;
