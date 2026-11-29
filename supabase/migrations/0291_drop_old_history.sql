-- SOLAR-693: the old history engines' leftovers, one release after 0285 (SOLAR-686 H23). Nothing
-- reads or writes them since 0285: the bookmarks are history.*, the queue is history.days.
--   plant_config.backfill_next, backfill_until, backfill_tries, temp_next, temp_tries
--   billing.history_fetches, billing.history_lanes, private.refill_queue, private.recover_kicks
-- poll_jobs_v2 stops returning the bookmark columns (the reader never read them since 0285); it
-- and schedule_jobs change in a first transaction, the drops in a second (see below).
-- The edge functions recover and sync-plant-energy are deleted at this release (DEPLOY.md).
begin;
set local lock_timeout = '5s';

-- the reader's job list without the old bookmarks (a new return type: drop, then create)
drop function public.poll_jobs_v2(integer, integer, uuid, timestamp with time zone);
CREATE OR REPLACE FUNCTION public.poll_jobs_v2(p_shard integer, p_shards integer, p_account uuid DEFAULT NULL::uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(plant_id bigint, plant_name text, timezone text, batt_positive_means text, has_grid boolean, account_id uuid, user_id uuid, username text, access_token text, access_expires_at bigint, plant_version bigint, brand text, vendor_plant_id text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
begin
  return query
  with pick as (
    select distinct on (r.plant) r.plant, r.lane
      from billing.reading_routes(p_at) r
     order by r.plant, r.via_share, r.since, r.lane
  )
  select p.plant,
         (select lp.plant_name from plants.list_info lp
           where lp.plant = p.plant and lp.plant_name is not null order by lp.last_seen_at desc nulls last limit 1),
         bp.time_zone, c.batt_positive_means, c.has_grid,
         sa.id, sa.user_id, sa.username, tk.access_token, tk.access_expires_at,
         bp.version, bp.brand, bp.vendor_id
    from pick p
    join plants.login_info sa on sa.id = p.lane
    join plants.login_tokens tk on tk.id = sa.id
    join plants.plant_info bp on bp.id = p.plant
    left join plants.settings c on c.plant_id = p.plant
   where case when p_account is not null then sa.id = p_account
              else ('x' || lpad(substr(replace(sa.id::text, '-', ''), 1, 8), 16, '0'))::bit(64)::bigint
                   % greatest(1, p_shards) = p_shard end
   order by p.plant;
end $function$;
revoke all on function public.poll_jobs_v2(integer, integer, uuid, timestamp with time zone) from public, anon, authenticated;
grant execute on function public.poll_jobs_v2(integer, integer, uuid, timestamp with time zone) to service_role;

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
  for j in select * from (values
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '*/5 * * * *',        $c$select billing.delete_due()$c$),
    ('billing-run',          '*/5 4-5 * * *',      $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    ('ensure-partitions',    '0 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '5 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    ('history-totals',       '15 2 * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('grid-off',             '10 4 * * *',         $c$select private.grid_off_update_all()$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '*/15 * * * *',       $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    ('rollup-old-days',      '*/5 5-7 * * *',      $c$call private.rollup_old_days(31)$c$),
    ('reader',               '* * * * *',          $c$select private.call_fn('poll', jsonb_build_object('shard', s.shard, 'shards', s.shards, 'delay_ms', s.delay_ms), 55000) from private.poll_shards() s$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy');
end $function$;

-- the old tables (nothing reads them since 0285) and the old engines' round-robin cursors
drop table billing.history_fetches;
drop table billing.history_lanes;
drop table private.refill_queue;
drop table private.recover_kicks;
delete from public.app_config where key in ('RECOVER_CURSOR', 'SYNC_CURSOR');

commit;

-- The view is select * from plant_config, so it is made again without the columns. A reader call
-- that waits on the view while it is swapped would fail, so the swap starts in the quiet part of
-- a minute: the reader's groups read their job list (poll_jobs_v2, through plants.settings) in
-- its first seconds, the page asks from 12 s. Its own transaction, a few milliseconds long.
-- A hosted project only: a local stack built from migrations has no reader running.
do $$ begin
  if coalesce((select v.decrypted_secret from vault.decrypted_secrets v where v.name = 'functions_url'), '') like '%.supabase.co%' then
    while extract(second from clock_timestamp()) not between 45 and 52 loop perform pg_sleep(0.5); end loop;
  end if;
end $$;
begin;
set local lock_timeout = '5s';
drop view plants.settings;
alter table public.plant_config
  drop column backfill_next, drop column backfill_until, drop column backfill_tries,
  drop column temp_next, drop column temp_tries;
create view plants.settings as select * from public.plant_config;
revoke all on plants.settings from public, anon, authenticated;

commit;
notify pgrst, 'reload schema';
