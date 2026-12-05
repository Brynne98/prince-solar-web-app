-- SOLAR-794 (d): waste and retention.
-- admin_snapshot_take: table sizes once an hour (tables_at), carried between.
-- api_plant_states: only the status fields the plant menu reads, not every plant's figures.
-- private.retention_trim + plants.config_changes_trim: config changes over 364 days, gap marks over
-- 90 days. The message tables and billing events are kept. Its daily cron line is added to
-- private.schedule_jobs by that function's owner (SOLAR-790), as is the grid-off job's removal.
-- Going back: the two functions as the migration before left them; drop the two new ones.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION private.admin_snapshot_take()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  prev jsonb := (select s.data->'cron' from private.admin_snapshot s order by s.at desc limit 1);
  -- the table sizes once an hour (SOLAR-794): sizing every partition takes a lock that waits on the
  -- partition drops; the snapshots between (5 min apart, so 58 min is hourly) carry the last sizes
  sizes jsonb := (select jsonb_build_object('tables', s.data->'tables', 'at', s.data->'tables_at') from private.admin_snapshot s
                   where (s.data->>'tables_at')::timestamptz > now() - interval '58 minutes' order by s.at desc limit 1);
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
-- SOLAR-794: tables that grew for good, trimmed daily (its cron line: SOLAR-790, schedule_jobs' owner): config changes over 364 days old, gap marks
-- over 90 days old (only today's are read). Not the message tables (public.email_queue, msg.outbox,
-- msg.push_sends): their rows are the once-only keys (the history email) and the open alerts that a
-- "back" email and push are paired with, at any age. Billing events (billing.*) are kept.
begin
  if not private.jobs_on() then return; end if;   -- a restored copy deletes nothing (0339)
  perform plants.config_changes_trim();
  commit;
  delete from private.gaps g where g.to_ts < extract(epoch from now() - interval '90 days')::bigint;
  commit;
end $procedure$;

revoke all on procedure private.retention_trim() from public, anon, authenticated;
revoke all on function plants.config_changes_trim() from public, anon, authenticated;

commit;
