-- SOLAR-683: live holes the step 5 reviews found in today's billing. Each fix has a check in
-- scripts/sql/billing-state-tests.sql (LH*). Function bodies are the files in supabase/schemas/functions.
--   a  extra places are never sold through the app: billing_v2 drops a customer's extras (a
--      downgrade keeps hand-set ones on the same plan). Room above Family is set by hand (SQL).
--   e  a reversal heard before the success is final (the try is 'reversed', a late success
--      grants nothing); a refund made by hand before the success no longer stops the plan
--   f  a renewal the job cannot charge because another payment is open (a card page left open
--      on an upgrade) goes past due a day after its due date, from the due date
--   h  delete waits while a payment may still take money (billing.charge_open), and a booked
--      cancel is enough to delete (31 Oct); account_state says charge_open
--   j  every upgrade bill is good for the day it was made (the days-left sum falls each day), not
--      only monthly to yearly: paid on a later day it is refunded as stale
--   i  stored notices that never finished are handed back to the daily job an hour on
--      (billing.events_to_replay, billing_v2 'events_to_replay'), so a lost dispute or refund
--      is not left to Paystack's resends
--   q2 the launch cap (Q2 A, 30 Nov): a checkout holds its place 30 minutes from the quote or its
--      card page, then only while Paystack calls a payment under way; a payment landing after its
--      place went keeps its quoted price and alerts (offer_over_cap). event_unprocessed alerts on
--      a notice still not processed a day on.
--   q3 a lost dispute or a reversal is unpaid (31 Oct, Q3): on any bill, current or past, while a
--      plan runs, the amount becomes a bill of kind 'owed'; the plan goes past due, the job
--      charges it on the retry days before any renewal, paid it runs on (billing.apply_owed),
--      unpaid it ends on day 15 and the amount stays owed

begin;

-- q3: a bill for money taken back (billing.money_back)
alter table billing.invoices drop constraint invoices_kind_check;
alter table billing.invoices add constraint invoices_kind_check check (kind in ('purchase', 'renewal', 'upgrade', 'card_check', 'owed'));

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
    select a.user_id, a.id into uid, acc from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
      join billing.accounts a on a.id = i.account where pa.reference = p_args->>'reference';
    if out->>'action' = 'applied' and out->>'kind' = 'purchase' then
      out := out || jsonb_build_object('days_since_plan',
        (select extract(day from now() - max(ended_at))::int from billing.subscriptions where account = acc and status = 'ended'));
    end if;
    return out || jsonb_build_object('user', uid);
  end if;
  return case p_cmd
    when 'account_state'    then billing.account_state(acc)
    when 'start_checkout'   then billing.start_checkout(acc, p_args->>'plan', p_args->>'interval', null, plant_list)
    when 'upgrade'          then billing.upgrade(acc, p_args->>'plan', null, plant_list, p_interval => p_args->>'interval')
    when 'downgrade'        then billing.downgrade(acc, p_args->>'plan', null,
                                   array(select jsonb_array_elements_text(coalesce(p_args->'drop', '[]'))::bigint),
                                   p_interval => p_args->>'interval')
    when 'switch_interval'  then billing.switch_interval(acc, p_args->>'interval')
    when 'cancel'           then billing.cancel(acc)
    when 'undo_cancel'      then billing.undo_cancel(acc)
    when 'pay_now'          then billing.pay_now(acc)
    when 'start_card_check' then billing.start_card_check(acc)
    when 'delete_account'   then case when acc is null then jsonb_build_object('deleted', false) else billing.delete_account(acc) end
    when 'begin_attempt'    then billing.begin_attempt((p_args->>'invoice')::uuid, p_args->>'channel', now(), acc)
    when 'renewal_pages'    then billing.renewal_pages(acc)
    when 'verify_unanswered' then billing.verify_unanswered(p_args->>'reference')
    when 'attempt_page'     then coalesce(billing.attempt_page(p_args->>'reference', p_args->>'url'), '{}'::jsonb)
    when 'record_refund'    then billing.record_refund((p_args->>'refund')::uuid, p_args->>'error', p_args->>'provider_id')
    when 'record_refund_event' then billing.record_refund_event(p_args->>'reference', p_args->>'status', p_args->>'provider_id',
                                   (p_args->>'amount')::int, p_args->>'reason', now(), p_args->>'provider_ref')
    when 'record_dispute'   then billing.record_dispute(p_args->>'reference', p_args->>'event', p_args->>'status',
                                   (p_args->>'lost')::boolean, (p_args->>'amount')::int, now(), p_args->>'dispute_id')
    when 'event_begin'      then billing.event_begin(p_args->>'provider', p_args->>'type', p_args->>'entity', p_args->>'status', p_args->'payload')
    when 'event_done'       then (select '{}'::jsonb from (select billing.event_done((p_args->>'id')::bigint, p_args->>'error')) x)
    when 'run'              then billing.run()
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

