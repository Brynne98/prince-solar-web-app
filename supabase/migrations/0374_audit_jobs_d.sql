-- SOLAR-794 (d): job timing, waste and retention.
-- now_save: the build that turns a plant's day waits for its own second of 00:00-00:05 (plant id
-- mod 300), so not every plant's new day is built in one minute; until then the answer stays
-- yesterday's, which the app shows as no figures for today yet (D2).
-- history.totals_queue + history-totals job: hourly at :11, each plant queued in its own first hour,
-- so yesterday's brand totals land ~00:11 at the plant (was 02:15 UTC, 04:15 in South Africa).
-- admin_snapshot_take: table sizes once an hour (tables_at), carried between.
-- api_plant_states: only the status fields the plant menu reads, not every plant's figures.
-- private.retention_trim + retention-trim job (04:53 daily): finished messages and config changes
-- over 364 days, gap marks over 90 days. Billing events kept.
-- Drops the grid-off job, private.grid_off_update(_all), public.grid_off and
-- private.grid_off_progress: nothing read them (billing.has_history and history_delete_run named them).
-- Going back: the functions as 0373 left them; the tables and job from 0283 (their rows are gone).

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; n plants.now; d date; turn timestamptz;
begin
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  select * into o from plants.now where plant = p_plant;
  -- a build stamped later is already saved (a job that took the lock first, though this save
  -- began before it): build again at that moment, never back in time. The lock orders the builds,
  -- and each reads what was saved before it took the lock, so this one sees all that one saw and
  -- this save's own readings too; skipping lost them until the next build (SOLAR-716)
  p_at := greatest(p_at, o.built_at);
  -- the plant's day, worked out here and nowhere else in a build: after the lock and the line above,
  -- as a save begun before midnight may be built after it (SOLAR-753)
  d := (p_at at time zone plants.tz(p_plant))::date;
  -- SOLAR-794: the build that turns the day waits for the plant's own second of 00:00-00:05, so not
  -- every plant's new day is built in the same minute. Until then its answer stays yesterday's, which
  -- the app already shows as no figures for today yet (D2); a reader's save in between changes nothing
  turn := (d::timestamp at time zone plants.tz(p_plant)) + make_interval(secs => p_plant % 300);
  if not p_full and o.plant is not null and o.answer->>'day' is distinct from d::text and p_at < turn then
    update plants.now set due_at = turn where plant = p_plant;
    return o.answer;
  end if;
  -- SOLAR-715: the build that turns the day has yesterday's row to count, before the day job
  -- comes round (plants.day_energy_run builds it again as its last minutes land). Never waits on
  -- the day job: the plant's day-row lock, tried (the job takes it before it writes a row). The
  -- job runs at 2-27/5 and 32-57/5 past the hour for at most 40 s, so it never holds it at a
  -- plant's midnight in a zone on the hour or half hour
  if not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = d - 1)
     and (select x.due and x.minutes from plants.past_days(p_plant, d - 1, p_at) x)
     and pg_try_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(p_plant::text)) then
    insert into plants.day_energy select r.* from plants.day_figures(p_plant, d - 1) r on conflict (plant_id, day) do nothing;
  end if;
  n := plants.now_build(p_plant, o, p_at, p_full, p_trends, d);
  insert into plants.now values (n.*)
  on conflict (plant) do update set
    answer = excluded.answer, due_at = excluded.due_at, built_at = excluded.built_at, first_read = excluded.first_read,
    grid_on_at = excluded.grid_on_at, grid_on_from = excluded.grid_on_from, grid_off_n = excluded.grid_off_n,
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums,
    flows = excluded.flows, base = excluded.base;
  return n.answer;
end $function$;

