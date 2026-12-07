-- SOLAR-847: billing.alerts' many_switches skips an account that has been deleted (a delete_account
-- event at or before p_at): nobody is left to act on. Testers stay counted.
-- SOLAR-843: history.take hands out day steps one at a time across the fleet, HISTORY_DAY_GAP_S
-- (default 8 s) apart; history-check moves from :06 to :36, off the local day turn.
begin;

CREATE OR REPLACE FUNCTION billing.alerts(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(a order by a->>'kind', a->>'ref'), '[]'::jsonb) from (
    select jsonb_build_object('kind', 'attempt_pending', 'ref', pa.reference, 'since', pa.created_at, 'status', pa.status) a
      from billing.payment_attempts pa
     where pa.status in ('created', 'pending', 'unknown') and pa.created_at <= p_at - interval '1 hour'
    union all
    select jsonb_build_object('kind', 'refund_failed', 'ref', r.reference, 'id', r.id, 'tries', r.tries, 'error', r.last_error)
      from billing.refunds r
     -- one being sent again is still the failed one (SOLAR-759); owed over a day: the job never sent it
     where (r.status = 'failed' or (r.status = 'sending' and (r.tries > 1 or r.last_error is not null))
            or (r.status in ('due', 'sending') and r.created_at <= p_at - interval '26 hours'))
       and not billing.refund_held(r)
    union all
    -- owed, and held by a dispute on its payment (SOLAR-766)
    select jsonb_build_object('kind', 'refund_held', 'ref', r.reference, 'id', r.id, 'since', r.created_at)
      from billing.refunds r where r.status in ('due', 'failed', 'sending', 'pending') and billing.refund_held(r)
    union all
    -- 0272: emails wait in msg.outbox (both lanes). Late is from the event's due_at: a retry
    -- moves not_before on, so a row that keeps failing would never look an hour late. A "back"
    -- held for its "down", or held by billing (SOLAR-682), is not stuck; a stuck "down" counts on
    -- its own. Leased rows count.
    select jsonb_build_object('kind', 'outbox_backlog', 'ref', 'msg_email', 'waiting', count(*), 'oldest_due', min(q.due_at))
      from msg.outbox o join public.email_queue q on q.id = o.event_id
     where o.channel = 'email' and o.status = 'queued' and q.due_at <= p_at - interval '1 hour'
       and msg.email_guard(o) is distinct from 'wait'
    having count(*) > 0
    union all
    -- the history checks run on the few plants the cheap tests leave (materialized: pushed down into
    -- the plant scan they ran on every plant, 3 s of a pass with an 8 s limit, SOLAR-703)
    select jsonb_build_object('kind', 'history_unprotected', 'ref', c.id::text, 'delete_at', c.delete_at)
      from (select p.id, ps->'delete_at' delete_at
              from plants.plant_info p cross join lateral billing.plant_state(p.id, p_at) ps
              left join billing.plant_facts f on f.plant = p.id
             where f.history_purged_at is null and ps->>'delete_at' is not null
               and (ps->>'delete_at')::timestamptz <= p_at - interval '1 hour'
             offset 0) c
     where not billing.payment_hold(c.id, p_at) and billing.has_history(c.id)
    union all
    -- history no seat holds, the last seat closed over an hour ago: the delete job missed it
    select jsonb_build_object('kind', 'history_unprotected', 'ref', c.id::text, 'closed_at', c.closed_at)
      from (select p.id, max(se.closed_at) closed_at
              from plants.plant_info p join billing.seats se on se.plant = p.id
              left join billing.plant_facts f on f.plant = p.id
             where f.history_purged_at is null
               and not exists (select 1 from billing.seats o where o.plant = p.id and o.closed_at is null)
             group by p.id
            having max(se.closed_at) <= p_at - interval '1 hour'
            offset 0) c
     where not billing.payment_hold(c.id, p_at) and billing.has_history(c.id)
    union all
    -- more members on an offer than its cap: payments that landed after their place lapsed (SOLAR-683)
    select jsonb_build_object('kind', 'offer_over_cap', 'ref', o.code, 'members', count(distinct s.account), 'cap', o.max_members)
      from billing.offers o join billing.subscriptions s on s.offer = o.code
     where o.max_members is not null
       and not exists (select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id where a.id = s.account)
     group by o.code, o.max_members having count(distinct s.account) > o.max_members
    union all
    -- a notice stored but still not processed a day on: the job's replays failed too (SOLAR-683)
    select jsonb_build_object('kind', 'event_unprocessed', 'ref', e.event_type || ':' || e.entity_id, 'id', e.id, 'since', e.received_at,
                              'error', e.last_error)
      from billing.payment_events e
     where e.processed_at is null and e.received_at <= p_at - interval '1 day' and e.received_at > p_at - interval '30 days'
    union all
    select jsonb_build_object('kind', 'many_switches', 'ref', e.account::text, 'switches', count(*))
      from billing.account_events e
     where e.kind = 'set_chosen_plants' and e.at > p_at - interval '7 days' and e.at <= p_at
       and e.before->'plants' is distinct from e.after->'plants'
       -- a deleted account has nobody left to act on (SOLAR-847)
       and not exists (select 1 from billing.account_events d
                        where d.account = e.account and d.kind = 'delete_account' and d.at <= p_at)
     group by e.account having count(*) > 6
    union all
    select jsonb_build_object('kind', 'job_quiet', 'ref', j.job, 'last_run_at', h.last_run_at)
      from billing.switch_over so
     cross join (values ('delete', interval '30 minutes'), ('history', interval '10 minutes'),
                        ('billing-run', interval '26 hours')) j (job, quiet)
      left join billing.job_heartbeats h on h.job = j.job
     -- the delete job counts only once started (billing.start_delete_job, DEPLOY.md step 7)
     where (j.job <> 'delete' or h.job is not null)
       and coalesce(h.last_run_at, so.switched_at) <= p_at - j.quiet
  ) x