CREATE OR REPLACE FUNCTION billing.apply_owed(p_inv billing.invoices, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  -- the money taken back is paid again: nothing owed on the bill it came from
  update billing.invoices set amount_owed_minor = 0 where id = substring(p_inv.period_key from 6)::uuid;
  -- the plan runs on unless another bill of it is still unpaid
  update billing.subscriptions s set status = 'active', past_due_since = null, version = s.version + 1
   where s.id = p_inv.subscription and s.status = 'past_due'
     and not exists (select 1 from billing.invoices x where x.subscription = s.id and x.status = 'open'
                        and x.kind in ('renewal', 'owed') and x.id <> p_inv.id);
end $function$;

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
      -- refunded by us before the success came (an old charge Paystack refunded while pending):
      -- never applied. A refund made by hand keeps the plan, as it does after the success.
      when exists (select 1 from billing.refunds rf where rf.attempt = att.id and rf.reason <> 'manual') then 'stale'
      when inv.status = 'paid' then 'duplicate'
      when inv.status <> 'open' and not revive then 'stale'
      when inv.kind in ('purchase', 'upgrade') and inv.expected_version is distinct from a.version then 'stale'
      -- the clock wins: a plan past its cancel date or day 15 is over even if the job has not run
      when inv.kind = 'purchase' and (billing.account_status(a.id, paid)).sub is not null then 'stale'
      when revive then null
      -- paid after the pay-by date, on a page held open past it: too late, as on any other day
      when inv.kind in ('renewal', 'owed') and s.status = 'past_due' and paid > billing.sub_cutoff(s.id) then 'stale'
      when inv.kind in ('upgrade', 'renewal', 'owed') and (s.id is null or s.status not in ('active', 'past_due')) then 'stale'
      when inv.kind in ('upgrade', 'renewal', 'owed') and (billing.account_status(a.id, paid)).sub is distinct from s.id then 'stale'
      -- an upgrade's sum is for the days left on the day it was made: paid on a later day, stale
      when inv.kind = 'upgrade'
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
      when 'owed' then perform billing.apply_owed(inv, paid);
      else rid := billing.refund_due(att.id, att.reference, a.id, att.currency, 'card_check', p_at);
    end case;
    if held and inv.kind in ('purchase', 'renewal', 'upgrade', 'owed') and not billing.reading_held(a.id, p_at) then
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
    if att.status = 'failed' and txs = 'failed' then return jsonb_build_object('action', 'again', 'status', 'failed', 'kind', inv.kind); end if;
    hard := txs = 'failed' and billing.is_hard_decline(msg);
    -- a reversal is final: a success heard after it finds the try settled and grants nothing
    update billing.payment_attempts set status = case when txs = 'reversed' then 'reversed' else 'failed' end,
                                        hard_decline = hard, gateway_response = msg,
                                        settled_at = p_at, claimed_until = null, verified_processing = false,
                                        verify_unanswered_at = null
     where id = att.id;
    if hard and att.payment_method is not null then
      update billing.payment_methods set active = false, disabled_reason = 'hard_decline'
       where id = att.payment_method and active;
    end if;
    -- a card that will never work again on a charge the owner did not watch: ask for a new one
    if hard and a.id is not null and att.channel = 'saved_card' and inv.kind in ('renewal', 'owed') then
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

CREATE OR REPLACE FUNCTION billing.run_one(p_sub uuid, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s billing.subscriptions;
  m billing.markets;
  inv billing.invoices;
  pm billing.payment_methods;
  att billing.payment_attempts;
  due_from timestamptz;
  tz text;
  cut timestamptz;
begin
  select * into s from billing.subscriptions where id = p_sub;
  perform billing.lock_account(s.account);
  select * into s from billing.subscriptions where id = p_sub for update;
  if s.status not in ('active', 'past_due') then return null; end if;
  select mk.* into m from billing.markets mk join billing.accounts a on a.market = mk.code where a.id = s.account;
  tz := coalesce((select a.time_zone from billing.accounts a where a.id = s.account), m.default_time_zone);
  cut := billing.past_due_cutoff(s.past_due_since, m.retry_days, tz);

  -- the clock had ended these already: no version bump, so a restart checkout stays good
  if s.cancel_at_period_end and s.period_end <= p_at then
    perform billing.end_sub(s.id, s.period_end, 'cancelled', p_at, 'job', false);
    return jsonb_build_object('step', 'ended', 'reason', 'cancelled');
  end if;
  if s.status = 'past_due' and p_at >= cut then
    -- a payment made before the cutoff may still land (or its page is not verified yet: this
    -- run's verify comes after): the next run looks again, at most a day after the cutoff
    if billing.plan_ended_held(s.account, s.id::text, p_at) then return null; end if;
    perform billing.end_sub(s.id, cut, 'unpaid', p_at, 'job', false);
    return jsonb_build_object('step', 'ended', 'reason', 'unpaid');
  end if;
  -- money taken back (billing.money_back) is charged before the renewal
  if s.status = 'past_due' then
    select * into inv from billing.invoices where subscription = s.id and kind = 'owed' and status = 'open'
     order by created_at limit 1;
  end if;
  if inv.id is null then
    if s.period_end > p_at then return null; end if;
    inv := billing.ensure_renewal(s.id, p_at);
    if inv.status <> 'open' then return null; end if;
  end if;
  if s.status = 'active' then
    due_from := s.period_end;                    -- day 0, whenever the job gets to it
    -- day 0 was tried and did not pay (no answer, a bank challenge, an answer lost): the
    -- unpaid window starts from the due date, so day 15 comes whatever happens to that try
    -- The owner's own try on the card page counts at once while it is verified (no answer,
    -- or left open), so the window never waits on a page nobody finished.
    if exists (select 1 from billing.payment_attempts
                where invoice = inv.id and created_at >= s.period_end
                  and ((channel in ('saved_card', 'none')
                        -- a written try with no answer gets a day of verifying before it counts
                        and (status in ('unknown', 'pending', 'failed', 'reversed') or (status = 'created' and claimed_until <= p_at - interval '1 day')))
                    or (channel = 'card_page' and status in ('created', 'unknown', 'pending', 'failed', 'reversed')))) then
      update billing.subscriptions set status = 'past_due', past_due_since = s.period_end, version = version + 1 where id = s.id;
      perform billing.bump(s.account);
      perform billing.log_event(s.account, p_at, 'job', 'renewal_failed', null, jsonb_build_object('invoice', inv.id), 'not paid on its day');
      return jsonb_build_object('step', 'past_due');
    end if;
  else
    due_from := s.past_due_since + make_interval(days =>
                  (select max(d) from unnest(m.retry_days) d where s.past_due_since + make_interval(days => d) <= p_at));
    if due_from is null then return null; end if;
  end if;
  -- this step tried already (only the job's own tries count: a card page the owner left
  -- open does not stop a retry), or a charge may still be taking money (verified first)
  if exists (select 1 from billing.payment_attempts
              where invoice = inv.id and status <> 'void'
                and ((channel in ('saved_card', 'none') and created_at >= due_from) or status in ('created', 'unknown'))) then
    return null;
  end if;
  -- any try on the account that may still take money (a bank challenge, an open card page,
  -- an unanswered charge, a card page on a replaced bill): nothing is charged again until it
  -- is settled or verified
  if exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
              where i.account = s.account
                and ((i.status = 'open' and pa.status in ('created', 'pending', 'unknown'))
                     or (pa.channel = 'card_page' and pa.status = 'pending'))) then
    -- still held a day after the due date (a page left open on another bill): the unpaid
    -- window starts anyway, from the due date, so day 15 comes whatever that page does
    if s.status = 'active' and p_at >= s.period_end + interval '1 day' then
      update billing.subscriptions set status = 'past_due', past_due_since = s.period_end, version = version + 1 where id = s.id;
      perform billing.bump(s.account);
      perform billing.log_event(s.account, p_at, 'job', 'renewal_failed', null, jsonb_build_object('invoice', inv.id), 'held by another payment');
      return jsonb_build_object('step', 'past_due');
    end if;
    return null;
  end if;

  pm := billing.active_method(s.account);
  if pm.id is null then
    if s.status = 'active' then
      -- nothing to charge on day 0: a failed try, so the window starts
      insert into billing.payment_attempts (invoice, reference, provider, channel, amount_minor, currency, status,
                                            gateway_response, created_at, settled_at)
      values (inv.id, billing.new_reference(), 'paystack', 'none', inv.amount_minor, inv.currency, 'failed',
              'no usable card', p_at, p_at);
      update billing.subscriptions set status = 'past_due', past_due_since = s.period_end, version = version + 1 where id = s.id;
      perform billing.bump(s.account);
      perform billing.log_event(s.account, p_at, 'job', 'renewal_failed', null, jsonb_build_object('invoice', inv.id), 'no usable card');
      return jsonb_build_object('step', 'no_card');
    end if;
    return null;
  end if;
  insert into billing.payment_attempts (invoice, reference, provider, channel, payment_method, amount_minor, currency,
                                        status, claimed_until, created_at)
  values (inv.id, billing.new_reference(), 'paystack', 'saved_card', pm.id, inv.amount_minor, inv.currency,
          'created', p_at + interval '10 minutes', p_at)
  returning * into att;
  return jsonb_build_object('step', 'charge', 'charge', jsonb_build_object(
    'reference', att.reference, 'invoice', inv.id, 'amount_minor', att.amount_minor, 'currency', att.currency,
    'auth_ref', pm.auth_ref, 'auth_email', billing.charge_email(pm.auth_email, s.account)));
end $function$;

CREATE OR REPLACE FUNCTION billing.charge_open(p_account uuid, p_at timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- a try that may still take money: a saved-card charge not answered yet, or a card page inside
  -- its hour or one the provider called under way (a page left long ago that pays after all is refunded)
  select exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                  where i.account = p_account and pa.status in ('created', 'pending', 'unknown')
                    and (pa.channel <> 'card_page' or pa.claimed_until > p_at or pa.verified_processing))
$function$;

CREATE OR REPLACE FUNCTION billing.money_state(p_account uuid, p_at timestamp with time zone, p_state text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  pm billing.payment_methods;
  s billing.subscriptions;
  np billing.prices;
  owed int;
  dispute boolean;
  due billing.invoices;
  url text;
  tz text;
begin
  pm := billing.active_method(p_account);
  select mk.default_time_zone into tz from billing.markets mk join billing.accounts a on a.market = mk.code where a.id = p_account;
  owed := (select coalesce(sum(amount_owed_minor), 0) from billing.invoices where account = p_account);
  dispute := exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                      where i.account = p_account and pa.dispute_open);
  -- a row the clock has ended (the job not run yet) is no running plan
  if p_state in ('active', 'past_due') then s := billing.live_sub(p_account); end if;
  if s.id is not null then
    if s.next_price is not null then select * into np from billing.prices where id = s.next_price; end if;
    select * into due from billing.invoices
     where subscription = s.id and kind in ('renewal', 'owed') and status = 'open' order by kind = 'owed' desc, created_at desc limit 1;
    select pay_url into url from billing.payment_attempts
     where invoice = due.id and status = 'pending' and pay_url is not null and replaced_at is null
     order by created_at desc limit 1;
  end if;
  return jsonb_build_object(
    'card', case when pm.id is not null then jsonb_build_object('last4', pm.last4, 'exp_month', pm.exp_month,
                                                                 'exp_year', pm.exp_year, 'card_type', pm.card_type) end,
    'card_expires_first', coalesce(pm.id is not null and s.id is not null and not s.cancel_at_period_end
                          and (make_date(pm.exp_year::int, pm.exp_month::int, 1) + interval '1 month')::timestamp
                              at time zone tz <= s.period_end, false),
    'next_plan', case when s.id is not null and not s.cancel_at_period_end then coalesce(np.plan, s.plan) end,
    'next_interval', case when s.id is not null and not s.cancel_at_period_end then coalesce(np.interval, s.interval) end,
    'next_amount_minor', case when s.id is not null and not s.cancel_at_period_end then
                           coalesce(np.amount_minor, s.amount_minor)
                           + coalesce(s.next_extra_places, s.extra_places) * coalesce(np.extra_place_minor, s.extra_place_minor) end,
    'amount_due_minor', due.amount_minor,
    'pay_url', url,
    'owed_minor', owed,
    'dispute_open', dispute,
    'charge_open', billing.charge_open(p_account, p_at),
    'may_delete', (p_state in ('none', 'trialing', 'ended') or (p_state = 'active' and s.cancel_at_period_end))
                  and owed = 0 and not dispute and not billing.charge_open(p_account, p_at))
    -- past due with no card to charge: no retry or charge date to promise
    || case when p_state = 'past_due' and pm.id is null
            then jsonb_build_object('next_retry_at', null, 'next_charge_at', null) else '{}'::jsonb end;
end $function$;

CREATE OR REPLACE FUNCTION billing.delete_account(p_account uuid, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status;
  held bigint[];
  unprotected bigint[];
begin
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  -- a booked cancel is enough (31 Oct): the plan was paid for, no refund
  if st.state not in ('none', 'trialing', 'ended')
     and not (st.state = 'active' and (select cancel_at_period_end from billing.subscriptions where id = st.sub)) then
    raise exception 'a plan is running: cancel it first' using errcode = '22023';
  end if;
  if billing.charge_open(p_account, p_at) then
    raise exception 'a payment is in progress' using errcode = '22023';
  end if;
  if exists (select 1 from billing.invoices where account = p_account and amount_owed_minor > 0) then
    raise exception 'money is owed' using errcode = '22023';
  end if;
  if exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
              where i.account = p_account and pa.dispute_open) then
    raise exception 'a dispute is open' using errcode = '22023';
  end if;
  held := array(select plant from billing.seats where account = p_account and closed_at is null order by plant);
  perform billing.lock_plants(held);
  update billing.invoices set status = 'void' where account = p_account and status = 'open';
  -- the bills' plan link first: in one delete, the account's set-null on a bill can fire after
  -- its plan row is gone and fail that bill's plan check (depends on the constraints' order)
  update billing.invoices set subscription = null where account = p_account and subscription is not null;
  delete from billing.accounts where id = p_account;
  perform plants.bump(held);
  unprotected := array(select x from unnest(held) x where not (billing.plant_state(x, p_at)->>'protected')::boolean);
  perform billing.log_event(p_account, p_at, p_actor, 'delete_account', jsonb_build_object('state', st.state),
                            jsonb_build_object('unprotected', to_jsonb(unprotected)));
  return jsonb_build_object('deleted', true, 'unprotected', to_jsonb(unprotected));