CREATE OR REPLACE FUNCTION history.totals_queue(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-794: run every hour; each plant is queued in its own first hour (the job runs at :11, so
  -- ~00:11 at the plant), so yesterday's brand totals land just after its midnight, not at 04:15
  with ins as (
    insert into history.totals as t (plant, full_sweep, due_at)
    select r.plant, extract(dow from p_at at time zone plants.tz(r.plant)) = 0, p_at
      from (select distinct plant from billing.reading_routes(p_at)) r
     where extract(hour from p_at at time zone plants.tz(r.plant)) = 0
    on conflict (plant) do update set full_sweep = t.full_sweep or excluded.full_sweep, due_at = least(t.due_at, excluded.due_at)
    returning 1)
  select count(*)::integer from ins
$function$;

CREATE OR REPLACE FUNCTION private.admin_snapshot_take()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  prev jsonb := (select s.data->'cron' from private.admin_snapshot s order by s.at desc limit 1);
  -- the table sizes once an hour (SOLAR-794): sizing every partition takes a lock that waits on the
  -- partition drops; the snapshots between carry the last sizes
  sizes jsonb := (select jsonb_build_object('tables', s.data->'tables', 'at', s.data->'tables_at') from private.admin_snapshot s
                   where (s.data->>'tables_at')::timestamptz > now() - interval '55 minutes' order by s.at desc limit 1);
  today timestamptz := (now() at time zone plants.market_tz())::date::timestamp at time zone plants.market_tz();
  d jsonb;
  quiet jsonb;
  n_plants int;
  n_sending int;
  hour bigint := extract(epoch from now() - interval '60 minutes')::bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy changes nothing (0339)
  -- none for 60 minutes is not sending (as email_sweep, SOLAR-772); the newest reading as the plant's
  -- answer has it (plants.now lastTs, SOLAR-794), not a read of the minutes per plant
  with live as (
    select * from private.admin_live_plants()
  ), last as (
    select l.*, (select (n.answer->>'lastTs')::bigint from plants.now n where n.plant = l.plant) as ts from live l
  ), old as (
    -- one chosen in the last hour is still being set up
    select * from last where ts <= hour or (ts is null and chosen_at <= now() - interval '60 minutes')
  )
  select (select count(distinct up.plant_id) from plants.user_plants up
           where up.share_gone_at is null and not exists (select 1 from private.test_users t where t.user_id = up.user_id)),
         (select count(*) from last where ts > hour),
         jsonb_build_object('n', (select count(*) from old), 'rows',
           (select coalesce(jsonb_agg(jsonb_build_object('user', o.user_id, 'plant', p.vendor_id, 'since', to_timestamp(o.ts),
                     'name', (select up.plant_name from plants.user_plants up where up.plant_id = o.plant and up.user_id = o.user_id))
                     order by o.ts desc nulls first), '[]')
              from (select * from old order by ts desc nulls first limit 20) o join plants.plant_info p on p.id = o.plant))
    into n_plants, n_sending, quiet;

  d := jsonb_build_object(
    'plants', jsonb_build_object('n', n_plants, 'sending', n_sending),
    'quiet', quiet,
    -- accounts made in the last 30 days, and how far each got
    'funnel', (select jsonb_build_object(
                 'signed_up', count(*),
                 'linked', count(*) filter (where x.linked),
                 'on_plan', count(*) filter (where x.state in ('active', 'past_due')),
                 'paid', count(*) filter (where x.paid))
                 from (select st.state,
                              exists (select 1 from plants.user_plants up where up.user_id = u.id)
                              or exists (select 1 from billing.seats se where se.account = a.id) as linked,
                              exists (select 1 from billing.invoices i join billing.payment_attempts pa on pa.invoice = i.id
                                       where i.account = a.id and i.kind <> 'card_check' and pa.status = 'success' and pa.amount_minor > 0) as paid
                         from auth.users u left join billing.accounts a on a.user_id = u.id
                         left join lateral billing.account_status(a.id, now()) st on a.id is not null
                        where u.created_at > now() - interval '30 days'
                          and not exists (select 1 from private.test_users t where t.user_id = u.id)) x),
    'messages', (select jsonb_build_object(
                   'email', count(*) filter (where o.channel = 'email'), 'push', count(*) filter (where o.channel = 'push'),
                   'bounced', (select count(*) from private.mail_blocked b where b.reason = 'bounced' and b.last_at >= today
                                 and not exists (select 1 from private.test_users t join auth.users u on u.id = t.user_id where lower(u.email) = b.email)))
                   from msg.outbox o where o.status = 'sent' and o.done_at >= today
                    and not exists (select 1 from private.test_users t where t.user_id = o.user_id)),
    'connections', (select sum(b.numbackends) from pg_catalog.pg_stat_database b),
    'connections_max', current_setting('max_connections')::int,
    -- the biggest data: a parted table's days together
    'tables_at', coalesce(sizes->'at', to_jsonb(now())),
    'tables', coalesce(sizes->'tables', (select jsonb_agg(jsonb_build_object('name', x.name, 'bytes', x.bytes) order by x.bytes desc)
                 from (select n.nspname || '.' || c.relname as name, sum(pg_catalog.pg_total_relation_size(p.relid))::bigint as bytes
                         from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
                        cross join lateral pg_catalog.pg_partition_tree(c.oid) p
                        where c.relkind = 'p' and not c.relispartition and n.nspname in ('public', 'private', 'plants', 'billing', 'history', 'msg')
                        group by 1
                       union all
                       select n.nspname || '.' || c.relname, pg_catalog.pg_total_relation_size(c.oid)
                         from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
                        where c.relkind = 'r' and not c.relispartition
                          and n.nspname in ('public', 'private', 'plants', 'billing', 'history', 'msg', 'auth', 'cron', 'net')
                       order by 2 desc limit 8) x)),
    -- errors of the last 24 hours, not their words (they may hold an email); 'first' is the first in the 8 days they are kept
    'errors', (select coalesce(jsonb_agg(jsonb_build_object('fn', e.fn, 'kind', e.kind, 'n', e.n, 'first', e.first, 'last', e.last) order by e.last desc), '[]')
                 from (select e.fn, e.kind, sum(e.n) filter (where e.at > now() - interval '24 hours') as n, min(e.at) as first, max(e.at) as last
                         from private.error_notes e where e.at > now() - interval '8 days'
                        group by e.fn, e.kind having max(e.at) > now() - interval '24 hours'
                        order by max(e.at) desc limit 20) e),
    'cron', private.admin_jobs(prev));

  insert into private.admin_snapshot (at, db_bytes, data) values (now(), pg_catalog.pg_database_size(current_database()), d)
  on conflict (at) do nothing;
  delete from private.admin_snapshot s
   where s.at < now() - interval '8 days'
      or (s.at < now() - interval '1 hour'
          and exists (select 1 from private.admin_snapshot e where e.at < s.at and e.at >= date_trunc('day', s.at, 'UTC')));
end $function$;

CREATE OR REPLACE FUNCTION public.api_plant_states()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', pu.plant_id,
           -- the plant menu's status word only (plantStatus, StatusPill; Settings' zone and brand), not
           -- every plant's figures (SOLAR-794)
           'state', (select jsonb_object_agg(e.k, e.v) from jsonb_each(n.answer) e(k, v)
                      where e.k in ('at', 'day', 'tz', 'status', 'reason', 'login', 'brand', 'lastTs', 'inverters', 'total', 'late', 'notReporting')),
           'sync', history.progress(pu.plant_id))                              -- SOLAR-686 H16
         order by pu.linked_at, pu.plant_id), '[]'::jsonb)
    from plants.user_plants pu
    left join plants.now n on n.plant = pu.plant_id
   where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
