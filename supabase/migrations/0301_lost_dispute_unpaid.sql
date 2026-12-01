-- SOLAR-683 g: a lost dispute or a reversal is unpaid (31 Oct, Q3; rules B19). Each loss is a bill
-- of its own (kind owed), the running plan goes past due and the job charges that bill first on
-- the retry days, with every protection a renewal has; unpaid, the plan ends on day 15 and the
-- bill stays owed and payable. The card the money came back from is switched off. No new plan
-- and no delete while it is owed. The bills are the one record of money owed: amount_owed_minor goes.
-- Also: B16 (rules: Changed) a saved-card charge still pending after 24 hours stays open (no
-- failing on the clock), holds every new charge on the account, and a late success made before
-- the end brings the plan back. SOLAR-718: Payment history says how much of a payment came back.

alter table billing.invoices drop constraint invoices_kind_check;
alter table billing.invoices add constraint invoices_kind_check
  check (kind in ('purchase', 'renewal', 'upgrade', 'card_check', 'owed'));
-- a renewal paid while money taken back is owed goes back (it is paid after the money taken back)
alter table billing.refunds drop constraint refunds_reason_check;
alter table billing.refunds add constraint refunds_reason_check
  check (reason in ('stale', 'duplicate', 'unknown_account', 'wrong_amount', 'card_check', 'manual', 'reversed', 'owed_first'));
-- one bill per loss: the try and the dispute (or the reversal)
create unique index invoices_owed_once on billing.invoices (period_key) where kind = 'owed';

-- money owed before this change becomes a bill, collected like any other (none on 30 Nov)
insert into billing.invoices (account, subscription, kind, status, plan, interval, amount_minor, currency, period_key, created_at)
select i.account,
       (select s.id from billing.subscriptions s where s.account = i.account and s.status in ('active', 'past_due')
         order by s.started_at desc limit 1),
       'owed', 'open', i.plan, i.interval, i.amount_owed_minor, i.currency, 'owed:' || i.id || ':before-0301', now()
  from billing.invoices i
 where i.amount_owed_minor > 0 and i.account is not null and i.plan is not null;
update billing.subscriptions s set status = 'past_due', past_due_since = now(), version = s.version + 1
 where s.status = 'active' and exists (select 1 from billing.invoices i where i.subscription = s.id and i.kind = 'owed' and i.status = 'open');
-- the card an old loss came from is not charged again (an old copied try may not name it, so the
-- account's saved card goes; a new card is asked for), and a quote made before this goes stale
update billing.payment_methods pm set active = false, disabled_reason = 'dispute'
 where pm.active and exists (select 1 from billing.invoices i where i.account = pm.account and i.amount_owed_minor > 0);
update billing.accounts a set version = a.version + 1
 where exists (select 1 from billing.invoices i where i.account = a.id and i.amount_owed_minor > 0);
alter table billing.invoices drop column amount_owed_minor;

-- renewal_hold names every bill that keeps the plan (bills), not one; money_back takes the loss's key
drop function billing.renewal_hold(uuid, timestamptz);
drop function billing.money_back(billing.payment_attempts, billing.invoices, integer, text, timestamptz);

CREATE OR REPLACE FUNCTION billing.due_bill(p_account uuid, p_sub uuid)
 RETURNS billing.invoices
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- the bill to pay first: money taken back (oldest first, plan or not), then the plan's renewal
  select * from billing.invoices
   where status = 'open' and ((account = p_account and kind = 'owed') or (subscription = p_sub and kind = 'renewal'))
   order by kind = 'owed' desc, case when kind = 'owed' then created_at end, created_at desc, id
   limit 1
$function$;
;

CREATE OR REPLACE FUNCTION billing.card_page_end(p_att billing.payment_attempts, p_inv billing.invoices)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- when a card page with no final answer is failed, so nothing waits on it for ever: a renewal's
  -- a day after its plan's cutoff (0248), or after it opened if later (none while the plan has no
  -- cutoff); a money-back page the same, or a day after it opened when no plan runs. Others: never.
  select case p_inv.kind
    when 'renewal' then case when c is not null then greatest(p_att.created_at, c) + interval '24 hours' end
    when 'owed' then greatest(p_att.created_at, coalesce(c, p_att.created_at)) + interval '24 hours'
  end
    from (select billing.sub_cutoff(p_inv.subscription) c) x
$function$;
;