$function$;

-- the gate's look back: day steps taken in the last few seconds
create index if not exists days_taken on history.days (taken_at);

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
  -- SOLAR-843: day steps (a day's build and writes) one at a time across the fleet, this many
  -- seconds apart, so an import or a check's run of days never floods the database at once;
  -- below 0, no gate (one day step per login, as before)
  gap_s int := history.setting('HISTORY_DAY_GAP_S', 8);
  gap interval := make_interval(secs => greatest(gap_s, 0));
  day_ok boolean;
  gate boolean := false;
begin
  if p_shards < 1 or p_shard < 0 or p_shard >= p_shards then
    raise exception 'history.take: shard % of %', p_shard, p_shards;
  end if;
  if p_shard = 0 then perform history.tidy(p_at); end if;
  used := coalesce((select hc.calls from history.calls hc where hc.minute = date_trunc('minute', p_at) and hc.shard = p_shard), 0);
  used0 := used;
  -- one take decides at a time: another shard's take waits up to ~1 s for this one to commit, then
  -- reads with a fresh snapshot (its own statement after the lock), so it sees this one's claim.
  -- Not longer: a take held up behind a busy row (history.calls) would hold every shard's; past
  -- it, this take hands out no day step and the worker looks again in 5 s (history.next_due).
  -- None in flight, and the last one taken at least the gap ago (a delayed call's earlier p_at
  -- still sees a later take)
  if gap_s >= 0 then
    for i in 1 .. 20 loop
      gate := pg_try_advisory_xact_lock(hashtext('history.day_gate'), 0);
      exit when gate;
      perform pg_sleep(0.05);
    end loop;
  end if;
  day_ok := gap_s < 0
            or gate
               and not exists (select 1 from history.days d where d.status = 'queued' and d.claimed_until > p_at)
               and not exists (select 1 from history.days d where d.taken_at > p_at - gap);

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
          where day_ok and d.status = 'queued' and d.import is null and d.due_at <= p_at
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
          where day_ok and imp is not null and d.import = imp and d.status = 'queued' and d.due_at <= p_at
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
      if r.k = 'day' and gap_s >= 0 then day_ok := false; end if;   -- one day step a take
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


CREATE OR REPLACE FUNCTION history.next_due(p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with r as (select distinct rr.plant from billing.reading_routes(p_at) rr),
  n as (select least(
           (select min(i.next_at) from history.imports i
             where i.status = 'open' and i.started_at is not null and i.plant in (select r.plant from r)),
           -- one not started yet: due now (the day gate can hold it back a few seconds, SOLAR-843)
           (select min(i.requested_at) from history.imports i
             where i.status = 'open' and i.started_at is null and i.plant in (select r.plant from r)),
           (select min(d.due_at) from history.days d
             where d.status = 'queued' and d.import is null and (d.claimed_until is null or d.claimed_until <= p_at)
               and d.plant in (select r.plant from r)),
           (select min(t.due_at) from history.totals t
             where (t.claimed_until is null or t.claimed_until <= p_at) and t.plant in (select r.plant from r))) as at)
  -- null when nothing is due (greatest(0, null) would read 0: due now, and the worker looked again
  -- every 5 s for nothing)
  select case when n.at is null then null else greatest(0, ceil(extract(epoch from n.at - p_at)))::integer end from n
$function$;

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
    -- :36, off the local day turn (22:00 UTC = 00:00 SAST) the :06 run met (SOLAR-843)
    ('history-check',        '36 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
    -- hourly; each plant queued once a local day after 00:10 (history.totals_queue)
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
    -- SOLAR-794: old rows past their keep
    ('retention-trim',       '53 4 * * *',         $c$call private.retention_trim()$c$),
    -- SOLAR-712: the admin page's numbers; off the other five-minute jobs' minutes
    ('admin-snapshot',       '3-58/5 * * * *',     $c$select private.admin_snapshot_take()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    -- SOLAR-790: each plant's inverter caps and its last two days of blocks, rebuilt from raw
    ('blocks-nightly',       '23-59 3 * * *',      $c$call plants.blocks_nightly(true)$c$),
    -- each inverter's hold, worked out once an hour for every reader (SOLAR-790)
    ('holds-hourly',         '47 * * * *',         $c$call private.holds_refresh_all()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(8)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy',
    -- SOLAR-794: its tables went in SOLAR-790
    'grid-off',
    -- SOLAR-790 plan 3b: public.agg_minute is no longer written
    'agg-minute-rollup');
end $function$;


-- the jobs (history-check to :36): run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