$function$;

CREATE OR REPLACE FUNCTION plants.config_changes_trim()
 RETURNS integer
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  -- SOLAR-794: config changes over 364 days old go (private.retention_trim, daily); the plants part's own
  with d as (delete from public.config_changes c where c.changed_at < now() - interval '364 days' returning 1)
  select count(*)::integer from d
$function$;

CREATE OR REPLACE PROCEDURE private.retention_trim()
 LANGUAGE plpgsql
AS $procedure$  -- no SET clause: a procedure with one cannot COMMIT
-- SOLAR-794: tables that grew for good, trimmed daily. Messages finished over 364 days ago (an
-- alert's email and its bell row; their msg.outbox and msg.push_sends rows go with them, by foreign
-- key), config changes over 364 days old, gap marks over 90 days old (only today's are read).
-- Billing events (billing.*) are kept. Each table gains a few thousand rows a year at most, so one
-- delete each, committed apart
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  delete from public.email_queue q
   where q.created_at < now() - interval '364 days' and q.status in ('sent', 'skipped', 'failed', 'outbox')
     and not exists (select 1 from msg.outbox o where o.event_id = q.id and o.status = 'queued');
  commit;
  perform plants.config_changes_trim();
  commit;
  delete from private.gaps g where g.to_ts < extract(epoch from now() - interval '90 days')::bigint;
  commit;
end $procedure$;

CREATE OR REPLACE FUNCTION billing.has_history(p_plant bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
begin
  if p_plant is null then return false; end if;
  -- the tables keyed on the plant first; readings last, a probe of each day table (SOLAR-745)
  if exists (select 1 from public.agg_minute where plant_id = p_plant)
     or exists (select 1 from public.agg_5m where plant_id = p_plant)
     or exists (select 1 from public.plant_energy where plant_id = p_plant)
     or exists (select 1 from public.inverter_history where plant_id = p_plant) then
    return true;
  end if;
  return plants.has_reading(p_plant);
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
                             'public.agg_5m', 'public.inverter_history_5m', 'public.plant_energy',
                             'private.gaps', 'plants.day_energy', 'plants.inverter_5m',
                             'plants.string_5m', 'plants.plant_5m', 'plants.day_checks', 'plants.inverter_holds'] loop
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

CREATE OR REPLACE FUNCTION private.schedule_jobs()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare j record;
begin
  -- pg_cron keys a job by name and user: run as anyone else, every job would be made twice
  if current_user <> 'postgres' then
    raise exception 'run private.schedule_jobs() as postgres, not %', current_user using errcode = '42501';
  end if;
  -- Off :00 and :30 (SOLAR-711): the edge platform is crowded at round minutes, and the reader's
  -- minute starts there. Every-minute jobs stay; jobs every 5 or 15 minutes, hourly or daily, don't
  -- start on a multiple of 5.
  for j in select * from (values
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '4-59/5 * * * *',     $c$select billing.delete_due()$c$),
    -- every 3 minutes, 04:01-05:58 UTC (40 calls; was 24 every 5): at 5-10 s a charge one call starts
    -- about 175, so 5,000 due renewals fit one window. 3 minutes, not 2: a call ends inside 150 s, so
    -- two never overlap (SOLAR-719). Its last start is billing.next_run_at's 05:58.
    ('billing-run',          '1-58/3 4-5 * * *',   $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
    ('ensure-partitions',    '7 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '6 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
    -- hourly; each plant in its own first hour, so ~00:11 at the plant (SOLAR-794)
    ('history-totals',       '11 * * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '7-59/15 * * * *',    $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    -- SOLAR-757: error reports over 364 days
    ('client-errors-trim', '48 4 * * *',         $c$call private.client_errors_trim()$c$),
    -- messages and config changes after a year, gap marks after 90 days (SOLAR-794)
    ('retention-trim',       '53 4 * * *',         $c$call private.retention_trim()$c$),
    -- SOLAR-712: the admin page's numbers; off the other five-minute jobs' minutes
    ('admin-snapshot',       '3-58/5 * * * *',     $c$select private.admin_snapshot_take()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    -- SOLAR-790: each plant's inverter caps and its last two days of blocks, rebuilt from raw
    ('blocks-nightly',       '23 3 * * *',         $c$call plants.blocks_nightly()$c$),
    -- each inverter's hold, worked out once an hour for every reader (SOLAR-790)
    ('holds-hourly',         '47 * * * *',         $c$call private.holds_refresh_all()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(31)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice; grid-off: its table had no reader (SOLAR-794)
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy', 'grid-off');
end $function$;

revoke all on procedure private.retention_trim() from public, anon, authenticated;
revoke all on function plants.config_changes_trim() from public, anon, authenticated;

drop function private.grid_off_update_all();
drop function private.grid_off_update(bigint, bigint);
drop table public.grid_off;
drop table private.grid_off_progress;

-- the jobs (history-totals hourly, retention-trim, grid-off gone): run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
