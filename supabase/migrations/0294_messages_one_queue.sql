-- SOLAR-682, rework step 4: messages. Rules in reports/rework-step-4-messages.md.
--
-- 1. One queue. Billing's emails go through public.email_queue -> msg.outbox like every other
--    email: one lease, retry, pace and send history. billing.outbox_put writes the event; Billing
--    keeps its holds and send-time check (billing.mail_check, called by msg.email_guard) and its
--    facts (billing.mail_facts, read by msg_email_take). billing.outbox, outbox_take and
--    outbox_done go; every row moves to email_queue first, queued ones still to send.
-- 2. A6, one outage, one message: no "readings stopped" while plants.now names a reason with its
--    own message (private.readings_said_elsewhere); no "readings back" just after another "back"
--    said it (msg.folded).
-- 3. Error emails to admin@ by the 28 Nov rules: every note counted (error_notes_add), the email
--    due decided here (error_mail_take), sent directly by error-alert on its own cron job.
--
-- Rewrites billing.outbox's rows into email_queue and drops billing.outbox: take the DEPLOY.md
-- backup (billing.*) first.

-- ---------------------------------------------------------------------------
-- 1. Billing mail into the one queue
-- ---------------------------------------------------------------------------
-- One transaction: no billing email is written, taken or marked while its rows move. The old
-- sender waits here, then finds its functions gone (its row stays in email_queue, sent by the
-- new path).
begin;
lock table billing.outbox in exclusive mode;

create type billing.mail as (
  account uuid, key text, invoice uuid, ref text, dedupe_key text, not_before timestamptz,
  expires_at timestamptz, ended_at timestamptz, created_at timestamptz);

insert into msg.kinds (kind, channel, route, lane, ttl)
select k.key, 'email', 'outbox', 'urgent', interval '7 days' from billing.outbox_kinds k
on conflict (kind, channel) do nothing;

drop function billing.outbox_take(int, timestamptz);
drop function billing.outbox_done(bigint, boolean, text, int, timestamptz, boolean);
drop function billing.outbox_guard(billing.outbox, timestamptz);
drop function billing.plan_ended_facts(billing.outbox);
drop function billing.outbox_put(uuid, text, uuid, text, text, timestamptz, timestamptz, timestamptz);

CREATE OR REPLACE FUNCTION billing.mail_of(q email_queue)
 RETURNS billing.mail
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select row((q.data->>'account')::uuid, q.kind, (q.data->>'invoice')::uuid, q.data->>'ref', q.key, q.due_at,
             (q.data->>'expires_at')::timestamptz, (q.data->>'ended_at')::timestamptz, q.created_at)::billing.mail
$function$;
;

CREATE OR REPLACE FUNCTION billing.plan_ended_facts(o billing.mail)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'ended_at', coalesce(o.ended_at, s.ended_at),
    'reason', (select e.reason from billing.account_events e
                where e.account = o.account and e.kind = 'plan_ended' and e.after->>'sub' = o.ref
                  and (o.ended_at is null or (e.after->>'ended_at')::timestamptz = o.ended_at)
                order by e.at desc, e.id desc limit 1),
    'paid_unknown', exists (select 1 from billing.payment_attempts pa
                             where pa.invoice = (select i.id from billing.invoices i where i.subscription = s.id
                                                    and i.kind = 'renewal' order by i.created_at desc limit 1)
                               and pa.channel = 'card_page' and pa.created_at < coalesce(o.ended_at, s.ended_at)
                               and (pa.status in ('created', 'pending', 'unknown')
                                    or (pa.status = 'failed' and pa.gateway_response like 'timeout: %'))))
    from billing.subscriptions s where s.id::text = o.ref
$function$;
;

CREATE OR REPLACE FUNCTION billing.outbox_guard(o billing.mail, p_at timestamp with time zone)
 RETURNS text
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status;
  inv billing.invoices;
  att billing.payment_attempts;
  ev billing.account_events;
  ms jsonb;
  u uuid;
  pm billing.payment_methods;