end $function$;

CREATE OR REPLACE FUNCTION billing.events_to_replay(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- stored notices that never finished, an hour on (the provider's own retries come first), for
  -- the daily job to handle again: a lost dispute or refund is not left to the provider giving up
  select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'payload', e.payload) order by e.id), '[]')
    from (select id, payload from billing.payment_events
           where processed_at is null and payload is not null
             and received_at <= p_at - interval '1 hour' and received_at > p_at - interval '30 days'
           order by id limit 50) e
$function$;

CREATE OR REPLACE FUNCTION billing.offer_for(p_account uuid, p_at timestamp with time zone)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select o.code from billing.offers o
   where o.valid_from <= p_at and (o.valid_until is null or o.valid_until > p_at)
     and (not o.first_time_only or not exists (select 1 from billing.subscriptions s where s.account = p_account))
     and (o.max_members is null
          or (select count(*) from (
                select s.account from billing.subscriptions s where s.offer = o.code and s.account <> p_account
                union
                select i.account from billing.invoices i
                 where i.offer = o.code and i.kind = 'purchase' and i.status = 'open' and i.account <> p_account
                   and i.created_at <= p_at
                   -- a checkout holds its place for 30 minutes from the quote or its card page, and
                   -- after that only while a payment is under way: a saved-card charge not answered,
                   -- or a page the provider called processing. A payment that lands after its place went
                   -- still gets the price it was quoted: the only way past the cap (alert offer_over_cap)
                   and (i.created_at > p_at - interval '30 minutes'
                        or exists (select 1 from billing.payment_attempts pa where pa.invoice = i.id
                                      and pa.status in ('created', 'pending', 'unknown')
                                      and (pa.created_at > p_at - interval '30 minutes' or pa.verified_processing
                                           or (pa.channel <> 'card_page' and pa.status in ('created', 'unknown')))))) x
               where not exists (select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id
                                  where a.id = x.account)) < o.max_members)
   order by o.valid_from desc limit 1
