CREATE OR REPLACE FUNCTION billing.save_method(p_account uuid, p_tx jsonb, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  au jsonb := p_tx->'authorization';
  pm_id uuid;
begin
  -- Decline before touching either the current card or another owner's metadata.
  if p_account is null or au->'reusable' is distinct from 'true'::jsonb
     or jsonb_typeof(au->'authorization_code') is distinct from 'string'
     or au->>'authorization_code' !~ '^[^[:space:]]+$' then return null; end if;
  insert into billing.payment_methods (account, provider, customer_code, auth_ref, auth_email, reusable, signature,
                                       card_type, last4, exp_month, exp_year, active, disabled_reason, created_at)
  values (p_account, 'paystack', p_tx->'customer'->>'customer_code', au->>'authorization_code', p_tx->'customer'->>'email',
          true, au->>'signature', btrim(au->>'card_type'), au->>'last4',
          case when au->>'exp_month' ~ '^(0?[1-9]|1[0-2])$' then (au->>'exp_month')::smallint end,
          case when au->>'exp_year' ~ '^[0-9]{4}$' then (au->>'exp_year')::smallint end, false, 'replaced', p_at)
  on conflict (provider, auth_ref) do update
     set auth_email = coalesce(excluded.auth_email, payment_methods.auth_email),
         customer_code = coalesce(excluded.customer_code, payment_methods.customer_code)
   where payment_methods.account = excluded.account and payment_methods.reusable
  returning payment_methods.id into pm_id;
  if pm_id is null then return null; end if;
  update billing.payment_methods set active = false, disabled_reason = 'replaced'
   where account = p_account and active and id <> pm_id;
  update billing.payment_methods set active = true, disabled_reason = null,
         activated_at = case when active then activated_at else p_at end
   where id = pm_id and account = p_account;
  return pm_id;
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
  made timestamptz;
  year boolean;      -- an upgrade that starts a year at the payment (billing.year_now)
  renewals int := 0; -- what the renewal did to the account's version since that upgrade's bill
  ren billing.invoices;
  sent billing.payment_attempts;
  back jsonb := '[]';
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
    -- a renewal we sent back (SOLAR-762) reads as reversed at Paystack: that refund, not money taken back
    if txs = 'reversed' and inv.kind = 'renewal' and exists (select 1 from billing.refunds rf where rf.attempt = att.id and rf.reason = 'stale') then
      return jsonb_build_object('action', 'again', 'status', att.status, 'kind', inv.kind);
    end if;
    if txs = 'reversed' and att.status = 'success' then
      update billing.payment_attempts set status = 'reversed', gateway_response = msg where id = att.id;
      insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, created_at, updated_at)
      values (att.id, att.reference, a.id, att.amount_minor, att.currency, 'reversed', 'processed', p_at, p_at)
      on conflict (reference) where reason <> 'manual' do nothing;
      if a.id is not null then
        perform billing.log_event(a.id, p_at, 'paystack', 'payment_reversed', null,
                                  jsonb_build_object('invoice', inv.id, 'reference', att.reference), msg);
      end if;
      return billing.money_back(att, inv, null, 'reversed', 'reversed', p_at) || jsonb_build_object('kind', inv.kind);
    end if;
    -- Preserve the specific refusal on replay, without treating later reversals
    -- of a successful check as a failure to save the card.
    if att.status = 'not_applied' and inv.kind = 'card_check' and exists (
      select 1 from billing.refunds rf where rf.attempt = att.id and rf.reason = 'card_check'
    ) then
      return jsonb_build_object('action', 'again', 'status', att.status, 'kind', inv.kind, 'reason', 'card_check');
    end if;
    return jsonb_build_object('action', 'again', 'status', att.status, 'kind', inv.kind);
  end if;
  -- a saved-card charge Paystack calls abandoned did not pay: a failed try (not a hard
  -- decline), so the unpaid window starts and the retry days hold. Only a card page the
  -- owner left is void.
  if txs = 'abandoned' and att.channel <> 'card_page' then
    txs := 'failed';
  end if;
  -- a renewal or money-back card page with no final answer by its end (card_page_end): failed, so
  -- the plan_ended email, a restart and a new page stop waiting on it (0248)
  if txs not in ('success', 'abandoned', 'not_found', 'failed', 'reversed')
     and att.channel = 'card_page' and p_at >= billing.card_page_end(att, inv) then
    txs := 'failed';
    msg := 'timeout: no final answer by the page''s end';
  end if;

  if txs = 'success' then
    paid := billing.paid_time(p_tx, att.created_at, p_at);
    -- when the payment was made: a saved-card charge still open (a bank check may settle it days
    -- later, B16) when we sent it; anything else when it was paid
    made := case when att.channel = 'saved_card' and att.status in ('created', 'pending', 'unknown')
                 then least(paid, att.created_at) else paid end;
    -- the job ended the plan on day 15 while this renewal or money-back payment, paid before
    -- that, was on its way. Money taken back brings the plan back only when nothing else was
    -- unpaid: no other money taken back, no renewal fallen due before the end.
    revive := s.status = 'ended' and s.ended_at > made
              and exists (select 1 from billing.account_events e where e.account = a.id and e.kind = 'plan_ended'
                             and e.reason = 'unpaid' and e.after->>'sub' = s.id::text)
              and not exists (select 1 from billing.subscriptions x where x.account = a.id and x.started_at > s.started_at)
              and case inv.kind
                when 'renewal' then inv.status = 'void'
                  and not exists (select 1 from billing.invoices x where x.subscription = s.id and x.kind = 'renewal'
                                     and x.status <> 'void' and x.period_start >= inv.period_start and x.id <> inv.id)
                when 'owed' then inv.status = 'open' and s.period_end > s.ended_at
                  and not exists (select 1 from billing.invoices x where x.account = a.id and x.kind = 'owed' and x.id <> inv.id
                                     and (x.status = 'open' or x.paid_at > s.ended_at))
                else false end;
    -- A year paid inside the month and heard after it (SOLAR-762): the owner has what was paid for.
    -- The month's renewal may have moved the account meanwhile (failed, waiting, paid): only that is
    -- allowed for, so any change of the owner's still sends the payment back.
    year := inv.kind = 'upgrade' and inv.period_key like '%@%';
    if year then
      select count(*) into renewals from billing.account_events e
       where e.account = a.id and exists (select 1 from billing.invoices x where x.id::text = e.after->>'invoice'
                and x.subscription = s.id and x.kind = 'renewal' and x.period_start >= inv.period_end)
         and e.id > (select max(u.id) from billing.account_events u
                      where u.account = a.id and u.kind = 'upgrade' and u.after->>'invoice' = inv.id::text)
         and (e.kind in ('renewal_failed', 'renewal_pending')
              or (e.kind = 'payment_applied' and e.after->>'kind' = 'renewal'));
    end if;
    why := case
      when (p_tx->>'amount')::bigint is distinct from att.amount_minor
           or upper(p_tx->>'currency') is distinct from att.currency then 'wrong_amount'
      when a.id is null then 'unknown_account'
      -- refunded by us before the success came (an old charge Paystack refunded while pending):
      -- never applied. A refund made by hand keeps the plan, as it does after the success.
      when exists (select 1 from billing.refunds rf where rf.attempt = att.id and rf.reason <> 'manual') then 'stale'
      when inv.status = 'paid' then 'duplicate'
      when inv.status <> 'open' and not revive then 'stale'
      -- money taken back is paid before any renewal (B19): a renewal paid while it is owed goes
      -- back, and the job charges the renewal once the money taken back is paid
      when inv.kind = 'renewal' and exists (select 1 from billing.invoices x where x.account = a.id
                                               and x.kind = 'owed' and x.status = 'open') then 'owed_first'
      when inv.kind in ('purchase', 'upgrade') and inv.expected_version + renewals is distinct from a.version then 'stale'
      -- the clock wins: a plan past its cancel date or day 15 is over even if the job has not run
      when inv.kind = 'purchase' and (billing.account_status(a.id, paid)).sub is not null then 'stale'
      when revive then null
      -- paid after the pay-by date, on a page held open past it: too late, as on any other day
      when inv.kind = 'renewal' and s.status = 'past_due' and made > billing.sub_cutoff(s.id) then 'stale'
      when inv.kind in ('upgrade', 'renewal') and (s.id is null or s.status not in ('active', 'past_due')) then 'stale'
      when inv.kind in ('upgrade', 'renewal') and (billing.account_status(a.id, made)).sub is distinct from s.id then 'stale'
      -- an upgrade's sum is for the days left on the day it was made: paid on a later day, stale
      when inv.kind = 'upgrade'
           and (paid at time zone (select mk.default_time_zone from billing.markets mk where mk.code = a.market))::date
               <> (inv.created_at at time zone (select mk.default_time_zone from billing.markets mk where mk.code = a.market))::date
        then 'stale'
      -- paid inside its period, whenever it is heard (SOLAR-762)
      when inv.kind = 'upgrade' and (inv.period_end <= paid or (s.period_start <> inv.period_start and not year)) then 'stale'
      when inv.kind = 'renewal' and s.period_end <> inv.period_start then 'duplicate'
    end;
    -- A valid payment still pays its bill when the card cannot be stored. A card
    -- check alone must not succeed or book a plan without a reusable card.
    if why is null and att.channel <> 'saved_card' then
      pm := billing.save_method(a.id, p_tx, p_at);
      if inv.kind = 'card_check' and pm is null then why := 'card_check'; end if;
    end if;
    if why is not null then
      update billing.payment_attempts set status = 'not_applied', settled_at = p_at, claimed_until = null,
                                          gateway_response = msg, verified_processing = false,
                                          verify_unanswered_at = null where id = att.id;
      rid := billing.refund_rest(att, a.id, why, p_at);
      if a.id is not null then
        perform billing.log_event(a.id, p_at, 'paystack', 'payment_refunded', null,
                                  jsonb_build_object('invoice', inv.id, 'reference', att.reference), why);
      end if;
      return jsonb_build_object('action', 'refund', 'refund', rid, 'reason', why, 'kind', inv.kind,
                                'refund_minor', (select amount_minor from billing.refunds where id = rid));
    end if;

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
      when 'upgrade' then
        -- the renewal of the period it was bought in gives way: not charged, or sent back when it
        -- was. An old plan's renewal is billed again at the new plan's price.
        for ren in select * from billing.invoices x where x.subscription = s.id and x.kind = 'renewal'
                      and x.status in ('open', 'paid') and x.period_start >= inv.period_end loop
          if ren.status = 'open' then
            perform billing.replace_card_pages(array[ren.id], p_at);
            update billing.invoices set status = 'void' where id = ren.id;
          else
            for sent in select * from billing.payment_attempts pa where pa.invoice = ren.id and pa.status = 'success' loop
              rid := billing.refund_rest(sent, a.id, 'stale', p_at);
              if rid is not null then
                back := back || jsonb_build_object('refund', rid, 'reference', sent.reference,
                          'amount_minor', (select amount_minor from billing.refunds where id = rid));
              end if;
            end loop;
            rid := null;
            perform billing.log_event(a.id, p_at, 'paystack', 'payment_refunded', null,
                                      jsonb_build_object('invoice', ren.id), 'the year was paid first');
          end if;
        end loop;
        perform billing.apply_upgrade(inv, paid);
      when 'owed' then perform billing.apply_owed(inv, paid, made, revive);
      else
        rid := billing.refund_due(att.id, att.reference, a.id, att.currency, 'card_check', p_at);
        -- the card for a plan booked for the free plan's end (SOLAR-767): booked as it was chosen, or not at all
        if inv.plan is not null and inv.expected_version = a.version then
          begin
            perform billing.book_plan(a.id, inv.plan, inv.interval, inv.plants, p_at, 'owner', inv.plan_amount_minor, inv);
          exception when others then
            perform billing.log_event(a.id, p_at, 'system', 'booking_failed', null, jsonb_build_object('invoice', inv.id), sqlerrm);
          end;
        end if;
    end case;
    if held and inv.kind in ('purchase', 'renewal', 'upgrade', 'owed') and not billing.reading_held(a.id, p_at) then
      perform billing.readings_resume(a.id, p_at);
    end if;
    end;
    perform billing.bump(a.id);
    perform billing.log_event(a.id, p_at, 'paystack', 'payment_applied', null,
                              jsonb_build_object('invoice', inv.id, 'kind', inv.kind, 'amount', att.amount_minor,
                                                 'reference', att.reference, 'paid_at', paid, 'revived', revive));
    return jsonb_build_object('action', 'applied', 'kind', inv.kind, 'refund', rid, 'refund_also', back);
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