CREATE OR REPLACE FUNCTION billing.apply_owed(p_inv billing.invoices, p_paid timestamp with time zone, p_made timestamp with time zone, p_revive boolean)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare s billing.subscriptions;
begin
  select * into s from billing.subscriptions where id = p_inv.subscription for update;
  if s.id is null or s.status = 'active' or (s.status = 'ended' and not p_revive) then return; end if;
  -- paid after day 15 (the job not run yet): kept, but the plan ends as if the job had run first
  if s.status = 'past_due' and p_made > billing.sub_cutoff(s.id) then return; end if;
  -- the plan runs again only when nothing else of it is unpaid: no other money taken back (nor
  -- one paid only after day 15), no renewal fallen due. Else it stays past due in the same window.
  if s.period_end <= p_paid or exists (select 1 from billing.invoices x where x.account = p_inv.account and x.kind = 'owed'
                                         and x.id <> p_inv.id and (x.status = 'open' or x.paid_at > billing.sub_cutoff(s.id))) then
    return;
  end if;
  update billing.subscriptions set status = 'active', past_due_since = null, ended_at = null, version = version + 1
   where id = s.id;
end $function$;
;

CREATE OR REPLACE FUNCTION billing.money_back(p_att billing.payment_attempts, p_inv billing.invoices, p_amount integer, p_reason text, p_key text, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status;
  s billing.subscriptions;
  owed int := coalesce(p_amount, p_att.amount_minor);
  bill uuid;
begin
  if p_inv.account is null or p_inv.kind = 'card_check' then return jsonb_build_object('action', 'recorded'); end if;
  -- money taken back is unpaid (31 Oct, Q3), whichever bill it was: a bill of its own per loss
  -- (p_key: the dispute, or the reversal), so two losses on one payment add up
  st := billing.account_status(p_inv.account, p_at);
  if st.state in ('active', 'past_due') then select * into s from billing.subscriptions where id = st.sub for update; end if;
  insert into billing.invoices (account, subscription, kind, status, plan, interval, amount_minor, currency, period_key, created_at)
  values (p_inv.account, s.id, 'owed', 'open', p_inv.plan, p_inv.interval, owed, p_att.currency,
          'owed:' || p_att.id || ':' || p_key, p_at)
  on conflict (period_key) where kind = 'owed' do nothing
  returning id into bill;
  if bill is null then return jsonb_build_object('action', 'again'); end if;
  -- the card it came from is not charged again; a card added since is
  update billing.payment_methods set active = false, disabled_reason = case when p_reason = 'reversed' then 'reversed' else 'dispute' end
   where id = p_att.payment_method and active;
  -- a running plan goes past due from today (or stays in its window) and the job charges this
  -- bill first on the retry days; unpaid, the plan ends on day 15 and the bill stays owed
  if s.status = 'active' then
    update billing.subscriptions set status = 'past_due', past_due_since = p_at, version = version + 1 where id = s.id;
  elsif s.id is null then
    -- no plan running, so no job charges it: the owner is told it is due
    perform billing.outbox_put(p_inv.account, 'payment_due', bill, null, 'payment_due:' || bill, p_at, null, p_at);
  end if;
  perform billing.bump(p_inv.account);
  perform billing.log_event(p_inv.account, p_at, 'paystack', 'money_owed', null,
                            jsonb_build_object('invoice', p_inv.id, 'bill', bill, 'amount', owed), p_reason);
  return jsonb_build_object('action', case when s.id is not null then 'past_due' else 'owed' end, 'amount_minor', owed, 'bill', bill);
end $function$;
;

CREATE OR REPLACE FUNCTION billing.renewal_hold(p_account uuid, p_at timestamp with time zone, OUT in_flight boolean, OUT held_reference text, OUT bills uuid[], OUT cutoff timestamp with time zone)
 RETURNS record
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare s billing.subscriptions;
begin
  in_flight := false;
  select * into s from billing.subscriptions where account = p_account and started_at <= p_at
   order by started_at desc limit 1;
  if s.id is null then return; end if;
  -- the bills that keep the plan: its latest renewal (open, or void at the end) and the money
  -- taken back still owed on it
  bills := array(select r.id from (select id, status from billing.invoices where subscription = s.id and kind = 'renewal'
                                    order by created_at desc limit 1) r where r.status in ('open', 'void'))
           || array(select id from billing.invoices where subscription = s.id and kind = 'owed' and status = 'open'
                     order by created_at, id);
  if cardinality(bills) = 0 then bills := null; return; end if;
  cutoff := billing.sub_cutoff(s.id);
  select pa.reference into held_reference from billing.payment_attempts pa
   where pa.invoice = any(bills) and pa.channel = 'card_page' and pa.status in ('created', 'pending', 'unknown')
     and (pa.verified_processing or pa.verify_unanswered_at is not null)
     and (cutoff is null or (pa.created_at < cutoff and p_at < cutoff + interval '24 hours'))
   order by pa.created_at limit 1;
  in_flight := held_reference is not null
               or (exists (select 1 from billing.payment_attempts pa where pa.invoice = any(bills) and pa.channel = 'saved_card'
                              and pa.status in ('created', 'pending', 'unknown'))
                   and (cutoff is null or p_at < cutoff + interval '24 hours'));
  if cutoff is null or p_at < cutoff then held_reference := null; end if;
end $function$;
;

CREATE OR REPLACE FUNCTION billing.record_dispute(p_reference text, p_event text, p_status text, p_lost boolean, p_amount integer, p_at timestamp with time zone DEFAULT now(), p_dispute_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  att billing.payment_attempts;
  inv billing.invoices;
  o billing.old_references;
  resolve boolean := p_event = 'charge.dispute.resolve';
begin
  select * into att from billing.payment_attempts where reference = p_reference;
  if not found then
    -- an old paid charge kept only as a reference (copy_from_old, past 120 days): its bill and
    -- try come back from the copied record, so an open dispute blocks a delete and a lost one
    -- is owed. No plan link: the period it paid for is long over.
    select * into o from billing.old_references where reference = p_reference and status = 'paid' and account is not null
       and kind is not null and amount_minor is not null and (kind = 'card_check' or plan is not null);
    if not found then return jsonb_build_object('action', 'ignored'); end if;
    perform billing.lock_account(o.account);
    select * into att from billing.payment_attempts where reference = p_reference;
    if not found then
      insert into billing.invoices (account, kind, status, plan, interval, amount_minor, currency, created_at, paid_at)
      values (o.account, o.kind, 'paid', o.plan, o.interval, o.amount_minor, 'ZAR', o.settled_at, o.settled_at)
      returning id into inv.id;
      insert into billing.payment_attempts (invoice, reference, provider, channel, amount_minor, currency, status,
                                            gateway_response, created_at, settled_at)
      values (inv.id, p_reference, 'paystack', coalesce(o.channel, 'card_page'), o.amount_minor, 'ZAR', 'success',
              'copied: paid before the switch-over (restored for a dispute)', o.settled_at, o.settled_at)
      returning * into att;
    end if;
  end if;
  select * into inv from billing.invoices where id = att.invoice;
  if inv.account is not null then perform billing.lock_account(inv.account); end if;
  select * into inv from billing.invoices where id = att.invoice;
  select * into att from billing.payment_attempts where id = att.id for update;
  -- final per dispute: the same dispute again changes nothing; a new dispute (another id) on
  -- the same payment is its own
  if att.dispute_resolved_at is not null and not att.dispute_open
     and (p_dispute_id is null or p_dispute_id is not distinct from att.dispute_id) then
    return jsonb_build_object('action', 'again', 'status', att.dispute_status);
  end if;
  update billing.payment_attempts
     set dispute_status = coalesce(p_status, p_event), dispute_id = coalesce(p_dispute_id, dispute_id),
         dispute_open = not resolve, dispute_resolved_at = case when resolve then p_at end
   where id = att.id
  returning * into att;
  if inv.account is not null then
    perform billing.log_event(inv.account, p_at, 'paystack', 'dispute', null,
                              jsonb_build_object('reference', p_reference, 'dispute', p_dispute_id, 'event', p_event,
                                                 'status', p_status, 'lost', p_lost));
    -- open while any dispute on this payment is: one with a notice and no resolve (a dispute id is
    -- final once resolved, so a late notice of it changes nothing), and no resolve with no id after it
    update billing.payment_attempts set dispute_open = exists (
      select 1 from billing.account_events e
       where e.account = inv.account and e.kind = 'dispute' and e.after->>'reference' = p_reference
         and e.after->>'event' <> 'charge.dispute.resolve'
         and not exists (select 1 from billing.account_events r
                          where r.account = e.account and r.kind = 'dispute' and r.after->>'reference' = p_reference
                            and r.after->>'event' = 'charge.dispute.resolve'
                            and ((e.after->>'dispute' is not null and r.after->>'dispute' = e.after->>'dispute')
                                 or (r.after->>'dispute' is null and (r.at, r.id) > (e.at, e.id)))))
     where id = att.id
    returning * into att;
  end if;
  if not (resolve and coalesce(p_lost, false)) then return jsonb_build_object('action', 'recorded'); end if;
  return billing.money_back(att, inv, p_amount, 'dispute_lost', coalesce(p_dispute_id, 'dispute'), p_at);
end $function$;
;

CREATE OR REPLACE FUNCTION billing.end_sub(p_sub uuid, p_ended_at timestamp with time zone, p_reason text, p_at timestamp with time zone, p_actor text, p_bump boolean DEFAULT true)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare s billing.subscriptions;
begin
  update billing.subscriptions set status = 'ended', ended_at = p_ended_at, past_due_since = null, version = version + 1
   where id = p_sub and status in ('active', 'past_due') returning * into s;
  if not found then return; end if;
  -- money taken back stays owed when the plan ends (B19)
  update billing.invoices set status = 'void' where subscription = p_sub and status = 'open' and kind <> 'owed';
  if p_bump then perform billing.bump(s.account); end if;
  perform billing.log_event(s.account, p_at, p_actor, 'plan_ended', null,
                            jsonb_build_object('sub', p_sub, 'ended_at', p_ended_at), p_reason);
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
  made timestamptz;
  left_minor bigint;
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
      when inv.kind in ('purchase', 'upgrade') and inv.expected_version is distinct from a.version then 'stale'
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
      when inv.kind = 'upgrade' and (s.period_start <> inv.period_start or inv.period_end <= paid or inv.period_end <= p_at
             or exists (select 1 from billing.invoices x where x.subscription = s.id and x.kind = 'renewal'
                           and x.status <> 'void' and x.period_start >= inv.period_end)) then 'stale'
      when inv.kind = 'renewal' and s.period_end <> inv.period_start then 'duplicate'
    end;
    if why is not null then
      update billing.payment_attempts set status = 'not_applied', settled_at = p_at, claimed_until = null,
                                          gateway_response = msg, verified_processing = false,
                                          verify_unanswered_at = null where id = att.id;
      -- a refund of ours already on record for this try is the one (one made by hand is not:
      -- the rest goes back too): never a second, and no refund id
      -- back, so the caller sends nothing (one still owed goes with the daily job's refunds)
      rid := case when not exists (select 1 from billing.refunds rf where rf.attempt = att.id and rf.reason <> 'manual')
                  then billing.refund_due(att.id, att.reference, a.id, att.currency, why, p_at) end;
      -- what a hand refund already sent back is not asked for twice: the rest, or nothing
      left_minor := att.amount_minor - (select coalesce(sum(rf.amount_minor), 0) from billing.refunds rf
                                         where rf.attempt = att.id and rf.reason = 'manual' and rf.status <> 'failed');
      if rid is not null and left_minor < att.amount_minor then
        if left_minor > 0 then
          update billing.refunds set amount_minor = left_minor where id = rid and status = 'due';
        else
          update billing.refunds set status = 'processed', last_error = 'refunded by hand', updated_at = p_at
           where id = rid and status = 'due';
          rid := null;
        end if;
      end if;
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
      when 'upgrade' then perform billing.apply_upgrade(inv, paid);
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
;

CREATE OR REPLACE FUNCTION billing.run(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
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
  -- Nothing is failed here without asking Paystack: a try with no answer is verified (below), and
  -- only the card service's final answer settles a saved-card charge, however long (B16; alerted
  -- as attempt_pending). Every change to a try goes through apply_payment under its account lock.
  -- tries whose lease ran out: Paystack is asked before anything new is charged
  select coalesce(jsonb_agg(reference order by verify_unanswered_at nulls first, created_at), '[]') into verify from (
    select reference, created_at, verify_unanswered_at from billing.payment_attempts
     where status in ('created', 'pending', 'unknown') and claimed_until <= p_at
     -- tries the card service did not answer last time go to the back, so they cannot starve the rest
     order by verify_unanswered_at nulls first, created_at limit 200) v;
  for r in select id from billing.subscriptions where status in ('active', 'past_due') order by account loop
    exit when jsonb_array_length(charges) >= 300;
    one := billing.run_one(r.id, p_at);
    continue when one is null;
    steps := jsonb_set(steps, array[one->>'step'], to_jsonb(coalesce((steps->>(one->>'step'))::int, 0) + 1));
    if one ? 'charge' then charges := charges || jsonb_build_array(one->'charge'); end if;
  end loop;
  with c as (
    update billing.refunds set status = 'sending', claimed_until = p_at + interval '10 minutes', tries = tries + 1, updated_at = p_at
     where (status in ('due', 'failed') and reason <> 'manual' and (next_try_at is null or next_try_at <= p_at))
        or (status = 'sending' and claimed_until <= p_at)
    returning id, reference, amount_minor)
  select coalesce(jsonb_agg(jsonb_build_object('refund', id, 'reference', reference, 'amount_minor', amount_minor)), '[]')
    into refunds from c;
  return jsonb_build_object('verify', verify, 'charges', charges, 'refunds', refunds, 'steps', steps);
end $function$;
;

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
  if s.period_end <= p_at then perform billing.ensure_renewal(s.id, p_at); end if;
  -- the bill charged first: money taken back, then the renewal (one per retry day: a later bill
  -- waits until the one before it is paid)
  inv := billing.due_bill(s.account, s.id);
  if inv.id is null or (inv.kind = 'renewal' and s.period_end > p_at) then return null; end if;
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
  -- open does not stop a retry, nor a payment refunded because money taken back was owed),
  -- or a charge may still be taking money (verified first)
  if exists (select 1 from billing.payment_attempts pa
              where invoice = inv.id and status <> 'void'
                and not exists (select 1 from billing.refunds rf where rf.attempt = pa.id and rf.reason = 'owed_first')
                and ((channel in ('saved_card', 'none') and created_at >= due_from) or status in ('created', 'unknown'))) then
    return null;
  end if;
  -- any try on the account that may still take money (a bank challenge, an open card page,
  -- an unanswered charge, a card page on a replaced bill, a saved-card charge on any bill: B16):
  -- nothing is charged again until it is settled or verified
  if exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
              where i.account = s.account
                and ((i.status = 'open' and pa.status in ('created', 'pending', 'unknown'))
                     or (pa.channel = 'card_page' and pa.status = 'pending')
                     or (pa.channel = 'saved_card' and pa.status in ('created', 'pending', 'unknown')))) then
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
    -- nothing to charge: a failed try, so the payment is due (its email). A renewal on day 0 (the
    -- window starts); money taken back once, on its first retry day.
    if s.status = 'active' or (inv.kind = 'owed' and not exists (select 1 from billing.payment_attempts where invoice = inv.id
                                                                    and channel in ('saved_card', 'none'))) then
      insert into billing.payment_attempts (invoice, reference, provider, channel, amount_minor, currency, status,
                                            gateway_response, created_at, settled_at)
      values (inv.id, billing.new_reference(), 'paystack', 'none', inv.amount_minor, inv.currency, 'failed',
              'no usable card', p_at, p_at);
      if inv.kind = 'owed' then return jsonb_build_object('step', 'no_card'); end if;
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
;

CREATE OR REPLACE FUNCTION billing.payment_in_flight(p_account uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- a try that may still take money; a saved-card charge on any bill, the bill ended or not (B16)
  select exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                  where i.account = p_account and pa.status in ('created', 'pending', 'unknown')
                    and ((i.status = 'open' and not (pa.channel = 'card_page' and pa.status = 'pending'))
                         or pa.channel = 'saved_card'))
$function$;
;

CREATE OR REPLACE FUNCTION billing.plan_ended_held(p_account uuid, p_sub text, p_at timestamp with time zone)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare h record;
begin
  if (select s.id::text from billing.subscriptions s where s.account = p_account order by started_at desc limit 1)
     is distinct from p_sub then return false; end if;
  select * into h from billing.renewal_hold(p_account, p_at);
  if h.in_flight then return true; end if;
  if h.bills is null or h.cutoff is null or p_at >= h.cutoff + interval '24 hours' then return false; end if;
  return exists (select 1 from billing.payment_attempts pa where pa.invoice = any(h.bills) and pa.channel = 'card_page'
                    and pa.status in ('created', 'pending', 'unknown') and pa.created_at < h.cutoff);
end $function$;
;

CREATE OR REPLACE FUNCTION billing.renewal_pages(p_account uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select coalesce(jsonb_agg(pa.reference order by pa.created_at), '[]'::jsonb)
    from billing.payment_attempts pa
   where pa.invoice = any(coalesce((select h.bills from billing.renewal_hold(p_account, p_at) h), '{}'))
     and pa.channel = 'card_page' and pa.status in ('created', 'pending', 'unknown')
$function$;
;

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
;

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
  if inv.kind = 'renewal' then
    st := billing.account_status(inv.account, p_at);
    if st.state not in ('active', 'past_due') or st.sub is distinct from inv.subscription then
      raise exception 'this payment is no longer due' using errcode = '22023';
    end if;
    -- past the cutoff and still running: a payment on it is being checked
    if st.plan_ends_at <= p_at then raise exception 'a payment is already in progress' using errcode = '22023'; end if;
  end if;
  -- no new plan or renewal while money taken back is owed (B19): it is paid first
  if inv.kind in ('purchase', 'renewal') and exists (select 1 from billing.invoices where account = inv.account and kind = 'owed' and status = 'open') then
    raise exception 'money is owed: pay it first' using errcode = '22023';
  end if;
  -- a new plan waits for a renewal paid before its plan ended (before the cached page below)
  if inv.kind = 'purchase' and (select h.in_flight from billing.renewal_hold(inv.account, p_at) h) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  if p_channel not in ('saved_card', 'card_page') then raise exception 'bad channel' using errcode = '22023'; end if;
  -- an offer price held 30 minutes (billing.offer_for): past that, with no payment under way, the
  -- quote is paid only while a place is still free; else a new quote at today's price
  if inv.kind = 'purchase' and inv.offer is not null and inv.created_at <= p_at - interval '30 minutes'
     -- the offer lock as checkout takes it (after the account's): the last place goes to one
     and (select true from (select 1 from billing.offers order by code for update) l limit 1)
     and not exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id
                        and pa.status in ('created', 'pending', 'unknown') and pa.created_at > p_at - interval '30 minutes')
     and billing.offer_for(inv.account, p_at) is distinct from inv.offer then
    raise exception 'that price has ended: choose your plan again' using errcode = '22023';
  end if;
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

  -- any open bill of the account, or a saved-card charge on any bill (B16): a try there may still take money
  select jsonb_agg(pa.reference order by pa.created_at) into stale
    from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
   where i.account = inv.account and (i.status = 'open' or pa.channel = 'saved_card') and pa.status in ('created', 'pending', 'unknown')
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
;

CREATE OR REPLACE FUNCTION billing.start_checkout(p_account uuid, p_plan text, p_interval text, p_extra_places integer, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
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
;

CREATE OR REPLACE FUNCTION billing.pay_now(p_account uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare st billing.status; s billing.subscriptions; inv billing.invoices;
begin
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  -- money taken back first, plan or not
  inv := billing.due_bill(p_account, null);
  if inv.id is not null then return billing.invoice_out(inv); end if;
  if st.sub is null or st.state not in ('active', 'past_due') then raise exception 'nothing to pay' using errcode = '22023'; end if;
  select * into s from billing.subscriptions where id = st.sub;
  if s.period_end > p_at then raise exception 'nothing to pay' using errcode = '22023'; end if;
  return billing.invoice_out(billing.ensure_renewal(s.id, p_at));
end $function$;
;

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
  -- the bill to pay: money taken back whenever it is owed, the renewal while past due
  inv := billing.due_bill(p_account, case when st.state = 'past_due' then st.sub end);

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
                  'id', inv.id, 'kind', inv.kind, 'taken_at', case when inv.kind = 'owed' then inv.created_at end, 'plan', inv.plan, 'plan_name', inv.plan_name, 'interval', inv.interval,
                  'amount_minor', inv.amount_minor, 'currency', inv.currency) end);
end $function$;
;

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
  owed := (select coalesce(sum(amount_minor), 0) from billing.invoices where account = p_account and kind = 'owed' and status = 'open');
  dispute := exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                      where i.account = p_account and pa.dispute_open);
  -- a row the clock has ended (the job not run yet) is no running plan
  if p_state in ('active', 'past_due') then s := billing.live_sub(p_account); end if;
  if s.id is not null then
    if s.next_price is not null then select * into np from billing.prices where id = s.next_price; end if;
  end if;
  due := billing.due_bill(p_account, s.id);
  if due.id is not null then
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
;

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
  if exists (select 1 from billing.invoices where account = p_account and kind = 'owed' and status = 'open') then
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
;

CREATE OR REPLACE FUNCTION billing.outbox_on_attempt()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare inv billing.invoices;
begin
  if new.status = 'failed' and (tg_op = 'INSERT' or old.status is distinct from 'failed')
     and coalesce(new.gateway_response, '') not like 'copied: %' and not new.hard_decline
     -- the owner's own card page shows its result on screen: no email (0248)
     and new.channel in ('saved_card', 'none') then
    select * into inv from billing.invoices where id = new.invoice;
    if inv.kind in ('renewal', 'owed') and new.channel = 'none' then
      -- no card to charge on the due date: the payment is due, not failed
      perform billing.outbox_put(inv.account, 'payment_due', inv.id, new.id::text, 'payment_due:' || inv.id,
                                 coalesce(new.settled_at, new.created_at), null, coalesce(new.settled_at, new.created_at));
    elsif inv.kind in ('renewal', 'owed') then
      perform billing.outbox_put(inv.account, 'payment_failed', inv.id, new.id::text, 'payment_failed:' || new.id,
                                 coalesce(new.settled_at, new.created_at), null, coalesce(new.settled_at, new.created_at));
    end if;
  end if;
  return null;
end $function$;
;

CREATE OR REPLACE FUNCTION billing.outbox_on_invoice()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  if new.status = 'paid' and old.status is distinct from 'paid' and new.kind in ('purchase', 'renewal', 'upgrade', 'owed')
     and new.amount_minor > 0 then
    perform billing.outbox_put(new.account, 'receipt', new.id, null, 'receipt:' || new.id, new.paid_at, null, new.paid_at);
  end if;
  return null;
end $function$;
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
      -- money taken back with no plan running: due until paid, card or not
      if inv.kind = 'owed' and st.sub is null then return null; end if;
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
              'id', inv.id, 'kind', inv.kind, 'plan', inv.plan, 'plan_name', inv.plan_name,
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

CREATE OR REPLACE FUNCTION billing.payment_reminder_put(p_account uuid, st billing.status, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare inv uuid; c record;
begin
  if st.plan_ends_at is null or st.plan_ends_at - p_at > interval '4 days' then return; end if;
  inv := (billing.due_bill(p_account, st.sub)).id;
  if inv is null then return; end if;
  select * into c from billing.payment_reminder_check(p_account, inv, p_at);
  if c.stop is null and c.wait is null then
    perform billing.outbox_put(p_account, 'payment_reminder', inv, null, 'payment_reminder:' || inv, p_at, null, p_at);
  end if;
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
  if inv.id is null or inv.kind not in ('renewal', 'owed') then stop := 'no renewal bill'; return; end if;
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
                             where (pa.invoice = (select i.id from billing.invoices i where i.subscription = s.id
                                                     and i.kind = 'renewal' order by i.created_at desc limit 1)
                                    or pa.invoice in (select i.id from billing.invoices i where i.subscription = s.id and i.kind = 'owed'))
                               and pa.channel = 'card_page' and pa.created_at < coalesce(o.ended_at, s.ended_at)
                               and (pa.status in ('created', 'pending', 'unknown')
                                    or (pa.status = 'failed' and pa.gateway_response like 'timeout: %'))),
    -- money taken back still owed at the end (SOLAR-720): the email names it, even if paid since
    'owed_minor', (select coalesce(sum(i.amount_minor), 0) from billing.invoices i
                    where i.account = o.account and i.kind = 'owed' and i.status <> 'void'
                      and i.created_at < coalesce(o.ended_at, s.ended_at)
                      and (i.paid_at is null or i.paid_at >= coalesce(o.ended_at, s.ended_at))))
    from billing.subscriptions s where s.id::text = o.ref
