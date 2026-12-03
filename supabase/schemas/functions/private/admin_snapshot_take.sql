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
  -- plants read now by an account that is no test user's, and their last minute: none for 60 minutes is
  -- not sending (as email_sweep, SOLAR-772). A shared plant counts once, with one such account's name for it.
  with seat as (
    select se.account, se.plant, se.chosen_at, a.user_id from billing.seats se join billing.accounts a on a.id = se.account
     where se.closed_at is null and se.chosen_at <= now() and not private.history_deleting(se.plant)
       and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
  ), live as (
    select distinct on (se.plant) se.plant, se.user_id, se.chosen_at
      from seat se
      join billing.accounts_live(array(select distinct s.account from seat s), now()) l
        on l.account = se.account and l.live and not l.must_choose
     where billing.has_route(se.account, se.plant, true)
     order by se.plant, se.chosen_at, se.account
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
    'accounts', (select jsonb_build_object('n', count(*), 'week', count(*) filter (where u.created_at > now() - interval '7 days'))
                   from auth.users u where not exists (select 1 from private.test_users t where t.user_id = u.id)),
    'plants', jsonb_build_object('n', n_plants, 'sending', n_sending),
    'quiet', quiet,
    -- plans running now and not refused, and what they bring in a month; a yearly one counts a twelfth
    'paying', (select jsonb_build_object('n', count(distinct s.account), 'month_minor',
                 coalesce(round(sum((s.amount_minor + s.extra_places * s.extra_place_minor)
                                    / case s.interval when 'year' then 12.0 else 1.0 end)), 0))
                 from billing.subscriptions s join billing.accounts a on a.id = s.account
                cross join lateral billing.account_status(s.account, now()) st
                where s.status <> 'ended' and st.sub = s.id and st.state = 'active'
                  and not exists (select 1 from private.test_users t where t.user_id = a.user_id)),
    'free', (select count(distinct g.account) from billing.grants g join billing.accounts a on a.id = g.account
              where g.starts_at <= now() and (g.ends_at is null or g.ends_at > now())
                and not exists (select 1 from private.test_users t where t.user_id = a.user_id)),
    -- accounts made in the last 30 days, and how far each got
    'funnel', (select jsonb_build_object(
                 'signed_up', count(*),
                 'linked', count(*) filter (where x.linked),
                 'on_plan', count(*) filter (where coalesce(x.ends <= now(), true) and x.state in ('active', 'past_due')),
                 'paid', count(*) filter (where x.paid))
                 from (select a.trial_ends_at as ends, st.state,
                              exists (select 1 from plants.user_plants up where up.user_id = u.id)
                              or exists (select 1 from billing.seats se where se.account = a.id) as linked,
                              exists (select 1 from billing.invoices i join billing.payment_attempts pa on pa.invoice = i.id
                                       where i.account = a.id and pa.status = 'success' and pa.amount_minor > 0) as paid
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
