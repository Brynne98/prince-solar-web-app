-- SOLAR-712: the admin page's Overview and System. The numbers that take a scan are worked out every
-- 5 minutes into one row (private.admin_snapshot); the page reads the last one. SunSynk requests are
-- read from plants.brand_calls, already added up. Test users (private.test_users) and their plants are
-- left out of the counts. Kept: the last hour's rows, and the first row of each of the last 8 UTC days
-- for the database's growth.
-- Going back: schedule_jobs' body in 0346, then call it; cron.unschedule('admin-snapshot'); drop the
-- functions and the table.

begin;
set local lock_timeout = '5s';   -- a busy table: fails cleanly and is run again

create table private.admin_snapshot (
  at       timestamptz primary key,
  db_bytes bigint not null,
  data     jsonb not null
);
alter table private.admin_snapshot enable row level security;
revoke all on private.admin_snapshot from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION plants.calls_since(p_day date)
 RETURNS TABLE(day date, kind text, calls bigint, failed bigint, ms bigint, ms_max integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- requests to the brands per day and type (a shared plant's count with their type), the same
  -- failures as calls_on
  select k.day, regexp_replace(k.kind, '^share:', ''), sum(k.calls)::bigint,
         coalesce(sum(k.calls) filter (where k.result in ('429', '403_throttle', '5xx', 'network', 'timeout')), 0)::bigint,
         sum(k.ms_total)::bigint, max(k.ms_max)
    from plants.brand_calls k where k.day >= p_day and k.brand <> ''
   group by 1, 2
$function$;
revoke all on function plants.calls_since(date) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.admin_jobs(p_prev jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  top bigint;
  seen bigint := coalesce((p_prev->>'top')::bigint, 0);
  open bigint;
  jobs jsonb;
  reader jsonb;
begin
  -- plpgsql: a local stack has no pg_cron
  if to_regclass('cron.job_run_details') is null then return null; end if;
  -- in one look: the newest run, and the first still to end. One cut off never ends, so: a day at most,
  -- and 5,000 runs for one with no start time yet.
  select coalesce(max(x.top), 0), min(r.runid) into top, open
    from (select max(d.runid) as top from cron.job_run_details d) x
    left join cron.job_run_details r on r.runid > case when x.top < seen then 0 else seen end and r.runid > x.top - 5000
     and r.status not in ('succeeded', 'failed') and (r.start_time is null or r.start_time > now() - interval '1 day');
  if top < seen then seen := 0; p_prev := null; end if;   -- a restored copy numbers its runs again
  -- the reader's own time: cron only waits and sends its calls
  select jsonb_build_object('last', r.started, 'seconds', r.s, 'failed', r.failed) into reader
    from (select min(p.started_at) started, round(extract(epoch from max(p.finished_at) - min(p.started_at))::numeric, 1) s,
                 bool_or(p.error is not null) failed
            from private.poll_runs p where p.minute > now() - interval '15 minutes'
           group by p.minute having bool_and(p.finished_at is not null) and count(*) >= max(p.shards) order by p.minute desc limit 1) r;
  -- the runs since the last snapshot, by run number; a job with none keeps what was known of it
  with runs as (
    select distinct on (r.jobid) r.jobid, r.start_time, r.end_time, r.status
      from cron.job_run_details r
     where r.runid > seen and r.status in ('succeeded', 'failed')
     order by r.jobid, r.runid desc
  )
  select coalesce(jsonb_object_agg(j.jobname, jsonb_build_object(
           'schedule', j.schedule, 'active', j.active,
           'last', case when r.jobid is null then p_prev->'jobs'->j.jobname->'last' else to_jsonb(r.start_time) end,
           'status', case when r.jobid is null then p_prev->'jobs'->j.jobname->'status' else to_jsonb(r.status) end,
           -- a job that waits or only sends a call: its work runs elsewhere and its time is not kept
           'seconds', case when j.command ~ 'call_fn|reader_watch|reader_call|pg_sleep' then null
                           when r.jobid is null then p_prev->'jobs'->j.jobname->'seconds'
                           else to_jsonb(round(extract(epoch from r.end_time - r.start_time)::numeric, 1)) end,
           -- and the answer to its last call
           'call', c.outcome)), '{}')
    into jobs
    from cron.job j
    left join runs r on r.jobid = j.jobid
    left join lateral (
      -- the last calls answered, sent together (one transaction)
      select case when bool_or(x.outcome <> 'ok') then 'failed' when count(*) > 0 then 'ok' end as outcome
        from (select f.outcome, f.at, max(f.at) over () as last from private.fn_calls f
               where f.outcome is not null
                 and f.fn = substring(j.command from 'call_fn\(''([^/'']+)')
                            || coalesce(':' || coalesce(substring(j.command from '"task":"(\w+)"'),
                                                         substring(j.command from '''task'', ''(\w+)''')), '')) x
       where x.at = x.last
    ) c on true
   where j.jobname is not null;
  return jsonb_build_object('top', coalesce(open - 1, top), 'jobs', jobs, 'reader', reader);
end $function$;
revoke all on function private.admin_jobs(jsonb) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.admin_live_plants()
 RETURNS TABLE(plant bigint, user_id uuid, chosen_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- plants read now for an account that is no test user's; a shared plant once, for the first that chose it
  with seat as (
    select se.account, se.plant, se.chosen_at, a.user_id from billing.seats se join billing.accounts a on a.id = se.account
     where se.closed_at is null and se.chosen_at <= now() and not private.history_deleting(se.plant)
       and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
  )
  select distinct on (se.plant) se.plant, se.user_id, se.chosen_at
    from seat se
    join billing.accounts_live(array(select distinct s.account from seat s), now()) l
      on l.account = se.account and l.live and not l.must_choose
   where billing.has_route(se.account, se.plant, true)
   order by se.plant, se.chosen_at, se.account
$function$;
revoke all on function private.admin_live_plants() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.admin_snapshot_take()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  prev jsonb := (select s.data->'cron' from private.admin_snapshot s order by s.at desc limit 1);
  today timestamptz := (now() at time zone plants.market_tz())::date::timestamp at time zone plants.market_tz();
  d jsonb;
  quiet jsonb;
  n_plants int;
  n_sending int;
  hour bigint := extract(epoch from now() - interval '60 minutes')::bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy changes nothing (0339)
  -- none for 60 minutes is not sending (as email_sweep, SOLAR-772)
  with live as (
    select * from private.admin_live_plants()
  ), last as (
    select l.*, (select a.ts from public.agg_minute a where a.plant_id = l.plant order by a.ts desc limit 1) as ts from live l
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
    'tables', (select jsonb_agg(jsonb_build_object('name', x.name, 'bytes', x.bytes) order by x.bytes desc)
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
                       order by 2 desc limit 8) x),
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
revoke all on function private.admin_snapshot_take() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.admin_server()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the last snapshot's size and connections; growth a day, from the oldest row kept, once a day apart
  select jsonb_build_object('at', l.at, 'bytes', l.db_bytes, 'connections', l.data->'connections', 'connections_max', l.data->'connections_max',
           'growth', (select round((l.db_bytes - f.db_bytes) / (extract(epoch from l.at - f.at) / 86400))
                        from (select * from private.admin_snapshot order by at limit 1) f where f.at <= l.at - interval '1 day'))
    from (select * from private.admin_snapshot order by at desc limit 1) l
$function$;
revoke all on function private.admin_server() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.admin_requests()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the last 8 days' requests, today last; a day with no row was not counted
  with t as (select (now() at time zone plants.market_tz())::date as d),
       c as materialized (select k.* from t cross join lateral plants.calls_since(t.d - 7) k)
  select jsonb_build_object(
    'days', (select jsonb_agg(jsonb_build_object('day', g::date, 'calls', (select sum(c.calls) from c where c.day = g::date)) order by g)
               from t cross join lateral generate_series(t.d - 7, t.d, interval '1 day') g),
    'failed', (select sum(c.failed) from c, t where c.day > t.d - 7),
    'slowest_ms', (select max(c.ms_max) from c, t where c.day = t.d),
    'kinds', (select coalesce(jsonb_agg(jsonb_build_object('kind', c.kind, 'calls', c.calls, 'ms', round(c.ms::numeric / nullif(c.calls, 0)))
                                        order by c.calls desc, c.kind), '[]') from c, t where c.day = t.d - 1))
$function$;
revoke all on function private.admin_requests() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_home()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare out jsonb;
begin
  perform private.require_admin();
  with st as materialized (select x.*, x as row, u.email from private.admin_states() x join auth.users u on u.id = x.user_id)
  select jsonb_build_object(
    'now', now(),
    'snapshot', (select s.data - 'cron' - 'tables' - 'errors' from private.admin_snapshot s order by s.at desc limit 1),
    'server', private.admin_server(),
    'requests', private.admin_requests(),
    -- live, so a plan given or a payment made shows at once, and the numbers are those of the lists they open
    'counts', private.admin_counts(array(select st.row from st)),
    'plants', (select count(distinct up.plant_id) from plants.user_plants up
                where up.share_gone_at is null and not exists (select 1 from private.test_users t where t.user_id = up.user_id)),
    'next', (select jsonb_object_agg(x.grp, x.ends) from (select s.grp, min(s.ends_at) as ends from st s where s.grp in ('free_week', 'free_plan') group by s.grp) x),
    'links', (select jsonb_build_object('open', count(*) filter (where billing.plan_link_status(l) = 'open'),
                                        'waiting', count(*) filter (where billing.plan_link_status(l) = 'used' and l.started_at is null and not exists (
                                          select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id where a.id = l.claimed_by)
                                          and l.claimed_by is not null))
                from billing.plan_links l where l.cancelled_at is null and l.started_at is null),
    'refused', (select coalesce(jsonb_agg(jsonb_build_object('user', s.user_id, 'email', s.email) order by s.email), '[]')
                  from (select * from st where grp = 'refused' order by email limit 20) s),
    'ending_n', (select count(*) from st s where s.grp = 'free_plan' and s.ends_at <= now() + interval '7 days'),
    'ending', (select coalesce(jsonb_agg(jsonb_build_object('user', s.user_id, 'email', s.email, 'ends', s.ends_at) order by s.ends_at), '[]')
                 from (select * from st where grp = 'free_plan' and ends_at <= now() + interval '7 days' order by ends_at limit 20) s)) into out;
  return out;
end $function$;
revoke all on function public.admin_home() from public, anon;
grant execute on function public.admin_home() to authenticated;

CREATE OR REPLACE FUNCTION public.admin_plants(p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare out jsonb;
begin
  perform private.require_admin();
  -- every plant a person who is no test user has linked, once, by name; the last reading only of those shown
  with mine as (
    select distinct on (up.plant_id) up.plant_id, up.user_id, up.plant_name, l.plant is not null as read
      from plants.user_plants up left join private.admin_live_plants() l on l.plant = up.plant_id
     where up.share_gone_at is null and not exists (select 1 from private.test_users t where t.user_id = up.user_id)
     order by up.plant_id, (l.user_id = up.user_id) desc nulls last, up.linked_at, up.user_id
  ), page as (select * from mine order by lower(plant_name), plant_id limit 100 offset greatest(coalesce(p_offset, 0), 0))
  select jsonb_build_object('total', (select count(*) from mine),
           'plants', coalesce(jsonb_agg(jsonb_build_object('id', p.plant_id, 'user', p.user_id, 'email', u.email, 'name', p.plant_name, 'plant', i.vendor_id, 'read', p.read,
             'last', case when p.read then (select to_timestamp(a.ts) from public.agg_minute a where a.plant_id = p.plant_id order by a.ts desc limit 1) end)
             order by lower(p.plant_name), p.plant_id), '[]'))
    into out from page p join plants.plant_info i on i.id = p.plant_id join auth.users u on u.id = p.user_id;
  return out;
end $function$;
revoke all on function public.admin_plants(integer) from public, anon;
grant execute on function public.admin_plants(integer) to authenticated;

CREATE OR REPLACE FUNCTION public.admin_system()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform private.require_admin();
  return jsonb_build_object(
    'now', now(),
    'snapshot', (select jsonb_build_object('cron', case jsonb_typeof(s.data->'cron') when 'object' then (s.data->'cron') - 'top' end, 'tables', s.data->'tables', 'errors', s.data->'errors')
                   from private.admin_snapshot s order by s.at desc limit 1),
    'server', private.admin_server(),
    'requests', private.admin_requests(),
    'alarms', (select coalesce(jsonb_agg(jsonb_build_object('name', c.name, 'since', c.since) order by c.since desc), '[]')
                 from private.job_checks c where c.failing),
    'feedback', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'at', f.created_at, 'user', u.id, 'email', u.email,
                                                              'message', f.message, 'image', f.has_image) order by f.id desc), '[]')
                   from (select * from private.feedback order by id desc limit 20) f left join auth.users u on u.id = f.user_id),
    'done', private.admin_done());
end $function$;
revoke all on function public.admin_system() from public, anon;
grant execute on function public.admin_system() to authenticated;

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
    ('history-totals',       '15 2 * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('grid-off',             '10 4 * * *',         $c$select private.grid_off_update_all()$c$),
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
    -- SOLAR-712: the admin page's numbers; off the other five-minute jobs' minutes
    ('admin-snapshot',       '3-58/5 * * * *',     $c$select private.admin_snapshot_take()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(31)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy');
end $function$;

-- the job: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