begin
  if o.account is null then return 'no account'; end if;
  if o.expires_at is not null and o.expires_at <= p_at then return 'expired'; end if;
  select user_id into u from billing.accounts where id = o.account;
  if u is null then return 'no account'; end if;
  if (select reminder from billing.outbox_kinds where key = o.key) and not public.email_wanted(u, 'reminders') then
    return 'reminders off';
  end if;
  st := billing.account_status(o.account, p_at);
  if o.invoice is not null then select * into inv from billing.invoices where id = o.invoice; end if;
  case o.key
    when 'receipt' then
      if inv.status is distinct from 'paid' then return 'bill not paid'; end if;
    when 'payment_failed' then
      if inv.status is distinct from 'open' then return 'bill settled'; end if;
      if st.state <> 'past_due' then return 'not past due'; end if;
      if st.plan_ends_at <= p_at then return 'past the pay-by date'; end if;
      -- a later try on the same bill has its own email
      if exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id and pa.status = 'failed'
                    and pa.channel in ('saved_card', 'none')
                    and pa.created_at > (select created_at from billing.payment_attempts where id = o.ref::uuid)) then
        return 'a later try';
      end if;
    when 'card_update', 'payment_due' then
      if inv.status is distinct from 'open' then return 'bill settled'; end if;
      if (billing.active_method(o.account)).id is not null then return 'card replaced'; end if;
      if st.state <> 'past_due' then return 'not past due'; end if;
      if st.plan_ends_at <= p_at then return 'past the pay-by date'; end if;
    when 'payment_reminder' then                                                  -- 0276
      return (billing.payment_reminder_check(o.account, o.invoice, p_at)).stop;
    when 'refund' then
      if not exists (select 1 from billing.refunds r where r.id = o.ref::uuid and r.status = 'processed') then
        return 'refund not processed';
      end if;
    when 'plan_ended' then
      if st.state <> 'ended' then return 'plan running again'; end if;
      if (select s.id from billing.subscriptions s where s.account = o.account order by started_at desc limit 1)
         is distinct from o.ref::uuid then return 'a later plan'; end if;
      if o.ended_at is not null
         and (select s.ended_at from billing.subscriptions s where s.id = o.ref::uuid) is distinct from o.ended_at then
        return 'ending no longer current';
      end if;
    when 'change_booked', 'change_undone' then
      select * into ev from billing.account_events where id = o.ref::bigint;
      if exists (select 1 from billing.account_events e where e.account = o.account and e.id > ev.id and e.actor = 'owner'
                    and e.kind in ('cancel', 'undo_cancel', 'downgrade', 'switch_interval')) then
        return 'changed again';
      end if;
      if st.state <> 'active' or st.sub is null then return 'plan not running'; end if;
      ms := billing.money_state(o.account, p_at, st.state);
      if ev.kind = 'cancel' and st.cancel_at is null then return 'cancel undone'; end if;
      if ev.kind = 'undo_cancel' and st.cancel_at is not null then return 'cancelled again'; end if;
      if o.key = 'change_booked' and ev.kind = 'downgrade' and ms->>'next_plan' is distinct from ev.after->>'plan' then
        return 'downgrade changed';
      end if;
      if ev.kind = 'switch_interval' and ms->>'next_interval' is distinct from ev.after->>'interval' then
        return 'interval changed';
      end if;
    when 'card_changed' then
      -- the same card, made active at the time this row was queued for (dedupe_key's last part):
      -- switching back and forth sends one email per real change
      pm := billing.active_method(o.account);
      if pm.id is distinct from o.ref::uuid
         or extract(epoch from coalesce(pm.activated_at, pm.created_at))::bigint::text is distinct from split_part(o.dedupe_key, ':', 3) then
        return 'card replaced';
      end if;
    when 'renewal_soon' then
      if st.state <> 'active' or st.cancel_at is not null or st.sub is distinct from o.ref::uuid then return 'not renewing'; end if;
    when 'card_expiring' then
      if (billing.active_method(o.account)).id is distinct from o.ref::uuid then return 'card replaced'; end if;
      if not (billing.money_state(o.account, p_at, st.state)->>'card_expires_first')::boolean then return 'card fine'; end if;
    when 'trial_ends_soon' then
      if st.state <> 'trialing' or extract(epoch from st.trial_ends_at)::bigint::text <> o.ref then return 'week over or paid'; end if;
    when 'trial_ended' then
      if st.state <> 'ended' or exists (select 1 from billing.subscriptions x where x.account = o.account) then return 'paid'; end if;
    when 'history_delete_soon' then
      if st.state <> 'ended' then return 'plan running again'; end if;
      if not exists (select 1 from jsonb_array_elements(billing.account_state(o.account, p_at)->'plants') p
                      where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at) then return 'nothing kept'; end if;
    when 'history_deleted' then
      if st.state <> 'ended' then return 'plan running again'; end if;
      if not exists (select 1 from billing.plant_facts p where p.plant = o.ref::bigint and p.history_purged_at is not null) then
        return 'history back';
      end if;
  end case;
  return null;
end $function$;
;

CREATE OR REPLACE FUNCTION billing.mail_check(q email_queue, p_at timestamp with time zone)
 RETURNS text
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare o billing.mail := billing.mail_of(q);
begin
  -- 'wait': held, not dropped (msg.email_guard). Before the switch nothing goes.
  if not billing.is_live() then return 'wait'; end if;
  -- a renewal paid before the cutoff may still be answered (0248)
  if o.key = 'plan_ended' and billing.plan_ended_held(o.account, o.ref, p_at) then return 'wait'; end if;
  if o.key = 'payment_reminder'                                                              -- 0276
     and (select c.stop is null and c.wait is not null from billing.payment_reminder_check(o.account, o.invoice, p_at) c) then
    return 'wait';
  end if;
  return billing.outbox_guard(o, p_at);
end $function$;
;

CREATE OR REPLACE FUNCTION billing.mail_facts(q email_queue, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  o billing.mail := billing.mail_of(q);
  inv billing.invoices;
  att billing.payment_attempts;
  pm billing.payment_methods;
begin
  -- What a billing email says, read when it is sent (was outbox_take, SOLAR-641): the account's
  -- state now, and the frozen bill a receipt reads.
  if o.invoice is not null then
    select * into inv from billing.invoices where id = o.invoice;
    select * into att from billing.payment_attempts where invoice = inv.id and status in ('success', 'failed')
     order by (status = 'success') desc, created_at desc limit 1;
    -- a failed or refused try's email names that try's card; card_update rows queued before
    -- 0248 have no ref: the latest refused saved-card try on the bill
    if o.key in ('payment_failed', 'card_update', 'payment_due') then
      select * into att from billing.payment_attempts where invoice = inv.id and id::text = o.ref;
      if att.id is null and o.key = 'card_update' then
        select * into att from billing.payment_attempts where invoice = inv.id and channel = 'saved_card' and hard_decline
         order by created_at desc limit 1;
      end if;
    end if;
    if att.payment_method is not null then select * into pm from billing.payment_methods where id = att.payment_method; end if;
  end if;
  return jsonb_build_object(
    'billing', true,
    'reminder', (select k.reminder from billing.outbox_kinds k where k.key = o.key),
    'state', billing.screen_state(o.account, p_at),
    'bill', case when inv.id is not null then jsonb_build_object(
              'kind', inv.kind, 'plan', inv.plan, 'plan_name', inv.plan_name,
              'interval', inv.interval, 'amount_minor', inv.amount_minor, 'currency', inv.currency,
              'next_amount_minor', case when inv.next_interval is not null
                then (select np.amount_minor + inv.extra_places * np.extra_place_minor
                        from billing.price_keeping_offer(inv.plan, (select market from billing.accounts where id = inv.account),
                                                         inv.next_interval, inv.offer, inv.paid_at) np)
                else inv.plan_amount_minor + inv.extra_places * inv.extra_place_minor end,
              'starts_now', inv.kind = 'upgrade' and inv.period_key like '%@%',
              'period_start', inv.period_start, 'period_end', inv.period_end, 'paid_at', inv.paid_at,
              'reference', att.reference, 'card_type', pm.card_type, 'last4', pm.last4) end,
    'refund', (select jsonb_build_object('amount_minor', coalesce(r.amount_minor, pa.amount_minor), 'currency',
                       coalesce(r.currency, pa.currency), 'reference', r.reference, 'reason', r.reason,
                       'paid_at', pa.settled_at, 'paid_minor', pa.amount_minor,
                       -- the card the refunded payment came from, not the one saved now
                       'card_type', rpm.card_type, 'last4', rpm.last4)
                 from billing.refunds r left join billing.payment_attempts pa on pa.id = r.attempt
                 left join billing.payment_methods rpm on rpm.id = pa.payment_method
                where o.key = 'refund' and r.id = o.ref::uuid),
    -- a plan's end: its date, why, and whether a renewal payment was never answered
    'ended', case when o.key = 'plan_ended' then billing.plan_ended_facts(o) end,
    'event', (select jsonb_build_object('kind', e.kind, 'before', e.before, 'after', e.after)
                from billing.account_events e where o.key in ('change_booked', 'change_undone') and e.id = o.ref::bigint),
    'plant', (select jsonb_build_object('id', p.id, 'name', coalesce((select lp.plant_name from plants.list_info lp
                       join plants.login_info l on l.id = lp.login where l.account = o.account and lp.plant = p.id limit 1),
                       (select pu.plant_name from plants.user_plants pu where pu.plant_id = p.id and pu.user_id = q.user_id limit 1)))
                from plants.plant_info p where o.key = 'history_deleted' and p.id = o.ref::bigint));
end $function$;
;

CREATE OR REPLACE FUNCTION billing.outbox_put(p_account uuid, p_key text, p_invoice uuid, p_ref text, p_dedupe text, p_not_before timestamp with time zone, p_expires timestamp with time zone, p_at timestamp with time zone, p_ended timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS void
 LANGUAGE sql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- Billing says "send this"; the message queue sends it (SOLAR-682). The row's facts stay in
  -- data, and billing.mail_check decides at send time.
  insert into public.email_queue (user_id, kind, key, data, priority, due_at, created_at)
  select a.user_id, p_key, p_dedupe,
         jsonb_strip_nulls(jsonb_build_object('account', p_account, 'invoice', p_invoice, 'ref', p_ref,
                                              'expires_at', p_expires, 'ended_at', p_ended)),
         0, p_not_before, p_at
    from billing.accounts a where a.id = p_account and a.user_id is not null
  on conflict do nothing
$function$;
;

CREATE OR REPLACE FUNCTION billing.outbox_on_sub()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  if new.status = 'ended' and old.status is distinct from 'ended' then
    -- keyed and stamped with this ending, so a plan brought back that ends again has its own email
    perform billing.outbox_put(new.account, 'plan_ended', null, new.id::text,
      'plan_ended:' || new.id || ':' || (extract(epoch from new.ended_at) * 1000)::bigint,
      greatest(new.ended_at, now()), null, now(), new.ended_at);
  end if;
  return null;
end $function$;
;

CREATE OR REPLACE FUNCTION billing.apply_payment(p_reference text, p_tx jsonb, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  att billing.payment_attempts;
  inv billing.invoices;
  a billing.accounts;
  s billing.subscriptions;
  txs text := lower(coalesce(p_tx->>'status', ''));
  why text;
  rid uuid;
  pm uuid;
  hard boolean;
  paid timestamptz;
  revive boolean := false;
  msg text := coalesce(p_tx->>'gateway_response', p_tx->>'message', p_tx->>'status');
begin
  -- on hold for the way back (billing.pause_payments): nothing is applied; the caller answers
  -- an error, so Paystack sends its notice again and the card page's return checks again later
  lock table billing.payments_pause in share mode;
  if exists (select 1 from billing.payments_pause) then
    raise exception 'payments are on hold for an update' using errcode = '55000';
  end if;
  select * into att from billing.payment_attempts where reference = p_reference;
  if not found then
    -- an old charge the old billing settled (copy_from_old keeps every reference): paid there,
    -- so a success sent again is not money to give back
    if txs = 'success' and exists (select 1 from billing.old_references o where o.reference = p_reference and o.status = 'paid') then
      return jsonb_build_object('action', 'again', 'status', 'success', 'old', true);
    end if;
    if txs = 'success' and p_reference like 'psh\_%' and p_tx->>'reference' is not distinct from p_reference then
      -- our reference, no try we hold (the account was deleted with its rows, or never ours): money goes back
      rid := billing.refund_due(null, p_reference, null, upper(p_tx->>'currency'), 'unknown_account', p_at);
      return jsonb_build_object('action', 'refund', 'refund', rid, 'reason', 'unknown_account');
    end if;
    return jsonb_build_object('action', 'ignored');
  end if;
  if (p_tx ? 'reference' or txs = 'success') and p_tx->>'reference' is distinct from p_reference then
    raise exception 'answer for % does not match %', coalesce(p_tx->>'reference', '(none)'), p_reference;
  end if;

  select * into inv from billing.invoices where id = att.invoice;
  if inv.account is not null then
    select * into a from billing.accounts where id = inv.account for update;   -- lock order: account first
  end if;
  select * into att from billing.payment_attempts where id = att.id for update;
  select * into inv from billing.invoices where id = att.invoice for update;
  if inv.subscription is not null then select * into s from billing.subscriptions where id = inv.subscription for update; end if;

  if att.status in ('success', 'not_applied', 'reversed') then
    if txs = 'reversed' and att.status = 'success' then
      update billing.payment_attempts set status = 'reversed', gateway_response = msg where id = att.id;
      insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, created_at, updated_at)
      values (att.id, att.reference, a.id, att.amount_minor, att.currency, 'reversed', 'processed', p_at, p_at)
      on conflict (reference) where reason <> 'manual' do nothing;
      if a.id is not null then
        perform billing.log_event(a.id, p_at, 'paystack', 'payment_reversed', null,
                                  jsonb_build_object('invoice', inv.id, 'reference', att.reference), msg);
      end if;
      return billing.money_back(att, inv, null, 'reversed', p_at) || jsonb_build_object('kind', inv.kind);
    end if;
    return jsonb_build_object('action', 'again', 'status', att.status, 'kind', inv.kind);
  end if;
  -- a saved-card charge Paystack calls abandoned did not pay: a failed try (not a hard
  -- decline), so the unpaid window starts and the retry days hold. Only a card page the
  -- owner left is void.
  if txs = 'abandoned' and att.channel <> 'card_page' then
    txs := 'failed';
  end if;
  -- still open 24 hours after the try, by Paystack's own answer: a failed try, no lease. Not a
  -- card page: the owner may still pay on it, so it stays pending (verified, and blocking a
  -- saved-card charge) until Paystack gives a final answer
  if txs not in ('success', 'abandoned', 'not_found', 'failed', 'reversed', 'unknown')
     and att.channel <> 'card_page' and att.created_at <= p_at - interval '24 hours' then
    txs := 'failed';
    msg := 'still pending after 24 hours';
  end if;
  -- a renewal card page with no final answer 24 hours after its plan's cutoff: failed, so the
  -- plan_ended email and a restart stop waiting on it (0248)
  if txs not in ('success', 'abandoned', 'not_found', 'failed', 'reversed')
     and att.channel = 'card_page' and inv.kind = 'renewal'
     and p_at >= billing.sub_cutoff(inv.subscription) + interval '24 hours' then
    txs := 'failed';
    msg := 'timeout: no final answer 24 hours after the plan ended';
  end if;

  if txs = 'success' then
    paid := billing.paid_time(p_tx, att.created_at, p_at);
    -- the job ended the plan on day 15 while this renewal, paid before that, was on its way
    revive := inv.kind = 'renewal' and inv.status = 'void' and s.status = 'ended' and s.ended_at > paid
              and exists (select 1 from billing.account_events e where e.account = a.id and e.kind = 'plan_ended'
                             and e.reason = 'unpaid' and e.after->>'sub' = s.id::text)
              and not exists (select 1 from billing.subscriptions x where x.account = a.id and x.started_at > s.started_at)
              and not exists (select 1 from billing.invoices x where x.subscription = s.id and x.kind = 'renewal'
                                 and x.status <> 'void' and x.period_start >= inv.period_start and x.id <> inv.id);
    why := case
      when (p_tx->>'amount')::bigint is distinct from att.amount_minor
           or upper(p_tx->>'currency') is distinct from att.currency then 'wrong_amount'
      when a.id is null then 'unknown_account'
      -- refunded before the success came (an old charge Paystack refunded while pending): never applied
      when exists (select 1 from billing.refunds rf where rf.attempt = att.id) then 'stale'
      when inv.status = 'paid' then 'duplicate'
      when inv.status <> 'open' and not revive then 'stale'
      when inv.kind in ('purchase', 'upgrade') and inv.expected_version is distinct from a.version then 'stale'
      -- the clock wins: a plan past its cancel date or day 15 is over even if the job has not run
      when inv.kind = 'purchase' and (billing.account_status(a.id, paid)).sub is not null then 'stale'
      when revive then null
      -- paid after the pay-by date, on a page held open past it: too late, as on any other day
      when inv.kind = 'renewal' and s.status = 'past_due' and paid > billing.sub_cutoff(s.id) then 'stale'
      when inv.kind in ('upgrade', 'renewal') and (s.id is null or s.status not in ('active', 'past_due')) then 'stale'
      when inv.kind in ('upgrade', 'renewal') and (billing.account_status(a.id, paid)).sub is distinct from s.id then 'stale'
      when inv.kind = 'upgrade' and inv.period_key like '%@%'
           and (paid at time zone (select mk.default_time_zone from billing.markets mk where mk.code = a.market))::date
               <> (inv.created_at at time zone (select mk.default_time_zone from billing.markets mk where mk.code = a.market))::date
        then 'stale'
      when inv.kind = 'upgrade' and (s.period_start <> inv.period_start or inv.period_end <= paid or inv.period_end <= p_at
             or exists (select 1 from billing.invoices x where x.subscription = s.id and x.kind = 'renewal'
                           and x.status <> 'void' and x.period_start >= inv.period_end)) then 'stale'
      when inv.kind = 'renewal' and s.period_end <> inv.period_start then 'duplicate'
    end;
    if why is not null then
      update billing.payment_attempts set status = 'not_applied', settled_at = p_at, claimed_until = null,
                                          gateway_response = msg, verified_processing = false,
                                          verify_unanswered_at = null where id = att.id;
      -- a refund already on record for this try is the one: never a second, and no refund id
      -- back, so the caller sends nothing (one still owed goes with the daily job's refunds)
      rid := case when not exists (select 1 from billing.refunds rf where rf.attempt = att.id)
                  then billing.refund_due(att.id, att.reference, a.id, att.currency, why, p_at) end;
      if a.id is not null then
        perform billing.log_event(a.id, p_at, 'paystack', 'payment_refunded', null,
                                  jsonb_build_object('invoice', inv.id, 'reference', att.reference), why);
      end if;
      return jsonb_build_object('action', 'refund', 'refund', rid, 'reason', why, 'kind', inv.kind);
    end if;

    pm := billing.save_method(a.id, p_tx, p_at);
    update billing.payment_attempts set status = 'success', settled_at = paid, claimed_until = null,
                                        payment_method = coalesce(pm, payment_method), gateway_response = msg,
                                        verified_processing = false, verify_unanswered_at = null
     where id = att.id;
    update billing.invoices set status = 'paid', paid_at = paid where id = inv.id returning * into inv;
    declare held boolean := billing.reading_held(a.id, p_at);                   -- 0256
    begin
    case inv.kind
      when 'purchase' then perform billing.apply_purchase(inv, paid);
      when 'renewal' then perform billing.apply_renewal(inv, paid);
      when 'upgrade' then perform billing.apply_upgrade(inv, paid);
      else rid := billing.refund_due(att.id, att.reference, a.id, att.currency, 'card_check', p_at);
    end case;
    if held and inv.kind in ('purchase', 'renewal', 'upgrade') and not billing.reading_held(a.id, p_at) then
      perform billing.readings_resume(a.id, p_at);
    end if;
    end;
    perform billing.bump(a.id);
    perform billing.log_event(a.id, p_at, 'paystack', 'payment_applied', null,
                              jsonb_build_object('invoice', inv.id, 'kind', inv.kind, 'amount', att.amount_minor,
                                                 'reference', att.reference, 'paid_at', paid, 'revived', revive));
    return jsonb_build_object('action', 'applied', 'kind', inv.kind, 'refund', rid);
  end if;

  if txs in ('abandoned', 'not_found') then
    if att.status in ('created', 'pending', 'unknown') then
      update billing.payment_attempts set status = 'void', gateway_response = msg, settled_at = p_at, claimed_until = null,
                                          verified_processing = false, verify_unanswered_at = null
       where id = att.id;
    end if;
    return jsonb_build_object('action', 'void', 'kind', inv.kind);
  end if;

  if txs in ('failed', 'reversed') then
    if att.status = 'failed' then return jsonb_build_object('action', 'again', 'status', 'failed', 'kind', inv.kind); end if;
    hard := txs = 'failed' and billing.is_hard_decline(msg);
    update billing.payment_attempts set status = 'failed', hard_decline = hard, gateway_response = msg,
                                        settled_at = p_at, claimed_until = null, verified_processing = false,
                                        verify_unanswered_at = null
     where id = att.id;
    if hard and att.payment_method is not null then
      update billing.payment_methods set active = false, disabled_reason = 'hard_decline'
       where id = att.payment_method and active;
    end if;
    -- a card that will never work again on a charge the owner did not watch: ask for a new one
    if hard and a.id is not null and att.channel = 'saved_card' and inv.kind = 'renewal' then
      -- ref: the refused try, so the email names the card it removed
      perform billing.outbox_put(a.id, 'card_update', inv.id, att.id::text, 'card_update:' || inv.id, p_at, null, p_at);
    end if;
    if txs = 'failed' and inv.kind = 'renewal' and inv.status = 'open' and s.status = 'active' then
      update billing.subscriptions set status = 'past_due', past_due_since = inv.period_start, version = version + 1 where id = s.id;
      perform billing.bump(a.id);
      perform billing.log_event(a.id, p_at, 'paystack', 'renewal_failed', null,
                                jsonb_build_object('invoice', inv.id, 'reference', att.reference, 'hard', hard), msg);
    end if;
    return jsonb_build_object('action', 'failed', 'hard', hard, 'kind', inv.kind, 'declined', txs = 'failed');
  end if;

  if txs = 'unknown' then
    if att.status in ('created', 'unknown') then
      update billing.payment_attempts set status = 'unknown', gateway_response = msg, claimed_until = p_at + interval '10 minutes',
                                          verify_unanswered_at = null
       where id = att.id;
    end if;
    return jsonb_build_object('action', 'unknown');
  end if;

  -- still open: card page, bank challenge, processing. The daily job lets it go after 24 hours.
  -- A card page Paystack answered this way is a payment under way, not a page just opened
  -- (both are pending here): verified_processing tells them apart (0248).
  update billing.payment_attempts
     set status = 'pending', gateway_response = msg, claimed_until = p_at + interval '1 hour',
         verified_processing = (channel = 'card_page'), verify_unanswered_at = null,
         pay_url = coalesce(p_tx->>'authorization_url', p_tx->>'url', pay_url)
   where id = att.id and status in ('created', 'pending', 'unknown');
  if found and inv.kind = 'renewal' and inv.status = 'open' and s.status = 'active' and att.channel = 'saved_card' then
    -- the renewal was not paid on its day: the window starts, the owner has the pay link
    update billing.subscriptions set status = 'past_due', past_due_since = inv.period_start, version = version + 1 where id = s.id;
    perform billing.bump(a.id);
    perform billing.log_event(a.id, p_at, 'paystack', 'renewal_pending', null,
                              jsonb_build_object('invoice', inv.id, 'reference', att.reference), msg);
  end if;
  return jsonb_build_object('action', 'pending', 'pay_url', (select pay_url from billing.payment_attempts where id = att.id));
end $function$;
;

CREATE OR REPLACE FUNCTION billing.payment_reminder_check(p_account uuid, p_inv uuid, p_at timestamp with time zone, OUT stop text, OUT wait text)
 RETURNS record
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status;
  inv billing.invoices;
  rs jsonb;
  tz text;
  h record;
begin
  select * into inv from billing.invoices where id = p_inv and account = p_account;
  if inv.id is null or inv.kind <> 'renewal' then stop := 'no renewal bill'; return; end if;
  if inv.status <> 'open' then stop := 'bill settled'; return; end if;
  st := billing.account_status(p_account, p_at);
  if st.state <> 'past_due' then stop := 'not past due'; return; end if;
  if st.plan_ends_at <= p_at then stop := 'past the pay-by date'; return; end if;
  rs := billing.renewal_state(p_account, p_at, st);
  if rs->'due_bill'->>'id' is distinct from inv.id::text then stop := 'a later bill'; return; end if;
  if rs->>'next_try_on' is not null then stop := 'a try is coming'; return; end if;
  if exists (select 1 from public.email_queue q
              where q.user_id = (select a.user_id from billing.accounts a where a.id = p_account)
                and q.kind in ('payment_failed', 'card_update', 'payment_due') and q.data->>'invoice' = inv.id::text
                and q.sent_at > p_at - interval '3 days') then
    stop := 'payment email sent'; return;
  end if;
  select coalesce(a.time_zone, m.default_time_zone) into tz
    from billing.accounts a join billing.markets m on m.code = a.market where a.id = p_account;
  if p_at < (((st.plan_ends_at at time zone tz)::date - 3) + time '08:00') at time zone tz then
    wait := 'too early'; return;
  end if;

  select * into h from billing.renewal_hold(p_account, p_at);
  if h.in_flight or exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id and pa.channel = 'card_page'
                               and pa.status in ('created', 'pending', 'unknown') and pa.replaced_at is null
                               and pa.created_at > p_at - interval '1 hour') then
    wait := 'payment under way'; return;
  end if;
  if exists (select 1 from public.email_queue q join msg.outbox o on o.event_id = q.id and o.channel = 'email'
              where q.user_id = (select a.user_id from billing.accounts a where a.id = p_account)
                and q.kind in ('payment_failed', 'card_update', 'payment_due') and q.data->>'invoice' = inv.id::text
                and o.status = 'queued') then
    wait := 'payment email waiting'; return;
  end if;
  -- the daily run (billing-run, */5 4-5 UTC, billing.next_run_at) may be charging the card now
  if (billing.active_method(p_account)).id is not null
     and (p_at at time zone 'UTC')::time >= time '04:00' and (p_at at time zone 'UTC')::time < time '06:05' then
    wait := 'billing run'; return;
  end if;
end $function$;
;

CREATE OR REPLACE FUNCTION billing.outbox_sweep(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a record;
  st billing.status;
  s jsonb;
  n int := 0;
  kept timestamptz;
  d int;
begin
  if not billing.is_live() then return jsonb_build_object('live', false); end if;
  for a in select id from billing.accounts loop
    st := billing.account_status(a.id, p_at);
    if st.state = 'trialing' and st.trial_ends_at - p_at <= interval '2 days' then
      perform billing.outbox_put(a.id, 'trial_ends_soon', null, extract(epoch from st.trial_ends_at)::bigint::text,
        'trial_ends_soon:' || a.id || ':' || extract(epoch from st.trial_ends_at)::bigint, p_at, st.trial_ends_at, p_at);
    elsif st.state = 'ended' and st.access_ended_at is not null then
      if st.access_ended_at = st.trial_ends_at and p_at < st.trial_ends_at + interval '2 days'
         and not exists (select 1 from billing.subscriptions x where x.account = a.id) then
        perform billing.outbox_put(a.id, 'trial_ended', null, extract(epoch from st.trial_ends_at)::bigint::text,
          'trial_ended:' || a.id || ':' || extract(epoch from st.trial_ends_at)::bigint, p_at, p_at + interval '2 days', p_at);
      end if;
      foreach d in array array[14, 27] loop
        if p_at >= st.access_ended_at + make_interval(days => d) and p_at < st.access_ended_at + make_interval(days => d + 2) then
          s := billing.account_state(a.id, p_at);
          kept := (select min((p->>'delete_at')::timestamptz) from jsonb_array_elements(s->'plants') p
                    where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at);
          if kept is not null then
            perform billing.outbox_put(a.id, 'history_delete_soon', null, extract(epoch from kept)::bigint::text,
              'history_delete_soon:' || d || ':' || a.id || ':' || extract(epoch from st.access_ended_at)::bigint,
              p_at, kept, p_at);
          end if;
        end if;
      end loop;
    elsif st.state = 'past_due' then
      perform billing.payment_reminder_put(a.id, st, p_at);                                    -- 0276
    elsif st.state = 'active' and st.sub is not null and st.cancel_at is null then
      if st.interval = 'year' and st.period_end - p_at <= interval '7 days' and st.period_end > p_at then
        perform billing.outbox_put(a.id, 'renewal_soon', null, st.sub::text,
          'renewal_soon:' || st.sub || ':' || extract(epoch from st.period_end)::bigint, p_at, st.period_end, p_at);
      end if;
      if st.period_end - p_at <= interval '30 days' and (billing.money_state(a.id, p_at, st.state)->>'card_expires_first')::boolean then
        perform billing.outbox_put(a.id, 'card_expiring', null, (billing.active_method(a.id)).id::text,
          'card_expiring:' || (billing.active_method(a.id)).id || ':' || extract(epoch from st.period_end)::bigint,
          p_at, st.period_end, p_at);
      end if;
    end if;
  end loop;
  -- billing's emails wait in the one queue (SOLAR-682)
  select count(*) into n from msg.outbox o where o.channel = 'email' and o.status = 'queued'
     and o.kind in (select k.key from billing.outbox_kinds k);
  return jsonb_build_object('queued', n);
end $function$;
;

CREATE OR REPLACE FUNCTION public.billing_jobs(p_cmd text, p_args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  return case p_cmd
    when 'login_seen'   then plants.list_seen((p_args->>'login')::uuid, p_args->'plants')
    when 'alerts'       then billing.alerts()
    when 'heartbeat'    then (select '{}'::jsonb from (select billing.heartbeat(p_args->>'job', now(), p_args->'result',
                               p_args->>'error')) x)
    when 'winback'      then billing.winback_return(p_args->>'reference')
    when 'outbox_sweep' then billing.outbox_sweep()
    else billing.unknown_command(p_cmd)
  end;
end $function$;
;

CREATE OR REPLACE FUNCTION msg.route_event_rows()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  insert into msg.outbox (event_id, channel, lane, kind, user_id, to_email, dedupe_key, not_before, expires_at)
  select new.id, k.channel, k.lane, new.kind, new.user_id,
         coalesce(new.to_email, (select u.email::text from auth.users u where u.id = new.user_id)),
         new.id || ':' || k.channel,
         case k.channel when 'email' then new.due_at else new.created_at end,
         coalesce((new.data->>'expires_at')::timestamptz,
                  case k.channel when 'email' then greatest(new.due_at, new.created_at) else new.created_at end + k.ttl)
    from msg.kinds k
   where k.kind = new.kind and k.route = 'outbox'
     and ((k.channel = 'push' and new.push_skip = 'outbox') or (k.channel = 'email' and new.status = 'outbox'))
  on conflict (dedupe_key) do nothing;
  return null;
end $function$;
;

CREATE OR REPLACE FUNCTION private.readings_said_elsewhere(p_plant bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- A6 (SOLAR-682): "readings stopped" is not sent while the plant's stored reason (SOLAR-705 R3)
  -- is one with its own message (plant gone, login refused, reconnected, brand down) or ours to fix
  select exists (select 1 from plants.now n where n.plant = p_plant
                  and n.answer->>'reason' in ('plant_gone', 'login_refused', 'reconnected', 'brand_down', 'our_side'))
$function$;
;

CREATE OR REPLACE FUNCTION msg.folded(q email_queue, p_channel text)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- A6 (SOLAR-682): a "readings back" is not sent when a "reconnected", "shared plant back" or
  -- "brand back" went to the same person on the same channel in the 30 min before the readings
  -- returned (data.at), for the same gap. That other "back" already said it. 'wait' while such a
  -- "back" is still queued: both can clear in the same minute. null: send.
  select case when q.kind = 'logger_back' and q.user_id is not null then (
    select case when bool_or(o.status = 'sent' and o.done_at >= to_timestamp((q.data->>'at')::bigint) - interval '30 minutes')
                  then 'said by another back'
                when bool_or(o.status = 'queued') then 'wait' end
      from public.email_queue b join msg.outbox o on o.event_id = b.id and o.channel = p_channel
     where b.user_id = q.user_id and b.pair_key is not null
       and (b.kind in ('relinked', 'share_back') or b.data ? 'brand')
       -- the brand's "back" (data.brand) is one per person, for that brand's plants; a login's
       -- covers every plant on that login
       and (b.data->>'brand' = plants.brand_of(q.plant_id)
            or exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id and pu.plant_id = q.plant_id
                          and pu.account_id::text = b.data->>'account'))
       and b.created_at >= to_timestamp((q.data->>'since')::bigint)) end
$function$;
;

CREATE OR REPLACE FUNCTION msg.email_guard(p_o msg.outbox)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case
           when p_o.expires_at <= now() then 'too old'
           when q.id is null then 'event gone'
           -- billing's own holds and send-time check (SOLAR-682): 'wait' holds the row
           when b.why is not null then b.why
           when msg.folded(q, 'email') is not null then msg.folded(q, 'email')
           -- A6: the reason may have turned since it was queued (plants.now)
           when q.kind = 'logger_stale' and private.readings_said_elsewhere(q.plant_id) then 'said by another message'
           -- kept in the app's bell, no email (notify build, SOLAR-415)
           when q.kind in ('batt_hot_back', 'bank_drift_back') then 'no email for this kind'
           when q.user_id is not null and private.email_switch_of(q.kind, q.data) is not null
                and not public.email_wanted(q.user_id, private.email_switch_of(q.kind, q.data)) then 'switched off'
           when q.plant_id is not null and q.user_id is not null and q.kind not in ('needs_relink', 'share_removed', 'plant_off_login')
                and not exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id and pu.plant_id = q.plant_id)
             then 'plant removed'
           -- plan, chosen plant, still reached: asked again when sent (email_claim 0247)
           when q.kind like 'report\_%' and q.user_id is not null
                and not billing.report_wanted((select ba.id from billing.accounts ba where ba.user_id = q.user_id), q.plant_id)
             then 'report not wanted'
           -- reconnect: the login may hold other chosen plants; email_claim never asked (review).
           -- share_removed / plant_off_login: the plant has just left the account.
           when q.plant_id is not null and q.user_id is not null and not msg.email_any_plant(q.kind) and not exists (
                  select 1 from billing.seats se join billing.accounts ba on ba.id = se.account
                   where ba.user_id = q.user_id and se.plant = q.plant_id and se.closed_at is null)
             then 'plant not chosen'
           -- needs_relink is queued just before the login is marked broken (0261)
           when q.plant_id is not null and q.user_id is not null and not msg.email_any_plant(q.kind)
                and not private.plant_live(q.user_id, q.plant_id) then 'plant not live'
           when q.kind = 'welcome' and exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id)
             then 'plant linked'
           when q.kind = 'need_a_hand' and exists (select 1 from plants.login_info a where a.user_id = q.user_id)
                and not private.pick_waiting(q.user_id)
             then 'login added'
           when q.kind = 'add_plant_reminder'
                and (exists (select 1 from plants.login_info a where a.user_id = q.user_id)
                     or exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id))
             then 'login or plant added'
           when coalesce(q.to_email, (select u.email::text from auth.users u where u.id = q.user_id), p_o.to_email) is null
             then 'no address'
           -- bounced for good, marked as spam or on the sender's block list (0281, SOLAR-679 F13)
           when private.mail_blocked(coalesce(q.to_email, (select u.email::text from auth.users u where u.id = q.user_id), p_o.to_email))
             then 'address blocked'
           when q.pair_key is not null then
             case msg.email_down_state(q.user_id, q.pair_key)
               when 'wait' then 'wait' when 'dropped' then 'down not sent' end
         end
    from (select 1) one
    left join public.email_queue q on q.id = p_o.event_id
    left join lateral (select billing.mail_check(q, now()) why
                        where exists (select 1 from billing.outbox_kinds k where k.key = q.kind)) b on true
$function$;
;

CREATE OR REPLACE FUNCTION msg.push_guard(p_o msg.outbox)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select case
           when p_o.expires_at <= now() then 'too old'
           when q.id is null then 'event gone'
           when msg.folded(q, 'push') is not null then msg.folded(q, 'push')
           -- A6: the reason may have turned since it was queued (plants.now)
           when q.kind = 'logger_stale' and private.readings_said_elsewhere(q.plant_id) then 'said by another message'
           when q.plant_id is not null
                and not exists (select 1 from plants.user_plants pu where pu.user_id = q.user_id and pu.plant_id = q.plant_id)
             then 'plant removed'
           when q.plant_id is not null and not exists (
                  select 1 from billing.seats se join billing.accounts ba on ba.id = se.account
                   where ba.user_id = q.user_id and se.plant = q.plant_id and se.closed_at is null)
             then 'plant not chosen'
           -- needs_relink is queued just before the login is marked broken (trigger order on
           -- sunsynk_accounts), so its plant is never read at send time: no live test for the login kinds
           when q.plant_id is not null and q.kind not in ('needs_relink', 'relinked')
                and not private.plant_live(q.user_id, q.plant_id) then 'plant not live'
           when not private.push_wanted(q.user_id, private.email_switch(q.kind)) then 'switched off'
           when q.pair_key is not null then
             case msg.push_down_state(q.user_id, q.pair_key)
               when 'wait' then 'wait' when 'dropped' then 'down had no pop-up' end
         end
    from (select 1) one
    left join public.email_queue q on q.id = p_o.event_id
$function$;
;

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
    select jsonb_build_object('kind', 'refund_failed', 'ref', r.reference, 'tries', r.tries, 'error', r.last_error)
      from billing.refunds r where r.status = 'failed'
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
    select jsonb_build_object('kind', 'many_switches', 'ref', e.account::text, 'switches', count(*))
      from billing.account_events e
     where e.kind = 'set_chosen_plants' and e.at > p_at - interval '7 days' and e.at <= p_at
       and e.before->'plants' is distinct from e.after->'plants'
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
;

CREATE OR REPLACE FUNCTION public.msg_email_take(p_limit integer DEFAULT 50, p_lane text DEFAULT 'urgent'::text)
 RETURNS TABLE(id bigint, claim uuid, tries integer, batch_key text, event_id bigint, user_id uuid, to_email text, plant_id bigint, plant_name text, tz text, kind text, key text, data jsonb, unsub_token uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_claim uuid := gen_random_uuid();
  r msg.outbox;
  v_why text;
  v_leased int := 0;
  v_moved int;
  k text;
begin
  -- rows already bound to a batch key: their call may have gone. Each passes the guard; what
  -- is left of a group is leased together and goes again under its key (notify).
  for k in
    select o.batch_key from msg.outbox o
     where o.channel = 'email' and o.lane = p_lane and o.status = 'queued' and o.batch_key is not null
       and o.not_before <= now() and (o.claimed_until is null or o.claimed_until < now())
     group by o.batch_key order by min(o.not_before), o.batch_key
  loop
    exit when v_leased >= p_limit;
    -- a worker taking the same group at once waits here, then finds it leased
    for r in
      select o.* from msg.outbox o
       where o.batch_key = k and o.status = 'queued' and o.not_before <= now()
         and (o.claimed_until is null or o.claimed_until < now())
       order by o.id
       for update
    loop
      v_why := msg.email_guard(r);
      if v_why = 'wait' then continue; end if;
      if v_why is not null then
        update msg.outbox o set status = 'dropped', drop_reason = v_why, claim = null, claimed_until = null, done_at = now()
         where o.id = r.id;
        continue;
      end if;
      update msg.outbox o set claim = v_claim, claimed_until = now() + interval '2 minutes', tries = o.tries + 1
       where o.id = r.id;
      v_leased := v_leased + 1;
    end loop;
  end loop;

  -- dropped rows don't count: take again until p_limit are leased or nothing moves (review)
  loop
    v_moved := 0;
    for r in
      select o.* from msg.outbox o
       where o.channel = 'email' and o.lane = p_lane and o.status = 'queued' and o.not_before <= now()
         and (o.claimed_until is null or o.claimed_until < now())  -- a lease that ran out: the reply was lost
         and o.batch_key is null
         and msg.email_guard(o) is distinct from 'wait'            -- waiting rows never fill the take
       order by o.not_before, o.id
       limit greatest(p_limit - v_leased, 0)
       for update skip locked
    loop
      v_why := msg.email_guard(r);
      if v_why = 'wait' then continue; end if;                     -- its "down" moved on since the select
      v_moved := v_moved + 1;
      if v_why is not null then
        update msg.outbox o set status = 'dropped', drop_reason = v_why, claim = null, claimed_until = null, done_at = now()
         where o.id = r.id;
        continue;
      end if;
      update msg.outbox o set claim = v_claim, claimed_until = now() + interval '2 minutes', tries = o.tries + 1
       where o.id = r.id;
      v_leased := v_leased + 1;
    end loop;
    exit when v_moved = 0 or v_leased >= p_limit;
  end loop;

  -- the old email_claim's fields, so notify builds the same email
  return query
  select o.id, v_claim, o.tries, o.batch_key, q.id, q.user_id,
         coalesce(q.to_email, u.email::text, o.to_email), q.plant_id,
         coalesce(pu.plant_name, (select pu2.plant_name from plants.user_plants pu2
                                   where pu2.user_id = q.user_id order by pu2.linked_at limit 1)),
         case when q.plant_id is not null then public.plant_tz(q.plant_id) else 'Africa/Johannesburg' end,
         q.kind, q.key,
         -- email_claim's per-kind data (0247): need a hand with a login names choosing plants;
         -- a report has no free-week wording since billing went live
         case when q.kind = 'need_a_hand' and exists (select 1 from plants.login_info a where a.user_id = q.user_id)
                then coalesce(q.data, '{}'::jsonb) || '{"choose": true}'::jsonb
              when q.kind like 'report\_%' then q.data - 'freeWeekEnds'
              when bk.key is not null then q.data || billing.mail_facts(q, now())
              else q.data end,
         -- a kind with a switch gets the user's unsubscribe token, as email_claim
         case when q.user_id is not null and (private.email_switch_of(q.kind, q.data) is not null or bk.reminder)
              then public.email_unsub_token(q.user_id) end
    from msg.outbox o
    join public.email_queue q on q.id = o.event_id
    left join auth.users u on u.id = q.user_id
    left join plants.user_plants pu on pu.user_id = q.user_id and pu.plant_id = q.plant_id
    left join billing.outbox_kinds bk on bk.key = q.kind
   where o.claim = v_claim and o.status = 'queued'
   order by o.batch_key nulls last, o.id;
end $function$;
;

-- a row of a refused batch is rebound to its own key before it goes alone
drop function public.msg_email_bind(uuid, text, bigint[]);
CREATE OR REPLACE FUNCTION public.msg_email_bind(p_claim uuid, p_key text, p_ids bigint[], p_from text DEFAULT NULL::text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_n int;
begin
  update msg.outbox o set batch_key = p_key, claimed_until = now() + interval '2 minutes'
   where o.id = any (p_ids) and o.claim = p_claim and o.status = 'queued' and o.batch_key is not distinct from p_from
     and o.channel = 'email';
  get diagnostics v_n = row_count;
  if v_n <> cardinality(p_ids) then
    raise exception 'msg_email_bind: % of % rows', v_n, cardinality(p_ids);
  end if;
  return true;
end $function$;
;

revoke all on function public.msg_email_bind(uuid, text, bigint[], text) from public, anon, authenticated;
grant execute on function public.msg_email_bind(uuid, text, bigint[], text) to service_role;
revoke all on function billing.mail_facts(public.email_queue, timestamptz) from public, anon, authenticated;
revoke all on function msg.folded(public.email_queue, text) from public, anon, authenticated;

-- every billing.outbox row into the event log: queued ones are routed to msg.outbox by its
-- triggers and sent from there; the rest keep their history (sent, dropped with its reason, failed)
insert into public.email_queue (user_id, kind, key, data, priority, due_at, created_at, status, sent_at, last_error)
select a.user_id, o.key, o.dedupe_key,
       jsonb_strip_nulls(jsonb_build_object('account', o.account, 'invoice', o.invoice, 'ref', o.ref,
                                            'expires_at', o.expires_at, 'ended_at', o.ended_at)),
       0, o.not_before, o.created_at,
       case o.status when 'dropped' then 'skipped' else o.status end, o.sent_at, coalesce(o.drop_reason, o.last_error)
  from billing.outbox o join billing.accounts a on a.id = o.account
 where a.user_id is not null
 order by o.id
on conflict do nothing;
-- a queued row already tried went to Resend under ob-<id>, maybe accepted with the answer lost:
-- it goes again alone under that key, so Resend answers from the first send (notify sendGroup)
update msg.outbox m set batch_key = 'ob-' || o.id
  from billing.outbox o join billing.accounts a on a.id = o.account
  join public.email_queue q on q.user_id = a.user_id and q.key = o.dedupe_key
 where o.status = 'queued' and o.tries > 0 and m.event_id = q.id and m.channel = 'email' and m.status = 'queued';

drop table billing.outbox;

-- ---------------------------------------------------------------------------
-- 2. One outage, one message
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.email_sweep()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  now_s bigint := extract(epoch from now())::bigint;
  b plants.brand_state;
  tried int;
  failing int;
  t_all int := 0;
  f_all int := 0;
  down boolean;
  r record;
  n_stale int := 0;
  n_rep int := 0;
begin
  -- Each brand's cloud on its own (R17): one brand's outage never mutes another's alerts. A
  -- login counts when poll tried it in the last 10 minutes; it is failing when its last try
  -- was the brand's fault and nothing good came for 10 min. Down: over half failing, and at
  -- least 3 of them, or all of them when fewer than 3 were tried (0119). Back once not down
  -- for 15 min (0151). Outage ids come from one sequence, so mail keys never meet across brands.
  for b in select * from plants.brand_state order by brand for update loop
    select count(*) filter (where a.last_try_at > now() - interval '10 minutes'),
           count(*) filter (where a.last_try_at > now() - interval '3 minutes' and a.last_try = 'vendor'
                              and coalesce(a.last_ok_at, a.linked_at) < now() - interval '10 minutes')
      into tried, failing
      from plants.login_info a where a.status = 'ok' and a.brand = b.brand;
    t_all := t_all + tried; f_all := f_all + failing;
    down := failing >= least(3, tried) and failing > 0 and failing * 2 > tried;

    if down and not b.down then
      b.down := true; b.outage_id := nextval('plants.outage_id_seq'); b.clear_since := null;
      b.down_since := (select extract(epoch from min(coalesce(a.last_ok_at, a.linked_at)))::bigint
                         from plants.login_info a
                        where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor'
                          and a.last_try_at > now() - interval '3 minutes'
                          and coalesce(a.last_ok_at, a.linked_at) < now() - interval '10 minutes');
    elsif down then
      b.clear_since := null;
    elsif b.down then
      b.clear_since := coalesce(b.clear_since, now());
      if b.clear_since <= now() - interval '15 minutes' then
        -- Back: everyone told it was down hears it is back.
        insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
        select q.user_id, q.plant_id, 'sunsynk_back', 'sunsynk_back:' || b.outage_id, q.key,
               jsonb_build_object('since', b.down_since, 'at', extract(epoch from b.clear_since)::bigint, 'brand', b.brand), 0
          from public.email_queue q
         where q.key = 'sunsynk_down:' || b.outage_id
        on conflict do nothing;
        b.down := false; b.up_at := now(); b.clear_since := null;
      end if;
    end if;
    if b.down then
      -- Users on a failing login; one email each, about their first plant on it.
      -- Run every minute of the outage, so a login that fails later is told too.
      insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
      select distinct on (pu.user_id) pu.user_id, pu.plant_id, 'sunsynk_down', 'sunsynk_down:' || b.outage_id,
             jsonb_build_object('since', b.down_since, 'brand', b.brand), 0
        from plants.login_info a join plants.user_plants pu on pu.account_id = a.id
       where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor' and a.last_try_at > now() - interval '3 minutes'
         and coalesce(a.last_ok_at, a.linked_at) < now() - interval '10 minutes'
         and private.plant_live(pu.user_id, pu.plant_id)                          -- 0256
       order by pu.user_id, pu.linked_at
      on conflict do nothing;
    end if;
    update plants.brand_state set down = b.down, outage_id = b.outage_id, down_since = b.down_since,
           up_at = b.up_at, clear_since = b.clear_since
     where brand = b.brand;
  end loop;

  -- No readings: 30 min since the brand's newest reading for the plant, while poll
  -- still tries a login on it (ours not running is not the inverter going quiet),
  -- and not during an outage of the plant's brand (that has its own email) nor in the
  -- 15 min after one, while readings that the outage held up come back. A plant started
  -- again gets 30 min from the start, as a new link does (0174).
  begin
    for r in
      select s.plant_id, s.last_dev from private.plant_alert_state s
       where not s.stale and s.last_dev < now_s - 1800 and not coalesce(s.started_at between now_s - 1800 and now_s, false)   -- 0174
         -- A6 (SOLAR-682): the stored reason has its own message, or the fault is ours
         and not private.readings_said_elsewhere(s.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(s.plant_id) and not bs.down and (bs.up_at is null or bs.up_at < now() - interval '15 minutes'))
         and exists (select 1 from plants.user_plants pu join plants.login_info a on a.id = pu.account_id
                      where pu.plant_id = s.plant_id and a.status = 'ok' and a.last_try in ('ok', 'vendor')
                        and a.last_try_at > now() - interval '3 minutes')
       for update of s skip locked
    loop
      update private.plant_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.last_dev,
             stale_clear_at = null
       where plant_id = r.plant_id;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev));
      n_stale := n_stale + 1;
    end loop;
    -- One inverter quiet for 30 min while another on the plant still reports (0119).
    -- An inverter no longer on the plant is left alone.
    for r in
      select i.plant_id, i.sn, i.last_dev, coalesce(nullif(m.alias, ''), 'Inverter ' || i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        left join plants.meta_info m on m.sn = i.sn
       where not i.stale and i.last_dev < now_s - 1800 and not coalesce(s.started_at between now_s - 1800 and now_s, false)   -- 0174
         and not private.readings_said_elsewhere(i.plant_id)
         and not s.stale and s.last_dev >= now_s - 900
         and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(i.plant_id) and not bs.down and (bs.up_at is null or bs.up_at < now() - interval '15 minutes'))
         and exists (select 1 from plants.user_plants pu join plants.login_info a on a.id = pu.account_id
                      where pu.plant_id = i.plant_id and a.status = 'ok' and a.last_try in ('ok', 'vendor')
                        and a.last_try_at > now() - interval '3 minutes')
       for update of i skip locked
    loop
      update private.inverter_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
             clear_at = null
       where plant_id = r.plant_id and sn = r.sn;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev, 'inverter', r.inverter));
      n_stale := n_stale + 1;
    end loop;
  end;

  -- No once-a-day repeat while battery hot, uneven charge or panels stopped last: each
  -- has its "back" note now (0151).

  -- Reports from 07:00 local: weekly on Monday, monthly on the 1st, yearly on 1 January,
  -- for plants linked by the first day of the period they cover (private.reports_due).
  with ins as (
    insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
    select user_id, plant_id, 'report_' || period, 'report_' || period || ':' || plant_id || ':' || d,
           jsonb_build_object('today', d), 2
      from private.reports_due(now())
    on conflict do nothing
    returning 1
  )
  select count(*) into n_rep from ins;

  return jsonb_build_object('down', (select coalesce(jsonb_agg(x.brand order by x.brand), '[]') from plants.brand_state x where x.down),
                            'tried', t_all, 'failing', f_all,
                            'stale', n_stale, 'reports', n_rep);
