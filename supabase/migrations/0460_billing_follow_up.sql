-- SOLAR-1014. Never overwrite schedules introduced after this branch point.
-- Recompose the full definition against the integration base if the schedule changed.
do $$ begin
  if (select md5(prosrc) from pg_proc where oid='private.schedule_jobs'::regproc) <> 'ff80ae45f45960321487069b9e42af50' then
    raise exception 'schedule_jobs changed: reconcile the full schedule before applying 0460';
  end if;
end $$;

alter table billing.payment_attempts add column follow_up_after timestamptz, add column verify_lease_until timestamptz;
alter table billing.refunds add column pending_since timestamptz;
CREATE OR REPLACE FUNCTION billing.refund_pending_since()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
begin
  -- A repeated notice must not restart the 48-hour clock. For rows already
  -- pending before this migration the last update is a conservative bound.
  new.pending_since := case
    when new.status <> 'pending' then null
    when tg_op = 'UPDATE' and old.status = 'pending' then coalesce(old.pending_since, old.updated_at)
    else new.updated_at end;
  return new;
end $function$;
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
    select jsonb_build_object('kind', 'refund_pending', 'ref', r.reference, 'id', r.id,
                              'since', coalesce(r.pending_since, r.updated_at))
      from billing.refunds r
     where r.status = 'pending' and coalesce(r.pending_since, r.updated_at) <= p_at - interval '48 hours'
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
CREATE OR REPLACE FUNCTION billing.verify_unanswered(p_reference text, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare att billing.payment_attempts; inv billing.invoices;
begin
  -- on hold for the way back (billing.pause_payments): no try changes, as in apply_payment
  lock table billing.payments_pause in share mode;
  if exists (select 1 from billing.payments_pause) then
    raise exception 'payments are on hold for an update' using errcode = '55000';
  end if;
  select * into att from billing.payment_attempts where reference = p_reference;
  if not found then return jsonb_build_object('action', 'ignored'); end if;
  select * into inv from billing.invoices where id = att.invoice;
  if inv.account is not null then perform billing.lock_account(inv.account); end if;
  select * into att from billing.payment_attempts where id = att.id for update;
  if att.status not in ('created', 'pending', 'unknown') then return jsonb_build_object('action', 'unanswered'); end if;
  -- A transport failure must not turn minute-level due checks into minute-level retries.
  -- Keep this separate from the payment lease and the first unanswered timestamp.
  update billing.payment_attempts set follow_up_after = p_at + interval '1 hour' where id = att.id;
  -- a saved-card charge waits for the card service however long (B16): marked, so the daily run asks the
  -- others first next time
  if att.channel = 'saved_card' then
    update billing.payment_attempts set verify_unanswered_at = p_at where id = att.id;
    return jsonb_build_object('action', 'unanswered');
  end if;
  if att.channel <> 'card_page' or inv.kind not in ('renewal', 'owed') then
    return jsonb_build_object('action', 'unanswered');
  end if;
  if p_at >= billing.card_page_end(att, inv) then   -- null (no end yet): marked unanswered below
    update billing.payment_attempts
       set status = 'failed', gateway_response = 'timeout: no final answer by the page''s end',
           settled_at = p_at, claimed_until = null, verified_processing = false, verify_unanswered_at = null
     where id = att.id;
    return jsonb_build_object('action', 'failed', 'kind', inv.kind, 'declined', false, 'hard', false);
  end if;
  update billing.payment_attempts set verify_unanswered_at = coalesce(verify_unanswered_at, p_at) where id = att.id;
  return jsonb_build_object('action', 'unanswered');
end $function$;
CREATE OR REPLACE FUNCTION billing.run_batch(p_at timestamp with time zone, p_follow_up boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  r record;
  one jsonb;
  charges jsonb := '[]';
  steps jsonb := '{}';
  verify jsonb;
  refunds jsonb;
begin
  if not pg_try_advisory_xact_lock(hashtext('billing.run')) then return jsonb_build_object('busy', true); end if;
  -- the way back from the switch is under way (billing.pause_payments): nothing is charged
  lock table billing.payments_pause in share mode;
  if exists (select 1 from billing.payments_pause) then return jsonb_build_object('busy', true); end if;
  -- Nothing is failed here without asking the provider: a try with no answer is verified (below), and
  -- only the card service's final answer settles a saved-card charge, however long (B16; alerted
  -- as attempt_pending). Every change to a try goes through apply_payment under its account lock.
  -- tries whose lease ran out: the card service is asked before anything new is charged
  if p_follow_up then
    -- The batch lock ends before Edge calls the provider. Reserve the selected
    -- follow-ups across adjacent ticks, without extending the payment or history
    -- lease. A dropped worker or an unstarted item becomes eligible again.
    with due as materialized (
      select id, reference, created_at, verify_unanswered_at from billing.payment_attempts
       where status in ('created', 'pending', 'unknown') and claimed_until <= p_at
         and (verify_lease_until is null or verify_lease_until <= p_at)
         and (follow_up_after is null or follow_up_after <= p_at)
       order by verify_unanswered_at nulls first, created_at, id limit 200 for update skip locked
    ), reserved as (
      update billing.payment_attempts pa set verify_lease_until = p_at + interval '2 minutes'
       from due where pa.id = due.id
    )
    select coalesce(jsonb_agg(reference order by verify_unanswered_at nulls first, created_at, id), '[]')
      into verify from due;
  else
    -- run_one takes account locks below. Locking attempts here first would
    -- invert apply_payment's account-before-attempt order.
    select coalesce(jsonb_agg(reference order by verify_unanswered_at nulls first, created_at, id), '[]')
      into verify from (
        select id, reference, created_at, verify_unanswered_at from billing.payment_attempts
         where status in ('created', 'pending', 'unknown') and claimed_until <= p_at
           and (verify_lease_until is null or verify_lease_until <= p_at)
         order by verify_unanswered_at nulls first, created_at, id limit 200
      ) due;
  end if;
  -- Only the daily run may create charges or advance a subscription.
  if not p_follow_up then
    for r in select id from billing.subscriptions where status in ('active', 'past_due')
                and started_at <= p_at order by account loop      -- not one booked for a free plan's end
      exit when jsonb_array_length(charges) >= 300;
      one := billing.run_one(r.id, p_at);
      continue when one is null;
      steps := jsonb_set(steps, array[one->>'step'], to_jsonb(coalesce((steps->>(one->>'step'))::int, 0) + 1));
      if one ? 'charge' then charges := charges || jsonb_build_array(one->'charge'); end if;
    end loop;
  end if;
  -- refunds still to send: only named here, each claimed just before it is sent (claim_refund)
  select coalesce(jsonb_agg(jsonb_build_object('refund', id, 'reference', reference, 'amount_minor', amount_minor)), '[]') into refunds from (
    select r2.id, r2.reference, r2.amount_minor from billing.refunds r2
     where (r2.status in ('due', 'failed', 'sending') or (r2.status = 'pending' and r2.bank_back <> '{}')) and billing.refund_sendable(r2, p_at)
     order by r2.next_try_at nulls first, r2.created_at limit 200) x;
  return jsonb_build_object('verify', verify, 'charges', charges, 'refunds', refunds, 'steps', steps);
end $function$;
CREATE OR REPLACE FUNCTION billing.run(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  return billing.run_batch(p_at, false);
end $function$;
CREATE OR REPLACE FUNCTION public.billing_v2(p_cmd text, p_args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  acc uuid;
  uid uuid;
  plant_list bigint[];
  mk text;
  out jsonb;
  one jsonb;
  x jsonb;
begin
  if p_args ? 'user' then
    select id into acc from billing.accounts where user_id = (p_args->>'user')::uuid;
    if acc is null and p_cmd <> 'delete_account' then
      mk := coalesce(p_args->>'market', (select min(code) from billing.markets having count(*) = 1));
      if mk is null then raise exception 'which market?' using errcode = '22023'; end if;
      insert into billing.accounts (user_id, market) values ((p_args->>'user')::uuid, mk)
      on conflict (user_id) do nothing;
      select id into acc from billing.accounts where user_id = (p_args->>'user')::uuid;
    end if;
  end if;
  if jsonb_typeof(p_args->'plants') = 'array' then
    plant_list := array(select jsonb_array_elements_text(p_args->'plants')::bigint);
  end if;
  if p_cmd = 'apply_payment' then
    -- for the billing function's counts: the user id, and for a first plan whether it is a return
    out := billing.apply_payment(p_args->>'reference', p_args->'tx');
    if p_args->'claims' is null and out->>'refund' is not null and (out->>'action' = 'refund' or out->>'kind' = 'card_check') then
      one := billing.refund_unclaimed((out->>'refund')::uuid);
      out := out || jsonb_build_object('refund', one->'refund', 'refund_minor', one->'amount_minor');
    end if;
    select a.user_id, a.id into uid, acc from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
      join billing.accounts a on a.id = i.account where pa.reference = p_args->>'reference';
    if out->>'action' = 'applied' and out->>'kind' = 'purchase' then
      out := out || jsonb_build_object('days_since_plan',
        (select extract(day from now() - max(ended_at))::int from billing.subscriptions where account = acc and status = 'ended'));
    end if;
    return out || jsonb_build_object('user', uid);
  end if;
  if p_cmd = 'follow_up' then
    if not private.jobs_on() then return jsonb_build_object('busy', true); end if;
    return billing.run_batch(now(), true);
  end if;
  if p_cmd = 'run' then
    out := billing.run();
    if p_args->'claims' is null and out ? 'refunds' then
      -- one a run: it sends the first it is given, whatever its time budget
      for x in select value from jsonb_array_elements(out->'refunds') loop
        one := billing.refund_unclaimed((x->>'refund')::uuid);
        exit when one is not null;
      end loop;
      out := out || jsonb_build_object('refunds', case when one is null then '[]' else jsonb_build_array(one) end);
    end if;
    return out;
  end if;
  return case p_cmd
    when 'account_state'    then billing.account_state(acc)
    when 'start_checkout'   then billing.start_checkout(acc, p_args->>'plan', p_args->>'interval', null, plant_list, p_due => (p_args->>'due')::int,
                                   p_book => (p_args->>'book')::boolean)
    when 'upgrade'          then billing.upgrade(acc, p_args->>'plan', null, plant_list, p_interval => p_args->>'interval', p_due => (p_args->>'due')::int)
    when 'quote'            then billing.quote(acc, p_args->>'plan', p_args->>'interval')
    when 'downgrade'        then billing.downgrade(acc, p_args->>'plan', null,
                                   array(select jsonb_array_elements_text(coalesce(p_args->'drop', '[]'))::bigint),
                                   p_interval => p_args->>'interval')
    when 'switch_interval'  then billing.switch_interval(acc, p_args->>'interval')
    when 'cancel'           then billing.cancel(acc, p_unpaid => (p_args->>'unpaid')::uuid)
    when 'undo_cancel'      then billing.undo_cancel(acc)
    when 'pay_now'          then billing.pay_now(acc)
    when 'start_card_check' then billing.start_card_check(acc)
    when 'delete_account'   then case when acc is null then jsonb_build_object('deleted', false) else billing.delete_account(acc) end
    when 'begin_attempt'    then billing.begin_attempt((p_args->>'invoice')::uuid, p_args->>'channel', now(), acc)
    when 'renewal_pages'    then billing.renewal_pages(acc)
    when 'verify_unanswered' then billing.verify_unanswered(p_args->>'reference')
    when 'attempt_page'     then coalesce(billing.attempt_page(p_args->>'reference', p_args->>'url'), '{}'::jsonb)
    when 'claim_refund'     then billing.claim_refund((p_args->>'refund')::uuid)
    when 'refund_checked'   then billing.refund_checked((p_args->>'refund')::uuid, (p_args->>'try')::int, (p_args->>'paid')::bigint, p_args->'listed')
    when 'record_refund'    then billing.record_refund((p_args->>'refund')::uuid, p_args->>'error', p_args->>'provider_id', now(), (p_args->>'try')::int)
    when 'record_refund_event' then billing.record_refund_event(p_args->>'reference', p_args->>'status', p_args->>'provider_id',
                                   (p_args->>'amount')::int, p_args->>'reason', now(), p_args->>'provider_ref')
    when 'record_dispute'   then billing.record_dispute(p_args->>'reference', p_args->>'event', p_args->>'status',
                                   (p_args->>'lost')::boolean, (p_args->>'amount')::int, now(), p_args->>'dispute_id')
    when 'event_begin'      then billing.event_begin(p_args->>'provider', p_args->>'type', p_args->>'entity', p_args->>'status', p_args->'payload')
    when 'event_done'       then (select '{}'::jsonb from (select billing.event_done((p_args->>'id')::bigint, p_args->>'error')) x)
    when 'events_to_replay' then billing.events_to_replay()
    -- who opened the try, and the bill it pays (the paid message and its count)
    when 'attempt_user'     then (select jsonb_build_object('user', a.user_id, 'kind', i.kind, 'plan', i.plan,
                                   'plan_name', i.plan_name, 'interval', i.interval,
                                   'changed', i.kind = 'renewal' and i.plan is distinct from
                                     (select x.plan from billing.invoices x where x.subscription = i.subscription
                                         and x.status = 'paid' and x.kind in ('purchase', 'renewal', 'upgrade')
                                         and x.id <> i.id and x.period_start < i.period_start
                                       order by x.period_start desc, x.paid_at desc limit 1))
                                   from billing.payment_attempts pa
                                   join billing.invoices i on i.id = pa.invoice join billing.accounts a on a.id = i.account
                                  where pa.reference = p_args->>'reference')
  end;
end $function$;
CREATE OR REPLACE FUNCTION private.billing_follow_up_due(p_at timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- Mirror run_batch's eligibility. Claims and the pause are checked again by the worker.
  select not exists (select 1 from billing.payments_pause) and (
    exists (select 1 from billing.payment_attempts
             where status in ('created', 'pending', 'unknown') and claimed_until <= p_at
       and (verify_lease_until is null or verify_lease_until <= p_at)
       and (follow_up_after is null or follow_up_after <= p_at))
    or exists (select 1 from billing.refunds r
                where (r.status in ('due', 'failed', 'sending') or (r.status = 'pending' and r.bank_back <> '{}'))
                  and billing.refund_sendable(r, p_at)))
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
    -- SOLAR-1008: called only when a login's daily sync minute is now or the share login retry is due
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000) where private.sync_due()$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '4-59/5 * * * *',     $c$select billing.delete_due()$c$),
    -- every 3 minutes, 04:01-05:58 UTC (40 calls; was 24 every 5): at 5-10 s a charge one call starts
    -- about 175, so 5,000 due renewals fit one window. 3 minutes, not 2: a call ends inside 150 s, so
    -- two never overlap (SOLAR-719). Its last start is billing.next_run_at's 05:58.
    ('billing-run',          '1-58/3 4-5 * * *',   $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- The daily run already follows up payments during hours 4 and 5 UTC.
    ('billing-follow-up',    '* 0-3,6-23 * * *',   $c$select private.call_fn('billing/follow-up', '{}', 120000)
      where private.jobs_on() and private.billing_follow_up_due(now())$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    -- SOLAR-869: the take runs here every minute (its windows and summary keep time); the function is
    -- called only when it gave an email, and takes the same pending one. A restored database takes nothing
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000) where case when private.jobs_on() then public.error_mail_take() is not null end$c$),
    ('ensure-partitions',    '7 3 * * *',          $c$select private.ensure_partitions()$c$),
    -- SOLAR-1008: shards() returns 0 rows when idle; stamp the heartbeat in SQL when jobs are on
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s; select billing.heartbeat('history', now(), '{"handed_out":0}'::jsonb) where private.jobs_on() and not history.work_due()$c$),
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
    ('job-check',            '2-59/5 * * * *',     $c$select private.call_fn('job-check', '{"wait_s": 30}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    -- SOLAR-869: the sweeps run here every minute; the function is called only when an email is due
    ('notify-email',         '* * * * *',          $c$select private.email_sweeps(); select private.call_fn('notify-email', '{}', 55000) where private.email_due()$c$),
    -- SOLAR-869: called only when it has work (private.push_due)
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000) where private.push_due()$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 3)$c$),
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
revoke all on function private.billing_follow_up_due(timestamptz), billing.run_batch(timestamptz, boolean), billing.refund_pending_since()
  from public, anon, authenticated, service_role;
create trigger refund_pending_clock before insert or update on billing.refunds
  for each row execute function billing.refund_pending_since();

do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;
