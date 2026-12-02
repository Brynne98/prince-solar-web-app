-- SOLAR-762: a plan paid inside its period and heard after it is honoured. A year starts at the
-- payment, less what was shown; the month's renewal is not charged, or is sent back when it was.
-- A bigger plan on the same interval is honoured while nothing else moved; its renewal is billed
-- again at the new price.
-- SOLAR-763: a payment carries the sum the owner was shown (p_due). Another sum: 'price changed',
-- nothing is written or charged, and the billing function answers with the new quote.

drop function billing.upgrade(uuid, text, int, bigint[], timestamptz, text, text);
drop function billing.start_checkout(uuid, text, text, int, bigint[], timestamptz, text);

CREATE OR REPLACE FUNCTION billing.refund_rest(p_att billing.payment_attempts, p_account uuid, p_reason text, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare rid uuid; left_minor bigint;
begin
  -- The refund a payment is owed; null when there is nothing to send. A refund of ours already on
  -- record for this try is the one (one made by hand is not: the rest goes back too): never a
  -- second, and no refund id back, so the caller sends nothing (one still owed goes with the
  -- daily job's refunds)
  rid := case when not exists (select 1 from billing.refunds rf where rf.attempt = p_att.id and rf.reason <> 'manual')
              then billing.refund_due(p_att.id, p_att.reference, p_account, p_att.currency, p_reason, p_at) end;
  -- what a hand refund already sent back is not asked for twice: the rest, or nothing
  left_minor := p_att.amount_minor - (select coalesce(sum(rf.amount_minor), 0) from billing.refunds rf
                                       where rf.attempt = p_att.id and rf.reason = 'manual' and rf.status <> 'failed');
  if rid is not null and left_minor < p_att.amount_minor then
    if left_minor > 0 then
      update billing.refunds set amount_minor = left_minor where id = rid and status = 'due';
    else
      update billing.refunds set status = 'processed', last_error = 'refunded by hand', updated_at = p_at
       where id = rid and status = 'due';
      rid := null;
    end if;
  end if;
  return rid;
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

    -- a card the owner gave on a card page is saved; a saved-card charge saves nothing, so a
    -- card switched off meanwhile (money taken back, a new card) stays off
    if att.channel <> 'saved_card' then pm := billing.save_method(a.id, p_tx, p_at); end if;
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

CREATE OR REPLACE FUNCTION billing.apply_upgrade(p_inv billing.invoices, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s billing.subscriptions;
  a billing.accounts;
  np billing.prices;
  had bigint[];
  m billing.markets;
  day int;
begin
  select * into s from billing.subscriptions where id = p_inv.subscription;
  select * into a from billing.accounts where id = p_inv.account;
  -- a booked interval switch carries over to the new plan; a booked downgrade is cleared
  if s.next_price is not null then
    select * into np from billing.prices where id = s.next_price;
    if np.interval <> s.interval then
      np := billing.price_keeping_offer(p_inv.plan, a.market, np.interval, s.offer, p_at);
    else
      np := null;
    end if;
  end if;
  update billing.subscriptions
     set price = p_inv.price, plan = p_inv.plan, amount_minor = p_inv.plan_amount_minor,
         extra_place_minor = p_inv.extra_place_minor, extra_places = p_inv.extra_places,
         next_price = np.id, next_extra_places = null, version = version + 1
   where id = s.id;
  -- the interval the move was made at, from the billing date (0279): it wins over a switch
  -- booked earlier
  if p_inv.next_interval is not null and p_inv.interval = s.interval then
    update billing.subscriptions
       set next_price = case when p_inv.next_interval <> s.interval
                             then (billing.price_keeping_offer(p_inv.plan, a.market, p_inv.next_interval, s.offer, p_at)).id end
     where id = s.id;
  end if;
  -- another interval now: monthly to yearly (billing.year_now) runs yearly from the payment, on a
  -- new billing day. By the bill, not the plan: the plan may have renewed, or fallen due, before
  -- the payment was heard (SOLAR-762)
  if p_inv.interval is distinct from s.interval or p_inv.period_key like '%@%' then
    select mk.* into m from billing.markets mk where mk.code = a.market;
    day := extract(day from p_at at time zone m.default_time_zone)::int;
    update billing.subscriptions
       set interval = p_inv.interval, next_price = null, status = 'active', past_due_since = null,
           billing_day = day, period_start = p_at,
           period_end = billing.add_period(p_at, p_inv.interval, day, m.default_time_zone)
     where id = s.id
    returning * into s;
    -- the bill names the period it bought, for the receipt and a later reversal
    update billing.invoices set period_start = s.period_start, period_end = s.period_end where id = p_inv.id;
  end if;
  update billing.seats set drop_at_period_end = false where account = p_inv.account and closed_at is null and drop_at_period_end;
  had := array(select plant from billing.seats where account = p_inv.account and closed_at is null);
  perform billing.lock_plants(p_inv.plants || had);
  perform billing.write_seats(p_inv.account, p_inv.plants, p_at);
end $function$;

CREATE OR REPLACE FUNCTION billing.upgrade(p_account uuid, p_plan text, p_extra_places integer, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_interval text DEFAULT NULL::text, p_due integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  s billing.subscriptions;
  pl billing.plans;
  pr billing.prices;
  extras int;
  cur_places int;
  new_amt int;
  due int;
  same boolean;   -- the plan and places it has: only the interval changes
  want bigint[];
  inv billing.invoices;
  iv text;    -- the interval paid for now
  nxt text;   -- the interval from the billing date, when it changes then
begin
  a := billing.lock_account(p_account);
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  if st.state = 'past_due' then raise exception 'pay the failed payment first' using errcode = '22023'; end if;
  if st.state <> 'active' or st.sub is null then raise exception 'no running plan' using errcode = '22023'; end if;
  if p_interval is not null and p_interval not in ('month', 'year') then
    raise exception 'monthly or yearly' using errcode = '22023';
  end if;
  select * into s from billing.subscriptions where id = st.sub for update;
  -- a cancelled plan buys nothing more: the screen offers Keep first
  if s.cancel_at_period_end then raise exception 'the plan is cancelled' using errcode = '22023'; end if;
  if s.period_end <= p_at then raise exception 'the renewal is due: pay it first' using errcode = '22023'; end if;
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  extras := coalesce(p_extra_places, case when p_plan = s.plan then s.extra_places else 0 end);
  if extras < 0 or (extras > 0 and not pl.allows_extra) then
    raise exception 'extra places are not sold on %', pl.name using errcode = '22023';
  end if;
  cur_places := (select places from billing.plans where code = s.plan) + s.extra_places;
  same := p_plan = s.plan and extras = s.extra_places;
  if pl.places + extras <= cur_places and not (same and billing.year_now(s, p_interval)) then
    raise exception 'that is not more places' using errcode = '22023';
  end if;

  -- monthly to yearly: the year now (billing.year_now). Otherwise the plan's interval now, and a given
  -- interval from the billing date (it replaces a switch booked earlier)
  iv := case when billing.year_now(s, p_interval) then 'year' else s.interval end;
  nxt := case when iv = s.interval then p_interval end;
  pr := billing.price_keeping_offer(p_plan, a.market, iv, s.offer, p_at);
  new_amt := pr.amount_minor + extras * pr.extra_place_minor;
  due := billing.upgrade_due(s, m, new_amt, iv, p_at);
  -- the sum the owner was shown (0: nothing to pay): never another one (SOLAR-763)
  if p_due <> (case when due < m.min_charge_minor then 0 else due end) then
    raise exception 'price changed' using errcode = '22023';
  end if;
  -- the same plan keeps the plants it has, whatever the page sent
  want := case when same then array(select plant from billing.seats where account = p_account and closed_at is null order by 1)
               else billing.final_choice(p_account, p_plants, pl.places + extras + billing.grant_places(p_account, p_at)) end;

  -- the same upgrade again (the card page closed, tried again): the same bill, while its sum is
  -- still today's (a day later the days left are fewer: a new bill at the new sum)
  select * into inv from billing.invoices
   where subscription = s.id and kind = 'upgrade' and status = 'open' and plan = p_plan and extra_places = extras
     and plants = want and expected_version = a.version and period_start = s.period_start
     and interval = iv and next_interval is not distinct from nxt and amount_minor = due
   order by created_at desc limit 1;
  if inv.id is not null then return billing.invoice_out(inv) || jsonb_build_object('applied', false); end if;
  if billing.payment_in_flight(p_account) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  perform billing.replace_card_pages(array(select id from billing.invoices
                                            where subscription = s.id and kind = 'upgrade' and status = 'open'), p_at);
  update billing.invoices set status = 'void' where subscription = s.id and kind = 'upgrade' and status = 'open';
  -- the bill names the period it is bought in; apply_upgrade moves it to the new year when the
  -- interval changes now
  insert into billing.invoices (account, subscription, kind, status, price, plan, interval, next_interval, offer, extra_places,
                                plan_amount_minor, extra_place_minor, amount_minor, tax_minor, currency, period_start,
                                period_end, period_key, expected_version, plants, created_at)
  values (p_account, s.id, 'upgrade', case when due < m.min_charge_minor then 'waived' else 'open' end, pr.id, p_plan,
          iv, nxt, s.offer, extras, pr.amount_minor, pr.extra_place_minor, due, pr.tax_minor, s.currency,
          s.period_start, s.period_end,
          extract(epoch from s.period_start)::bigint || ':' || p_plan || '+' || extras
            || case when iv <> s.interval then '@' || iv when nxt is not null then '>' || nxt else '' end,
          a.version, want, p_at)
  returning * into inv;
  perform billing.log_event(p_account, p_at, p_actor, 'upgrade',
                            jsonb_build_object('plan', s.plan, 'extras', s.extra_places, 'interval', s.interval),
                            jsonb_build_object('invoice', inv.id, 'plan', p_plan, 'extras', extras, 'due', due,
                                               'interval', iv, 'next_interval', nxt,
                                               'waived', inv.status = 'waived', 'plants', to_jsonb(want)));
  if inv.status = 'waived' then
    declare held boolean := billing.reading_held(p_account, p_at);              -- 0256
    begin
      perform billing.apply_upgrade(inv, p_at);
      if held and not billing.reading_held(p_account, p_at) then perform billing.readings_resume(p_account, p_at); end if;
    end;
    perform billing.bump(p_account);
    return billing.invoice_out(inv) || jsonb_build_object('applied', true);
  end if;
  return billing.invoice_out(inv) || jsonb_build_object('applied', false);
end $function$;

CREATE OR REPLACE FUNCTION billing.start_checkout(p_account uuid, p_plan text, p_interval text, p_extra_places integer, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_due integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  pl billing.plans;
  pr billing.prices;
  off text;
  extras int := coalesce(p_extra_places, 0);
  want bigint[];
  inv billing.invoices;
begin
  a := billing.lock_account(p_account);
  perform 1 from billing.offers order by code for update;      -- the last offer place goes to one checkout
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  if st.sub is not null then raise exception 'a plan is already running' using errcode = '22023'; end if;
  -- no new plan while money taken back is owed (B19): it is paid first
  if exists (select 1 from billing.invoices where account = p_account and kind = 'owed' and status = 'open') then
    raise exception 'money is owed: pay it first' using errcode = '22023';
  end if;
  -- a renewal paid before its plan ended may still be on its way: answered first (0248)
  if (select h.in_flight from billing.renewal_hold(p_account, p_at) h) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  if p_interval is null or p_interval not in ('month', 'year') then
    raise exception 'monthly or yearly' using errcode = '22023';
  end if;
  if extras < 0 or (extras > 0 and not pl.allows_extra) then
    raise exception 'extra places are not sold on %', pl.name using errcode = '22023';
  end if;
  off := billing.offer_for(p_account, p_at);
  if off is not null then pr := billing.price_for(p_plan, a.market, p_interval, off, p_at); end if;
  if pr.id is null then
    off := null;
    pr := billing.price_for(p_plan, a.market, p_interval, null, p_at);
  end if;
  if pr.id is null then raise exception 'no price for % %', p_plan, p_interval using errcode = '22023'; end if;

  -- the sum the owner was shown: never another one (SOLAR-763)
  if p_due <> pr.amount_minor + extras * pr.extra_place_minor then raise exception 'price changed' using errcode = '22023'; end if;

  want := billing.final_choice(p_account, p_plants, pl.places + extras + billing.grant_places(p_account, p_at));
  -- one open purchase bill per account: the same checkout again gets the same bill; another
  -- one replaces it, unless a payment on it may still take money
  select * into inv from billing.invoices
   where account = p_account and kind = 'purchase' and status = 'open' order by created_at desc limit 1;
  if inv.id is not null then
    if inv.price = pr.id and inv.offer is not distinct from off and inv.extra_places = extras and inv.plants = want
       and inv.expected_version = a.version then
      return billing.invoice_out(inv);
    end if;
    if billing.payment_in_flight(p_account) then
      raise exception 'a payment is already in progress' using errcode = '22023';
    end if;
    perform billing.replace_card_pages(array(select id from billing.invoices
                                              where account = p_account and kind = 'purchase' and status = 'open'), p_at);
    update billing.invoices set status = 'void' where account = p_account and kind = 'purchase' and status = 'open';
  end if;
  insert into billing.invoices (account, kind, price, plan, interval, offer, extra_places, plan_amount_minor,
                                extra_place_minor, amount_minor, tax_minor, currency, expected_version, plants, created_at)
  values (p_account, 'purchase', pr.id, p_plan, p_interval, off, extras, pr.amount_minor, pr.extra_place_minor,
          pr.amount_minor + extras * pr.extra_place_minor, pr.tax_minor, m.currency, a.version, want, p_at)
  returning * into inv;
  perform billing.log_event(p_account, p_at, p_actor, 'start_checkout', jsonb_build_object('state', st.state),
                            jsonb_build_object('invoice', inv.id, 'plan', p_plan, 'interval', p_interval,
                                               'extras', extras, 'offer', off, 'plants', to_jsonb(want)));
  return billing.invoice_out(inv);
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
    when 'start_checkout'   then billing.start_checkout(acc, p_args->>'plan', p_args->>'interval', null, plant_list, p_due => (p_args->>'due')::int)
    when 'upgrade'          then billing.upgrade(acc, p_args->>'plan', null, plant_list, p_interval => p_args->>'interval', p_due => (p_args->>'due')::int)
    when 'quote'            then billing.quote(acc, p_args->>'plan', p_args->>'interval')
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

revoke all on function billing.refund_rest(billing.payment_attempts, uuid, text, timestamptz) from public, anon, authenticated;
revoke all on function billing.upgrade(uuid, text, int, bigint[], timestamptz, text, text, int) from public, anon, authenticated;
revoke all on function billing.start_checkout(uuid, text, text, int, bigint[], timestamptz, text, int) from public, anon, authenticated;