end $function$;
;

-- ---------------------------------------------------------------------------
-- 3. Error emails
-- ---------------------------------------------------------------------------
create table private.error_notes (
  id      bigint generated always as identity primary key,
  at      timestamptz not null default now(),
  fn      text not null,
  kind    text not null,
  n       int not null default 1,
  crashed boolean not null default false,   -- an uncaught failure or a new web-app error: mailed at once (E1)
  sample  text,                             -- the message, emails masked (errors.ts scrub)
  ref     text unique                       -- the caller's id for it (PostHog's event id): counted once
);
create index error_notes_at_idx on private.error_notes (at);
create table private.error_mailed (fn text, kind text, mailed_at timestamptz not null, primary key (fn, kind));
create table private.error_mail_state (
  id           boolean primary key default true check (id),
  window_start timestamptz,                 -- E4: the first due error of a burst
  summary_day  date,                        -- E6: the last summary's day, on the company's clock
  pending_key  text,                        -- the email taken and not yet sent: again under this key
  pending      jsonb
);
alter table private.error_notes enable row level security;
alter table private.error_mailed enable row level security;
alter table private.error_mail_state enable row level security;

CREATE OR REPLACE FUNCTION private.error_outside(p_kind text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- E2 (SOLAR-682): an outside service's fault: a brand's call (<brand>_<result>:<data>, the only
  -- kinds with a colon), a login the brand failed, the email service (mail_service_<status>), or
  -- history the brand no longer has
  select p_kind ~ '^[a-z0-9]+_[a-z0-9_]+:' or p_kind ~ '^mail_service_' or p_kind = 'account_failed_vendor' or p_kind ~ '_given_up$'
$function$;
;

CREATE OR REPLACE FUNCTION public.error_notes_add(p_notes jsonb)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- every error the functions noted, counted before PostHog's hourly cap (SOLAR-682 E5)
  -- ref: the caller's own id for the note (PostHog's event id): a retried call counts once
  insert into private.error_notes (fn, kind, n, crashed, sample, ref)
  select left(coalesce(e->>'fn', '?'), 60), left(coalesce(e->>'kind', '?'), 200), greatest(coalesce((e->>'n')::int, 1), 1),
         coalesce((e->>'crashed')::boolean, false), left(e->>'sample', 300), left(e->>'ref', 100)
    from jsonb_array_elements(coalesce(p_notes, '[]')) e
  on conflict do nothing