$function$;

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
    -- more members on an offer than its cap: payments that landed after their place lapsed (SOLAR-683)
    select jsonb_build_object('kind', 'offer_over_cap', 'ref', o.code, 'members', count(distinct s.account), 'cap', o.max_members)
      from billing.offers o join billing.subscriptions s on s.offer = o.code
     where o.max_members is not null
       and not exists (select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id where a.id = s.account)
     group by o.code, o.max_members having count(distinct s.account) > o.max_members
    union all
    -- a notice stored but still not processed a day on: the job's replays failed too (SOLAR-683)
    select jsonb_build_object('kind', 'event_unprocessed', 'ref', e.event_type || ':' || e.entity_id, 'since', e.received_at,
                              'error', e.last_error)
      from billing.payment_events e
     where e.processed_at is null and e.received_at <= p_at - interval '1 day' and e.received_at > p_at - interval '30 days'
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

CREATE OR REPLACE FUNCTION billing.money_back(p_att billing.payment_attempts, p_inv billing.invoices, p_amount integer, p_reason text, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s billing.subscriptions;
  st billing.status;
  owed int := coalesce(p_amount, p_att.amount_minor);
begin
  if p_inv.account is null or p_inv.kind = 'card_check' then return jsonb_build_object('action', 'recorded'); end if;
  update billing.invoices set amount_owed_minor = owed where id = p_inv.id;
  perform billing.bump(p_inv.account);
  perform billing.log_event(p_inv.account, p_at, 'paystack', 'money_owed', null,
                            jsonb_build_object('invoice', p_inv.id, 'amount', owed), p_reason);
  -- money taken back is unpaid (31 Oct), whichever bill it was: while a plan runs, the amount is a
  -- bill of its own, the plan goes past due, the job charges it on the retry days, and unpaid the
  -- plan ends on day 15. With no plan running it stays owed (delete waits for it).
  st := billing.account_status(p_inv.account, p_at);
  if st.sub is null or st.state not in ('active', 'past_due') then
    return jsonb_build_object('action', 'owed', 'amount_minor', owed);
  end if;
  select * into s from billing.subscriptions where id = st.sub for update;
  insert into billing.invoices (account, subscription, kind, status, plan, interval, amount_minor, currency,
                                period_key, created_at)
  values (p_inv.account, s.id, 'owed', 'open', s.plan, s.interval, owed, coalesce(p_inv.currency, s.currency),
          'owed:' || p_inv.id, p_at)
  on conflict do nothing;
  if s.status = 'active' then
    update billing.subscriptions set status = 'past_due', past_due_since = p_at, version = version + 1 where id = s.id;
  end if;
  return jsonb_build_object('action', 'past_due', 'amount_minor', owed);
end $function$;

CREATE OR REPLACE FUNCTION billing.begin_attempt(p_invoice uuid, p_channel text, p_at timestamp with time zone DEFAULT now(), p_account uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  inv billing.invoices;
  pm billing.payment_methods;
  att billing.payment_attempts;
  stale jsonb;
  st billing.status;
begin
  -- share lock first: pause_payments' insert then waits for every try already under way, so
  -- none is written after switch_off has looked (go-live review, Astra)
  lock table billing.payments_pause in share mode;
  if exists (select 1 from billing.payments_pause) then
    raise exception 'payments are on hold for an update' using errcode = '55000';
  end if;
  select * into inv from billing.invoices where id = p_invoice;
  if not found or inv.account is null or inv.account is distinct from coalesce(p_account, inv.account) then
    raise exception 'no such bill' using errcode = 'P0002';
  end if;
  perform billing.lock_account(inv.account);
  select * into inv from billing.invoices where id = p_invoice for update;
  if inv.status = 'paid' then raise exception 'this payment has already been made' using errcode = '22023'; end if;
  if inv.status <> 'open' then raise exception 'this payment is no longer due' using errcode = '22023'; end if;
  -- a renewal is payable while its plan runs: past due, or active on its due day before the
  -- job (pay_now, a new card). Not between the cutoff and the job, when the bill is still open.
  if inv.kind in ('renewal', 'owed') then
    st := billing.account_status(inv.account, p_at);
    if st.state not in ('active', 'past_due') or st.sub is distinct from inv.subscription then
      raise exception 'this payment is no longer due' using errcode = '22023';
    end if;
    -- past the cutoff and still running: a payment on it is being checked
    if st.plan_ends_at <= p_at then raise exception 'a payment is already in progress' using errcode = '22023'; end if;
  end if;
  -- a new plan waits for a renewal paid before its plan ended (before the cached page below)
  if inv.kind = 'purchase' and (select h.in_flight from billing.renewal_hold(inv.account, p_at) h) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  if p_channel not in ('saved_card', 'card_page') then raise exception 'bad channel' using errcode = '22023'; end if;
  -- the bill's plants and the account's seats, so the delete job cannot purge them under a
  -- payment that is starting (it skips a plant held by a try: payment_hold)
  perform billing.lock_plants(coalesce(inv.plants, '{}')
                              || array(select plant from billing.seats where account = inv.account and closed_at is null));

  if p_channel = 'card_page' then
    select * into att from billing.payment_attempts
     where invoice = p_invoice and channel = 'card_page' and status = 'pending' and pay_url is not null
       and claimed_until > p_at and replaced_at is null
     order by created_at desc limit 1;
    if found then
      return jsonb_build_object('reference', att.reference, 'invoice', inv.id, 'kind', inv.kind,
                                'amount_minor', att.amount_minor, 'currency', att.currency, 'url', att.pay_url);
    end if;
  end if;

  -- any open bill of the account: a try there may still take money
  select jsonb_agg(pa.reference order by pa.created_at) into stale
    from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
   where i.account = inv.account and i.status = 'open' and pa.status in ('created', 'pending', 'unknown')
     and pa.claimed_until <= p_at;
  if stale is not null then return jsonb_build_object('verify', stale); end if;
  if billing.payment_in_flight(inv.account) then return jsonb_build_object('busy', true); end if;

  if p_channel = 'saved_card' then
    pm := billing.active_method(inv.account);
    if pm.id is null then raise exception 'no saved card' using errcode = 'P0002'; end if;
    -- an open card page can still take money, on any bill (a replaced bill's page too):
    -- Paystack is asked first, and while it may still settle nothing is charged (the caller
    -- gets {verify} again and says a payment is under way)
    select jsonb_agg(pa.reference order by pa.created_at) into stale
      from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
     where i.account = inv.account and pa.channel = 'card_page' and pa.status = 'pending';
    if stale is not null then return jsonb_build_object('verify', stale); end if;
  end if;
  perform billing.replace_card_pages(array[p_invoice], p_at);
  insert into billing.payment_attempts (invoice, reference, provider, channel, payment_method, amount_minor, currency,
                                        status, claimed_until, created_at)
  values (p_invoice, billing.new_reference(), 'paystack', p_channel, pm.id, inv.amount_minor, inv.currency,
          case p_channel when 'saved_card' then 'created' else 'pending' end,
          p_at + case p_channel when 'saved_card' then interval '10 minutes' else interval '1 hour' end, p_at)
  returning * into att;
  return jsonb_build_object('reference', att.reference, 'invoice', inv.id, 'kind', inv.kind,
                            'amount_minor', att.amount_minor, 'currency', att.currency,
                            'auth_ref', pm.auth_ref,
                            'auth_email', case when pm.id is not null then billing.charge_email(pm.auth_email, inv.account) end);
end $function$;

CREATE OR REPLACE FUNCTION billing.pay_now(p_account uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare st billing.status; s billing.subscriptions;
begin
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  if st.sub is null or st.state not in ('active', 'past_due') then raise exception 'nothing to pay' using errcode = '22023'; end if;
  select * into s from billing.subscriptions where id = st.sub;
  -- money taken back first, as the job charges it (billing.money_back)
  if exists (select 1 from billing.invoices where subscription = s.id and kind = 'owed' and status = 'open') then
    return billing.invoice_out((select i from billing.invoices i where i.subscription = s.id and i.kind = 'owed' and i.status = 'open'
                                 order by i.created_at limit 1));
  end if;
  if s.period_end > p_at then raise exception 'nothing to pay' using errcode = '22023'; end if;
  return billing.invoice_out(billing.ensure_renewal(s.id, p_at));
end $function$;

CREATE OR REPLACE FUNCTION billing.renewal_state(p_account uuid, p_at timestamp with time zone, st billing.status)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  tz text;
  h record;
  inv billing.invoices;
  pm billing.payment_methods;
  last_saved billing.payment_attempts;
  cur timestamptz;
  slot timestamptz;
  run_at timestamptz;
  next_on date;
  win_end timestamptz;
  reason text;
  refused billing.payment_methods;
begin
  -- the last saved card, when it was refused for good and nothing replaced it: still shown, never charged
  if (billing.active_method(p_account)).id is null then
    select * into refused from billing.payment_methods where account = p_account and reusable
     order by coalesce(activated_at, created_at) desc limit 1;
    if refused.disabled_reason is distinct from 'hard_decline' then refused := null; end if;
  end if;
  select coalesce(a.time_zone, m.default_time_zone) into tz
    from billing.accounts a join billing.markets m on m.code = a.market where a.id = p_account;
  select * into h from billing.renewal_hold(p_account, p_at);
  if st.state = 'past_due' then
    -- money taken back first: the bill the job charges first (billing.money_back)
    select * into inv from billing.invoices where subscription = st.sub and kind in ('renewal', 'owed') and status = 'open'
     order by kind = 'owed' desc, created_at desc limit 1;
  end if;

  if st.state = 'past_due' and inv.id is not null then
    pm := billing.active_method(p_account);
    if pm.id is not null then
      -- the retry day the job tries next: today's, if not tried since it began (as run_one counts), else the next one
      select max(x) into cur from (select st.past_due_since + make_interval(days => d) from unnest(st.retry_days) d) t (x)
       where x <= p_at;
      if cur is not null and not exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id
                                            and pa.status <> 'void' and pa.channel in ('saved_card', 'none')
                                            and pa.created_at >= cur) then
        slot := cur;
      else
        select min(x) into slot from (select st.past_due_since + make_interval(days => d) from unnest(st.retry_days) d) t (x)
         where x > p_at;
      end if;
      if slot is not null then
        run_at := billing.next_run_at(greatest(p_at, slot));
        if run_at < st.plan_ends_at then
          next_on := (run_at at time zone tz)::date;
          win_end := least(((run_at at time zone 'UTC')::date + time '06:00') at time zone 'UTC', st.plan_ends_at);
        end if;
      end if;
    end if;
    select * into last_saved from billing.payment_attempts where invoice = inv.id and channel = 'saved_card' and status <> 'void'
     order by created_at desc limit 1;
    reason := case
      when h.held_reference is not null
        or exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id and pa.channel = 'saved_card'
                      and pa.status in ('created', 'pending', 'unknown')) then 'checking'
      when pm.id is null then case when last_saved.status = 'failed' and last_saved.hard_decline then 'refused' else 'no_card' end
      when exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id and pa.channel = 'saved_card'
                      and pa.status = 'failed') then case when next_on is not null then 'retrying' else 'last_try_failed' end
    end;
  end if;

  return jsonb_build_object(
    'past_due_reason', reason,
    'next_try_on', next_on,
    'retry_window_ends_at', win_end,
    'renewal_in_flight', coalesce(h.in_flight, false),
    'held_reference', h.held_reference,
    'refused_card', case when refused.id is not null then jsonb_build_object(
                      'last4', refused.last4, 'exp_month', refused.exp_month, 'exp_year', refused.exp_year,
                      'card_type', refused.card_type) end,
    'due_bill', case when inv.id is not null then jsonb_build_object(
                  'id', inv.id, 'plan', inv.plan, 'plan_name', inv.plan_name, 'interval', inv.interval,
                  'amount_minor', inv.amount_minor, 'currency', inv.currency) end);
end $function$;

revoke all on function billing.charge_open(uuid, timestamptz) from public, anon, authenticated;
revoke all on function billing.events_to_replay(timestamptz) from public, anon, authenticated;
revoke all on function billing.apply_owed(billing.invoices, timestamptz) from public, anon, authenticated;

commit;