$function$;
;

CREATE OR REPLACE FUNCTION billing.screen_state(p_account uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s jsonb;
  a billing.accounts;
  m billing.markets;
  sub billing.subscriptions;
  last_sub billing.subscriptions;
  next_places int;
  prices jsonb;
  plant_list jsonb;
begin
  s := billing.account_state(p_account, p_at);
  if s is null then return null; end if;
  select * into a from billing.accounts where id = p_account;
  select * into m from billing.markets where code = a.market;
  if s->>'state' in ('active', 'past_due') then sub := billing.live_sub(p_account); end if;
  select * into last_sub from billing.subscriptions where account = p_account and started_at <= p_at
   order by started_at desc limit 1;
  if sub.id is not null then
    next_places := coalesce((select pl.places from billing.prices pr join billing.plans pl on pl.code = pr.plan
                              where pr.id = sub.next_price),
                            (select places from billing.plans where code = sub.plan))
                   + coalesce(sub.next_extra_places, sub.extra_places) + billing.grant_places(p_account, p_at);
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'plan', pl.code, 'name', pl.name, 'places', pl.places, 'interval', iv.x,
           'amount_minor', pr.amount_minor, 'list_minor', lp.amount_minor, 'offer', pr.offer,
           'currency', m.currency) order by pl.places, iv.x), '[]'::jsonb)
    into prices
    from billing.plans pl cross join (values ('month'), ('year')) iv (x)
    cross join lateral billing.price_shown(p_account, pl.code, iv.x, p_at) pr
    cross join lateral billing.price_for(pl.code, a.market, iv.x, null, p_at) lp
   where pr.id is not null;

  -- each plant: what letting it go would do, and a booked drop
  select coalesce(jsonb_agg(p || jsonb_build_object(
           'kept_elsewhere', billing.kept_elsewhere(p_account, (p->>'plant')::bigint, p_at),
           -- a payment on its way: letting it go now keeps its history until that payment is answered
           'payment_hold', billing.payment_hold((p->>'plant')::bigint, p_at),
           'drop_at_period_end', coalesce((select se.drop_at_period_end from billing.seats se
                                             where se.account = p_account and se.plant = (p->>'plant')::bigint
                                               and se.closed_at is null), false),
           -- the logins that list it now, and the ones it went from (removing the last route deletes it)
           'logins', coalesce((select jsonb_agg(l.id order by l.linked_at) from plants.login_info l
                                 join plants.list_info lp on lp.login = l.id
                                where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is null), '[]'::jsonb),
           'gone_logins', coalesce((select jsonb_agg(l.id order by l.linked_at) from plants.login_info l
                                      join plants.list_info lp on lp.login = l.id
                                     where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is not null), '[]'::jsonb),
           'claimed', exists (select 1 from plants.claim_info c where c.account = p_account and c.plant = (p->>'plant')::bigint),
           -- it came through the share: removing the shared group lets it go (api_link_remove)
           'shared', exists (select 1 from plants.user_plants pu join plants.login_info sa on sa.id = pu.account_id
                              where sa.kind = 'share' and pu.plant_id = (p->>'plant')::bigint
                                and pu.user_id = a.user_id))
         order by (p->>'plant')::bigint), '[]'::jsonb)
    into plant_list from jsonb_array_elements(s->'plants') p;

  return s || jsonb_build_object(
    'plants', plant_list,
    'at', p_at,                                  -- when this was read: dates before it have passed
    'time_zone', coalesce(a.time_zone, m.default_time_zone),
    'locale', a.locale,
    'plan_name', (select name from billing.plans where code = s->>'plan'),
    'next_plan_name', (select name from billing.plans where code = s->>'next_plan'),
    'next_places', next_places,
    'fit_all_name', (select name from billing.plans where code = s->>'fit_all_plan'),
    'last_plan', last_sub.plan,
    'last_plan_name', (select name from billing.plans where code = last_sub.plan),
    'had_plan', last_sub.id is not null,
    -- ended on a plan from us (a grant ended last), not on a paid plan or the free week
    'grant_ended', s->>'state' = 'ended' and exists (select 1 from billing.grants g where g.account = p_account
                      and g.ends_at = (s->>'access_ended_at')::timestamptz),
    'retention_days', m.retention_days,
    'trial_places', m.trial_places,
    -- the free week's last two days; a booked cancel's last three
    'trial_ends_soon', s->>'state' = 'trialing' and (s->>'trial_ends_at')::timestamptz - p_at <= interval '2 days',
    'cancel_soon', (s->>'cancel_at')::timestamptz - p_at <= interval '3 days',
    -- what a cancel (booked now, or already booked) means: this account's deadline, shown when
    -- it is the one that decides for a chosen plant, that is no other account would keep that
    -- plant's history longer on what is booked now. Null: no such plant.
    'if_cancelled_delete_at', case when sub.id is not null
                                    and exists (select 1 from jsonb_array_elements(plant_list) p
                                                 where (p->>'chosen')::boolean and not (p->>'purged')::boolean
                                                   and coalesce(billing.kept_by_others_until(p_account, (p->>'plant')::bigint, p_at),
                                                                '-infinity') <= sub.period_end + make_interval(days => m.retention_days))
                                   then sub.period_end + make_interval(days => m.retention_days) end,
    -- the earliest "kept until" among the chosen plant_list (null: nothing waits to be deleted)
    'history_kept_until', (select min((p->>'delete_at')::timestamptz) from jsonb_array_elements(plant_list) p
                            where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at),
    'history_purged', exists (select 1 from jsonb_array_elements(plant_list) p where (p->>'chosen')::boolean and (p->>'purged')::boolean),
    'prices', prices,
    'logins', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'brand', l.brand, 'username', l.username,
                          'status', l.status) order by l.linked_at)
                          from plants.login_info l where l.account = p_account), '[]'::jsonb),
    'bills', coalesce((select jsonb_agg(b order by b->>'paid_at' desc) from (
                select jsonb_build_object('id', i.id, 'kind', i.kind, 'plan', i.plan,
                         'plan_name', i.plan_name, 'interval', i.interval,
                         'amount_minor', i.amount_minor, 'currency', i.currency, 'paid_at', i.paid_at,
                         'period_start', i.period_start, 'period_end', i.period_end,
                         'taken_at', case when i.kind = 'owed' then i.created_at end,
                         -- what came back of it (all, or part): the payment stays listed (SOLAR-489)
                         'refunded_minor', (select coalesce(sum(coalesce(r.amount_minor, pa.amount_minor)), 0)
                                              from billing.payment_attempts pa join billing.refunds r on r.attempt = pa.id
                                             where pa.invoice = i.id and r.status = 'processed'
                                               and pa.status in ('success', 'reversed'))) b
                  from billing.invoices i
                 where i.account = p_account and i.status = 'paid' and i.kind <> 'card_check' and i.amount_minor > 0
                 order by i.paid_at desc limit 6) x), '[]'::jsonb));
end $function$;
;

revoke all on function billing.due_bill(uuid, uuid) from public, anon, authenticated;
revoke all on function billing.card_page_end(billing.payment_attempts, billing.invoices) from public, anon, authenticated;
revoke all on function billing.apply_owed(billing.invoices, timestamptz, timestamptz, boolean) from public, anon, authenticated;
revoke all on function billing.money_back(billing.payment_attempts, billing.invoices, integer, text, text, timestamptz) from public, anon, authenticated;
revoke all on function billing.renewal_hold(uuid, timestamptz) from public, anon, authenticated;