$function$;
;

CREATE OR REPLACE FUNCTION public.error_mail_take(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s private.error_mail_state;
  due jsonb;
  tz text := plants.market_tz();          -- the company's own clock (SAST today)
  day date := (p_at at time zone plants.market_tz())::date;
begin
  -- The error email due now, if any (SOLAR-682 E1-E6). It stays pending under its key until
  -- error_mail_done, so a failed send goes again next minute under the same key.
  insert into private.error_mail_state (id) values (true) on conflict do nothing;
  select * into s from private.error_mail_state where id for update;
  if s.pending is not null then return s.pending; end if;
  delete from private.error_notes where at < p_at - interval '8 days';

  -- E1: our own fault, 3 times in an hour or a failed job, not mailed in the last 24 h
  select jsonb_agg(jsonb_build_object('fn', x.fn, 'kind', x.kind, 'n', x.n, 'crashed', x.crashed,
                                      'first', x.first, 'last', x.last, 'sample', x.sample) order by x.first)
    into due
    from (select e.fn, e.kind, sum(e.n)::int n, bool_or(e.crashed) crashed, min(e.at) first, max(e.at) last, max(e.sample) sample
            from private.error_notes e
           -- an open burst keeps the hour before it opened, so what opened it stays due
           where e.at > coalesce(s.window_start, p_at) - interval '1 hour' and e.at <= p_at and not private.error_outside(e.kind)
             and not exists (select 1 from private.error_mailed m where m.fn = e.fn and m.kind = e.kind
                               and m.mailed_at > p_at - interval '24 hours')
           group by e.fn, e.kind
          having sum(e.n) >= 3 or bool_or(e.crashed)) x;

  if due is null and s.window_start is not null then
    update private.error_mail_state set window_start = null where id;
  elsif due is not null then
    -- E4: the first due error opens a 10-minute window; one email for all of it at its end
    if s.window_start is null then
      update private.error_mail_state set window_start = p_at where id;
    elsif p_at >= s.window_start + interval '10 minutes' then
      insert into private.error_mailed (fn, kind, mailed_at)
      select d->>'fn', d->>'kind', p_at from jsonb_array_elements(due) d
      on conflict (fn, kind) do update set mailed_at = excluded.mailed_at;
      update private.error_mail_state
         set window_start = null, pending_key = 'err-alert-' || extract(epoch from s.window_start)::bigint,
             pending = jsonb_build_object('key', 'err-alert-' || extract(epoch from s.window_start)::bigint,
                                          'what', 'alert', 'from', s.window_start, 'tz', tz, 'items', due)
       where id returning pending into s.pending;
      return s.pending;
    end if;
  end if;

  -- E6: the daily summary from 07:00 on the company's clock, only when there is something in it
  if (p_at at time zone tz)::time >= time '07:00' and s.summary_day is distinct from day then
    select jsonb_agg(jsonb_build_object('fn', x.fn, 'kind', x.kind, 'n', x.n, 'outside', private.error_outside(x.kind),
                                        'first', x.first, 'last', x.last) order by private.error_outside(x.kind), x.n desc)
      into due
      from (select e.fn, e.kind, sum(e.n)::int n, min(e.at) first, max(e.at) last
              from private.error_notes e where e.at > p_at - interval '24 hours' and e.at <= p_at
             group by e.fn, e.kind) x;
    update private.error_mail_state
       set summary_day = day,
           pending_key = case when due is not null then 'err-day-' || day end,
           pending = case when due is not null then jsonb_build_object('key', 'err-day-' || day, 'what', 'summary', 'tz', tz,
                                                                         'day', day, 'items', due) end
     where id returning pending into s.pending;
    return s.pending;
  end if;
  return null;
end $function$;
;

CREATE OR REPLACE FUNCTION public.error_mail_done(p_key text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update private.error_mail_state set pending = null, pending_key = null where id and pending_key = p_key
$function$;
;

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
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '*/5 * * * *',        $c$select billing.delete_due()$c$),
    ('billing-run',          '*/5 4-5 * * *',      $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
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
;

revoke all on function public.error_notes_add(jsonb) from public, anon, authenticated;
revoke all on function public.error_mail_take(timestamptz) from public, anon, authenticated;
revoke all on function public.error_mail_done(text) from public, anon, authenticated;
grant execute on function public.error_notes_add(jsonb) to service_role;
grant execute on function public.error_mail_take(timestamptz) to service_role;
grant execute on function public.error_mail_done(text) to service_role;

do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

notify pgrst, 'reload schema';
commit;
