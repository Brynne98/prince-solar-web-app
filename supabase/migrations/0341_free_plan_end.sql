-- SOLAR-767: the free plan's end. A plan picked while it runs is booked: its row starts on the day the
-- free plan ends and the job charges it then, like a renewal (nothing before). Emails 14 and 2 days
-- before the end and at it, the dates the screens show, and an account on it may be deleted.

begin;

insert into billing.outbox_kinds (key, reminder) values ('free_ends_soon', true), ('free_ended', true);
insert into msg.kinds (kind, channel, route, lane, ttl) values
  ('free_ends_soon', 'email', 'outbox', 'urgent', interval '7 days'),
  ('free_ended', 'email', 'outbox', 'urgent', interval '7 days');

-- when the plans given for free end: null when none runs, or one has no end
CREATE OR REPLACE FUNCTION billing.free_until(p_account uuid, p_at timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select case when bool_or(ends_at is null) then null else max(ends_at) end from billing.grants
   where account = p_account and starts_at <= p_at and (ends_at is null or ends_at > p_at)
$function$;

-- a plan booked for the free plan's end: it has not started
CREATE OR REPLACE FUNCTION billing.booked_sub(p_account uuid, p_at timestamp with time zone)
 RETURNS billing.subscriptions
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select * from billing.subscriptions where account = p_account and status = 'active' and started_at > p_at
$function$;

-- Books a plan for the free plan's end. A saved card books at once; with none, a card check that
-- carries the choice comes first (apply_payment books it). p_card: that check, paid.
CREATE OR REPLACE FUNCTION billing.book_plan(p_account uuid, p_plan text, p_interval text, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_due integer DEFAULT NULL::integer, p_card billing.invoices DEFAULT NULL::billing.invoices)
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
  free timestamptz;
  want bigint[];
  had bigint[];
  bad bigint;
  inv billing.invoices;
  old billing.subscriptions;
  given int;
begin
  a := billing.lock_account(p_account);
  perform 1 from billing.offers order by code for update;      -- the last offer place goes to one
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  if st.sub is not null then raise exception 'a plan is already running' using errcode = '22023'; end if;
  free := billing.free_until(p_account, p_at);
  if free is null then raise exception 'no free plan is running' using errcode = '22023'; end if;
  if exists (select 1 from billing.invoices where account = p_account and kind = 'owed' and status = 'open') then
    raise exception 'money is owed: pay it first' using errcode = '22023';
  end if;
  -- a payment that may still start a plan now (its page opened before the free plan) is answered first
  if exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
              where i.account = p_account and i.kind <> 'card_check' and pa.status in ('created', 'pending', 'unknown')) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  if p_interval is null or p_interval not in ('month', 'year') then raise exception 'monthly or yearly' using errcode = '22023'; end if;
  -- picked again: the offer it was booked at is kept, as on a running plan (price_shown)
  old := billing.booked_sub(p_account, p_at);
  pr := billing.price_shown(p_account, p_plan, p_interval, p_at);
  off := pr.offer;
  if pr.id is null then raise exception 'no price for % %', p_plan, p_interval using errcode = '22023'; end if;
  if p_due <> pr.amount_minor then raise exception 'price changed' using errcode = '22023'; end if;
  -- the plants it keeps, of the ones chosen: the rest go when it is paid (as a booked smaller plan)
  if p_plants is null then raise exception 'choose the plants first' using errcode = '22023'; end if;
  had := array(select plant from billing.seats where account = p_account and closed_at is null order by 1);
  want := array(select distinct x from unnest(p_plants) x order by 1);
  select x into bad from unnest(want) x where x <> all (had) limit 1;
  if found then raise exception 'plant % is not chosen', bad using errcode = '22023'; end if;
  if cardinality(want) > pl.places then raise exception 'that plan has % places', pl.places using errcode = '22023'; end if;

  if (billing.active_method(p_account)).id is null then
    if p_card.id is not null then raise exception 'no saved card' using errcode = 'P0002'; end if;
    -- one choice waits at a time: an earlier card check with one books nothing now
    perform billing.replace_card_pages(array(select id from billing.invoices where account = p_account and kind = 'card_check'
                                               and status = 'open' and plan is not null), p_at);
    update billing.invoices set status = 'void' where account = p_account and kind = 'card_check' and status = 'open' and plan is not null;
    insert into billing.invoices (account, kind, price, plan, interval, offer, plan_amount_minor, amount_minor, currency,
                                  expected_version, plants, created_at)
    values (p_account, 'card_check', pr.id, p_plan, p_interval, off, pr.amount_minor, m.min_charge_minor, m.currency,
            a.version, want, p_at)
    returning * into inv;
    return billing.invoice_out(inv);
  end if;

  given := billing.grant_places(p_account, p_at);
  if old.id is not null then delete from billing.subscriptions where id = old.id; end if;
  -- its first charge is a renewal due the day it starts. Until that is paid it keeps the free plan's
  -- places, so no plant stops over a payment being tried again.
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor, extra_places,
                                     offer, status, started_at, billing_day, period_start, period_end, next_price, next_extra_places, created_at)
  values (p_account, pr.id, p_plan, m.currency, p_interval, pr.amount_minor, 0, greatest(given - pl.places, 0),
          off, 'active', free, extract(day from free at time zone m.default_time_zone), least(p_at, free - interval '1 second'), free, pr.id, 0, p_at);
  update billing.seats set drop_at_period_end = (plant <> all (want)) where account = p_account and closed_at is null;
  perform billing.bump(p_account);
  perform billing.log_event(p_account, p_at, p_actor, 'plan_booked',
    case when old.id is not null then jsonb_build_object('plan', old.plan, 'interval', old.interval) end,
    jsonb_build_object('plan', p_plan, 'interval', p_interval, 'amount', pr.amount_minor, 'offer', off, 'from', free, 'plants', to_jsonb(want)));
  return jsonb_build_object('kind', 'booked', 'status', 'booked', 'from', free);
end $function$;

drop function billing.start_checkout(uuid, text, text, int, bigint[], timestamptz, text, int);
CREATE OR REPLACE FUNCTION billing.start_checkout(p_account uuid, p_plan text, p_interval text, p_extra_places integer, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_due integer DEFAULT NULL::integer, p_book boolean DEFAULT NULL::boolean)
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
  -- on a free plan with an end: booked for that day, nothing charged now (SOLAR-767)
  if billing.free_until(p_account, p_at) is not null then
    return billing.book_plan(p_account, p_plan, p_interval, p_plants, p_at, p_actor, p_due);
  end if;
  -- shown as booked, and the free plan ended meanwhile: shown again as a payment, never charged unseen
  if p_book then raise exception 'price changed' using errcode = '22023'; end if;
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

CREATE OR REPLACE FUNCTION billing.offer_for(p_account uuid, p_at timestamp with time zone)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select o.code from billing.offers o
   where o.valid_from <= p_at and (o.valid_until is null or o.valid_until > p_at)
     and (not o.first_time_only or not exists (select 1 from billing.subscriptions s where s.account = p_account and s.started_at <= p_at))
     and (o.max_members is null
          or (select count(*) from (
                select s.account from billing.subscriptions s where s.offer = o.code and s.account <> p_account
                union
                select i.account from billing.invoices i
                 where i.offer = o.code and i.kind = 'purchase' and i.status = 'open' and i.account <> p_account
                   -- made by now, not only before this one began: a checkout that waited its turn for
                   -- the offer lock counts the one just ahead of it (SOLAR-764)
                   and i.created_at <= greatest(p_at, clock_timestamp())
                   -- a checkout holds its place for 30 minutes from the quote or its card page, and
                   -- after that only while a payment is under way: a saved-card charge not answered,
                   -- or a page the provider called processing. A payment that lands after its place went
                   -- still gets the price it was quoted: the only way past the cap (alert offer_over_cap)
                   and (i.created_at > p_at - interval '30 minutes'
                        or exists (select 1 from billing.payment_attempts pa where pa.invoice = i.id
                                      and pa.status in ('created', 'pending', 'unknown')
                                      and (pa.created_at > p_at - interval '30 minutes' or pa.verified_processing
                                           or pa.channel <> 'card_page')))) x
               where not exists (select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id
                                  where a.id = x.account)) < o.max_members)
   order by o.valid_from desc limit 1
$function$;

CREATE OR REPLACE FUNCTION billing.quote(p_account uuid, p_plan text, p_interval text, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  s billing.subscriptions;
  pl billing.plans;
  pr billing.prices;
  npr billing.prices;
  cur_places int;
  due int;
  ex int;
  iv text;
  nxt text;
begin
  select * into a from billing.accounts where id = p_account;
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  if st.sub is null then
    -- a first plan is monthly unless asked (api_plan_quote passes null through since 0279)
    p_interval := coalesce(p_interval, 'month');
    pr := billing.price_shown(p_account, p_plan, p_interval, p_at);
    if billing.free_until(p_account, p_at) is not null then
      return jsonb_build_object('kind', 'booked', 'plan', p_plan, 'plan_name', pl.name, 'places', pl.places,
        'interval', p_interval, 'due_minor', 0, 'next_amount_minor', pr.amount_minor,
        'next_at', billing.free_until(p_account, p_at), 'currency', m.currency, 'offer', pr.offer);
    end if;
    return jsonb_build_object('kind', 'purchase', 'plan', p_plan, 'plan_name', pl.name, 'places', pl.places,
      'interval', p_interval, 'due_minor', pr.amount_minor, 'next_amount_minor', pr.amount_minor,
      'next_at', billing.add_period(p_at, p_interval, extract(day from p_at at time zone m.default_time_zone)::int, m.default_time_zone),
      'currency', m.currency, 'offer', pr.offer);
  end if;
  s := billing.live_sub(p_account);
  cur_places := (select places from billing.plans where code = s.plan) + s.extra_places;
  if pl.places > cur_places or (p_plan = s.plan and billing.year_now(s, p_interval)) then
    iv := case when billing.year_now(s, p_interval) then 'year' else s.interval end;
    ex := case when p_plan = s.plan then s.extra_places else 0 end;    -- as upgrade
    nxt := case when iv = s.interval then p_interval end;
    pr := billing.price_keeping_offer(p_plan, a.market, iv, s.offer, p_at);
    if nxt is not null then npr := billing.price_keeping_offer(p_plan, a.market, nxt, s.offer, p_at); end if;
    due := billing.upgrade_due(s, m, pr.amount_minor + ex * pr.extra_place_minor, iv, p_at);
    return jsonb_build_object('kind', 'upgrade', 'plan', p_plan, 'plan_name', pl.name, 'places', pl.places,
      'interval', coalesce(nxt, iv), 'starts_now', iv <> s.interval,
      'due_minor', case when due < m.min_charge_minor then 0 else due end,
      'next_amount_minor', coalesce(npr.amount_minor + ex * npr.extra_place_minor, pr.amount_minor + ex * pr.extra_place_minor),
      'next_at', case when iv <> s.interval
                      then billing.add_period(p_at, iv, extract(day from p_at at time zone m.default_time_zone)::int, m.default_time_zone)
                      else s.period_end end,
      'currency', s.currency, 'offer', pr.offer);
  end if;
  pr := billing.price_keeping_offer(p_plan, a.market, coalesce(p_interval, s.interval), s.offer, p_at);
  return jsonb_build_object('kind', case when pl.places < cur_places then 'downgrade' else 'interval' end,
    'plan', p_plan, 'plan_name', pl.name, 'places', pl.places, 'interval', pr.interval, 'due_minor', 0,
    'next_amount_minor', pr.amount_minor, 'next_at', s.period_end, 'currency', s.currency, 'offer', pr.offer,
    'drop', greatest(st.chosen - pl.places - billing.grant_places(p_account, p_at), 0));
end $function$;

CREATE OR REPLACE FUNCTION billing.cancel(p_account uuid, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare st billing.status; s billing.subscriptions; gone billing.subscriptions;
begin
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  -- a plan booked for the free plan's end: gone, nothing was charged
  -- (or its day has come and nothing was tried yet: the same)
  select * into gone from billing.subscriptions sb
   where sb.account = p_account and sb.status = 'active' and sb.started_at = sb.period_end
     and (sb.started_at > p_at or not exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                                               where i.subscription = sb.id));
  if st.state = 'active' and gone.id is not null then
    update billing.invoices set status = 'void' where subscription = gone.id and kind = 'renewal' and status = 'open';
    delete from billing.subscriptions where id = gone.id;
    update billing.seats set drop_at_period_end = false where account = p_account and closed_at is null;
    perform billing.bump(p_account);
    perform billing.log_event(p_account, p_at, p_actor, 'booking_cancelled',
                              jsonb_build_object('plan', gone.plan, 'interval', gone.interval, 'from', gone.started_at), null);
    return billing.account_state(p_account, p_at);
  end if;
  if st.state <> 'active' or st.sub is null then raise exception 'no running plan to cancel' using errcode = '22023'; end if;
  update billing.subscriptions set cancel_at_period_end = true, version = version + 1
   where id = st.sub and not cancel_at_period_end returning * into s;
  if found then
    perform billing.bump(p_account);
    perform billing.log_event(p_account, p_at, p_actor, 'cancel', null, jsonb_build_object('ends', s.period_end));
  end if;
  return billing.account_state(p_account, p_at);
end $function$;

CREATE OR REPLACE FUNCTION billing.set_chosen_plants(p_account uuid, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  want bigint[];
  had bigint[];
  bad bigint;
  next_places int;
  counted boolean;
begin
  a := billing.lock_account(p_account);
  select * into m from billing.markets where code = a.market;
  want := array(select distinct x from unnest(coalesce(p_plants, '{}')) x order by 1);
  had := array(select plant from billing.seats where account = p_account and closed_at is null order by 1);
  perform billing.lock_plants(want || had);
  st := billing.account_status(p_account, p_at);

  if st.state not in ('none', 'trialing', 'active') then
    raise exception 'plants cannot be chosen while the account is %', st.state using errcode = '22023';
  end if;
  -- a plant already chosen may stay chosen with no route (a share removed: kept, not read)
  select x into bad from unnest(want) x where not billing.has_route(p_account, x, false) and x <> all (had) limit 1;
  if found then
    raise exception 'plant % is not on this account''s logins', bad using errcode = '22023';
  end if;

  -- 0277: a plant switched back while its old history is still being deleted
  select x into bad from unnest(want) x where x <> all (had) and private.history_deleting(x) limit 1;
  if found then
    raise exception 'history of plant % is still being deleted', bad using errcode = '22023';
  end if;

  if st.state in ('none', 'trialing') then
    if cardinality(want) = 0 and st.state = 'none' then
      raise exception 'choose at least one plant to start the free week' using errcode = '22023';
    end if;
    select x into bad from unnest(want) x join billing.plant_facts p on p.plant = x
     where p.trial_used_at is not null and p.trial_used_by is distinct from p_account limit 1;
    if found then
      raise exception 'plant % already had its free week', bad using errcode = '22023';
    end if;
    if cardinality(want) > m.trial_places then
      raise exception 'the free week reads up to % plants', m.trial_places using errcode = '22023';
    end if;
    if st.state = 'none' then
      update billing.accounts set trial_started_at = p_at, trial_ends_at = p_at + make_interval(days => m.trial_days)
       where id = p_account;
    end if;
  elsif cardinality(want) > st.places then
    raise exception 'your plan has % places', st.places using errcode = '22023';
  else
    -- a booked downgrade: the plants not marked to drop must fit the next plan
    select coalesce(np.places, cp.places) + coalesce(sub.next_extra_places, sub.extra_places)
           + (st.places - cp.places - sub.extra_places)
      into next_places
      from billing.subscriptions sub
      join billing.plans cp on cp.code = sub.plan
      left join billing.prices pr on pr.id = sub.next_price
      left join billing.plans np on np.code = pr.plan
     where sub.id = st.sub and (sub.next_price is not null or sub.next_extra_places is not null);
    -- or a plan booked for the free plan's end
    if st.sub is null then
      next_places := (select pl.places from billing.plans pl where pl.code = (billing.booked_sub(p_account, p_at)).plan);
    end if;
    if next_places is not null and
       (select count(*) from unnest(want) x
         where not exists (select 1 from billing.seats se where se.account = p_account and se.plant = x
                              and se.closed_at is null and se.drop_at_period_end)) > next_places then
      raise exception 'your next plan has % places: pick the plants to drop first', next_places using errcode = '22023';
    end if;
  end if;

  -- the first choice after a login or a claim is linked is not a switch: its fetch never
  -- counts toward the slower history speed (0246 request_history)
  counted := exists (select 1 from billing.account_events e
                      where e.account = p_account and e.kind = 'set_chosen_plants'
                        and e.at > coalesce((select max(x.at) from billing.account_events x
                                              where x.account = p_account and x.kind in ('link_login', 'claim_plant')),
                                            '-infinity'));
  perform billing.write_seats(p_account, want, p_at, 'switched', counted);
  update billing.accounts set version = version + 1 where id = p_account;
  perform billing.log_event(p_account, p_at, p_actor, 'set_chosen_plants',
                            jsonb_build_object('state', st.state, 'plants', to_jsonb(had)),
                            jsonb_build_object('plants', to_jsonb(want)));
  return billing.account_state(p_account, p_at);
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
     and not (st.state = 'active' and st.sub is null)            -- a free plan: nothing to cancel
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
  bk billing.subscriptions;
begin
  pm := billing.active_method(p_account);
  select mk.default_time_zone into tz from billing.markets mk join billing.accounts a on a.market = mk.code where a.id = p_account;
  owed := (select coalesce(sum(amount_minor), 0) from billing.invoices where account = p_account and kind = 'owed' and status = 'open');
  dispute := exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                      where i.account = p_account and pa.dispute_open);
  -- a row the clock has ended (the job not run yet) is no running plan
  if p_state in ('active', 'past_due') then s := billing.live_sub(p_account); end if;
  -- booked for the free plan's end: not running yet
  bk := billing.booked_sub(p_account, p_at);
  if s.id = bk.id then s := null; end if;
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
    'card_expires_first', coalesce(pm.id is not null and (bk.id is not null or not s.cancel_at_period_end)
                          and (make_date(pm.exp_year::int, pm.exp_month::int, 1) + interval '1 month')::timestamp
                              at time zone tz <= coalesce(bk.started_at, s.period_end), false),
    'booked', case when bk.id is not null then jsonb_build_object('plan', bk.plan, 'plan_name', (select name from billing.plans where code = bk.plan),
                'interval', bk.interval, 'amount_minor', bk.amount_minor, 'from', bk.started_at) end,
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
    'may_delete', (p_state in ('none', 'trialing', 'ended') or (p_state = 'active' and (s.id is null or s.cancel_at_period_end)))
                  and owed = 0 and not dispute and not billing.charge_open(p_account, p_at))
    -- past due with no card to charge: no retry or charge date to promise
    || case when p_state = 'past_due' and pm.id is null
            then jsonb_build_object('next_retry_at', null, 'next_charge_at', null) else '{}'::jsonb end;
end $function$;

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
  free timestamptz;           -- the free plan's end
  cancel_end timestamptz;     -- when a cancel would stop readings: a given plan may go on past the paid one
  prices jsonb;
  plant_list jsonb;
begin
  s := billing.account_state(p_account, p_at);
  if s is null then return null; end if;
  select * into a from billing.accounts where id = p_account;
  select * into m from billing.markets where code = a.market;
  if s->>'state' in ('active', 'past_due') then
    sub := billing.live_sub(p_account);
    if sub.started_at > p_at then sub := null; end if;      -- booked, not running
  end if;
  free := case when s->>'state' = 'active' and s->>'plan' is null then billing.free_until(p_account, p_at) end;
  select * into last_sub from billing.subscriptions where account = p_account and started_at <= p_at
   order by started_at desc limit 1;
  if sub.id is not null then
    next_places := coalesce((select pl.places from billing.prices pr join billing.plans pl on pl.code = pr.plan
                              where pr.id = sub.next_price),
                            (select places from billing.plans where code = sub.plan))
                   + coalesce(sub.next_extra_places, sub.extra_places) + billing.grant_places(p_account, p_at);
    select greatest(sub.period_end, coalesce(max(coalesce(g.ends_at, 'infinity')), '-infinity')) into cancel_end
      from billing.grants g where g.account = p_account and g.starts_at <= sub.period_end;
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
           'logins', coalesce((select jsonb_agg(l.id order by l.linked_at, l.id) from plants.login_info l
                                 join plants.list_info lp on lp.login = l.id
                                where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is null), '[]'::jsonb),
           'gone_logins', coalesce((select jsonb_agg(l.id order by l.linked_at, l.id) from plants.login_info l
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
    'free_until', free,
    -- the free plan's last 14 and last 2 days, with no plan booked after it
    'free_ends_soon', case when s->'booked' <> 'null' then null when free - p_at <= interval '2 days' then 2
                           when free - p_at <= interval '14 days' then 14 end,
    -- a cancelled paid plan with a free one that goes on past it: until when (null inside: no end)
    'free_after', case when cancel_end > sub.period_end then
                    jsonb_build_object('until', case when cancel_end <> 'infinity' then cancel_end end) end,
    'retention_days', m.retention_days,
    'trial_places', m.trial_places,
    -- the free week's last two days; a booked cancel's last three
    'trial_ends_soon', s->>'state' = 'trialing' and (s->>'trial_ends_at')::timestamptz - p_at <= interval '2 days',
    'cancel_soon', (s->>'cancel_at')::timestamptz - p_at <= interval '3 days',
    -- what a cancel (booked now, or already booked) means: this account's deadline, shown when
    -- it is the one that decides for a chosen plant, that is no other account would keep that
    -- plant's history longer on what is booked now. Null: no such plant.
    'if_cancelled_delete_at', case when sub.id is not null and cancel_end <> 'infinity'
                                    and exists (select 1 from jsonb_array_elements(plant_list) p
                                                 where (p->>'chosen')::boolean and not (p->>'purged')::boolean
                                                   and coalesce(billing.kept_by_others_until(p_account, (p->>'plant')::bigint, p_at),
                                                                '-infinity') <= cancel_end + make_interval(days => m.retention_days))
                                   then cancel_end + make_interval(days => m.retention_days) end,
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
                         'starts_now', i.kind = 'upgrade' and i.period_key like '%@%',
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

CREATE OR REPLACE FUNCTION billing.kept_by_others_until(p_account uuid, p_plant bigint, p_at timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare se record; st billing.status; latest timestamptz; ends timestamptz;
begin
  for se in select s.account, s.drop_at_period_end from billing.seats s
             where s.plant = p_plant and s.account <> p_account and s.closed_at is null loop
    st := billing.account_status(se.account, p_at);
    ends := case when st.state = 'active' and st.sub is null then
                   case when (billing.booked_sub(se.account, p_at)).id is not null then 'infinity'::timestamptz else
                   -- grants only: the latest end (none: no end)
                   (select case when bool_or(g.ends_at is null) then 'infinity'::timestamptz else max(g.ends_at) end
                      from billing.grants g where g.account = se.account and g.starts_at <= p_at
                       and (g.ends_at is null or g.ends_at > p_at)) end
                 when st.state = 'past_due' or (st.state = 'active' and st.cancel_at is null) then 'infinity'
                 -- a given plan may go on past the paid one (SOLAR-767)
                 when st.state = 'active' then (select greatest(st.cancel_at, max(coalesce(g.ends_at, 'infinity'))) from billing.grants g
                                                  where g.account = se.account and g.starts_at <= st.cancel_at)
                 when st.state = 'trialing' then st.trial_ends_at
                 when st.state = 'ended' then st.access_ended_at end;
    if se.drop_at_period_end and st.state in ('active', 'past_due') and st.sub is not null then
      ends := st.period_end;                     -- dropped then, no retention
    elsif se.drop_at_period_end and st.state = 'active' and (billing.booked_sub(se.account, p_at)).id is not null then
      ends := (billing.booked_sub(se.account, p_at)).started_at;   -- dropped when the booked plan is paid
    elsif ends is not null and ends <> 'infinity' then
      ends := ends + make_interval(days => st.retention_days);
    end if;
    latest := greatest(latest, ends);
  end loop;
  return latest;
end $function$;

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
  notice text;
  again bigint;
  free timestamptz;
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
      -- the free plan's end (a grant ended last)
      if p_at < st.access_ended_at + interval '2 days'
         and exists (select 1 from billing.grants g where g.account = a.id and g.ends_at = st.access_ended_at) then
        perform billing.outbox_put(a.id, 'free_ended', null, extract(epoch from st.access_ended_at)::bigint::text,
          'free_ended:' || a.id || ':' || extract(epoch from st.access_ended_at)::bigint, p_at, p_at + interval '2 days', p_at);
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
    elsif st.state = 'active' and st.sub is null then
      -- the free plan's last 14 and last 2 days, unless a plan is booked after it. One given with less
      -- left than that gets only what still fits.
      free := billing.free_until(a.id, p_at);
      if free is not null and (billing.booked_sub(a.id, p_at)).id is null then
        foreach d in array array[14, 2] loop
          if p_at >= free - make_interval(days => d) and p_at < free - make_interval(days => d) + interval '2 days'
             and (select min(g.starts_at) from billing.grants g where g.account = a.id and g.ends_at = free) <= free - make_interval(days => d) then
            perform billing.outbox_put(a.id, 'free_ends_soon', null, extract(epoch from free)::bigint::text,
              'free_ends_soon:' || d || ':' || a.id || ':' || extract(epoch from free)::bigint, p_at, free, p_at);
          end if;
        end loop;
      end if;
    elsif st.state = 'active' and st.sub is not null and st.cancel_at is null then
      -- 60 days: terms.html promises it (SOLAR-755)
      if st.interval = 'year' and st.period_end - p_at <= interval '60 days' and st.period_end > p_at then
        notice := 'renewal_soon:' || st.sub || ':' || extract(epoch from st.period_end)::bigint;
        -- dropped unsent while the plan was not renewing (cancelled, unpaid), and it renews again:
        -- a row of its own
        select q.id into again from public.email_queue q join msg.outbox o on o.event_id = q.id and o.channel = 'email'
         where q.user_id = (select x.user_id from billing.accounts x where x.id = a.id)
           and (q.key = notice or starts_with(q.key, notice || ':'))
           and o.status = 'dropped' and o.drop_reason = 'not renewing'
           and o.batch_key is null                  -- never handed to the mail service
         order by q.id desc limit 1;
        perform billing.outbox_put(a.id, 'renewal_soon', null, st.sub::text,
          notice || coalesce(':' || again, ''), p_at, st.period_end, p_at);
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
    when 'free_ends_soon' then
      if st.state <> 'active' or st.sub is not null or (billing.booked_sub(o.account, p_at)).id is not null
         or extract(epoch from billing.free_until(o.account, p_at))::bigint::text is distinct from o.ref then return 'not ending then'; end if;
    when 'free_ended' then
      if st.state <> 'ended' or extract(epoch from st.access_ended_at)::bigint::text is distinct from o.ref then return 'running again'; end if;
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

CREATE OR REPLACE FUNCTION billing.given_plan(p_account uuid, p_action text, p_ends timestamp with time zone DEFAULT NULL::timestamp with time zone, p_places integer DEFAULT 5, p_reason text DEFAULT 'launch tester'::text, p_dry boolean DEFAULT true, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'support'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  st billing.status;
  g billing.grants;
  had bigint[];
  acct jsonb;
begin
  p_dry := coalesce(p_dry, true);
  -- a dry run takes no lock and writes nothing: it runs read only
  if p_dry then
    select * into a from billing.accounts where id = p_account;
    if not found then raise exception 'no such account' using errcode = 'P0002'; end if;
  else
    a := billing.lock_account(p_account);
  end if;
  -- the two households these never touch: by plant, login or user
  if exists (select 1 from plants.plant_info p
              where (p.id in (538820, 495944) or p.vendor_id in ('538820', '495944'))
                and (p.id in (select billing.linked_plants(p_account))
                     or exists (select 1 from plants.list_info lp join plants.login_info l on l.id = lp.login
                                 where l.account = p_account and lp.plant = p.id)                    -- gone from the login too
                     or exists (select 1 from billing.seats se where se.account = p_account and se.plant = p.id and se.closed_at is null)))
     or exists (select 1 from plants.login_info l where l.account = p_account and left(l.id::text, 8) in ('d0adadfe', 'ac230374', '8b2d208c'))
     or left(a.user_id::text, 8) in ('d0adadfe', 'ac230374', '8b2d208c')
     or left(a.id::text, 8) in ('d0adadfe', 'ac230374', '8b2d208c') then
    raise exception 'a protected account is never changed' using errcode = '22023';
  end if;
  if p_action is null or p_action not in ('give', 'extend', 'end') then
    raise exception 'give, extend or end' using errcode = '22023';
  end if;
  if p_action = 'end' and p_ends is not null then raise exception 'end is now: no date' using errcode = '22023'; end if;
  if p_action <> 'end' then
    if p_ends is null or not isfinite(p_ends) or p_ends <= p_at then raise exception 'the end date must be ahead' using errcode = '22023'; end if;
    if p_ends > p_at + interval '13 months' then raise exception 'at most 13 months ahead' using errcode = '22023'; end if;
  end if;
  st := billing.account_status(p_account, p_at);
  had := array(select plant from billing.seats where account = p_account and closed_at is null order by 1);
  -- the version moves, so a payment that lands later would be sent back: every try is answered first
  -- (a card page left long ago too), and a bill not tried yet is void below
  if exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
              where i.account = p_account and pa.status in ('created', 'pending', 'unknown')) then
    raise exception 'a payment is in progress' using errcode = '22023';
  end if;
  -- one at a time: running now or still to start
  if (select count(*) from billing.grants where account = p_account and (ends_at is null or ends_at > p_at)) > 1 then
    raise exception 'more than one given plan: not by this command' using errcode = '22023';
  end if;
  select * into g from billing.grants where account = p_account and (ends_at is null or ends_at > p_at);

  if p_action = 'give' then
    if g.id is not null then raise exception 'a given plan is already running' using errcode = '22023'; end if;
    -- it would not stop the charges
    if st.sub is not null then raise exception 'a paid plan is running' using errcode = '22023'; end if;
    if p_places is null or p_places not in (select places from billing.plans) then
      raise exception 'places are those of a plan' using errcode = '22023';
    end if;
    if cardinality(had) > p_places then raise exception '% plants are chosen', cardinality(had) using errcode = '22023'; end if;
    if coalesce(btrim(p_reason), '') = '' then raise exception 'say why' using errcode = '22023'; end if;
    if not p_dry then
      perform billing.lock_plants(had);
      insert into billing.grants (account, places, reason, starts_at, ends_at)
      values (p_account, p_places, btrim(p_reason), p_at, p_ends) returning * into g;
      -- as a restart does (apply_purchase): the plants chosen before go on, with the days missed
      perform billing.write_seats(p_account, had, p_at);
      if st.state = 'ended' then perform billing.request_history(p_account, had, p_at, false, 'restart'); end if;
    end if;
  else
    if g.id is null or g.starts_at >= p_at then raise exception 'no given plan is running' using errcode = '22023'; end if;
    if p_action = 'extend' and (g.ends_at is null or p_ends <= g.ends_at) then
      raise exception 'it already runs until then' using errcode = '22023';
    end if;
    -- a payer over the places left: nothing would be read on the plan they pay for
    if p_action = 'end' and st.sub is not null and st.chosen > st.places - g.places then
      raise exception 'the paid plan has % places and % plants are chosen', st.places - g.places, st.chosen using errcode = '22023';
    end if;
    if p_action = 'end' and (billing.booked_sub(p_account, p_at)).id is not null then
      raise exception 'a plan is booked for its end' using errcode = '22023';
    end if;
    -- a plan booked for its end starts at the new one
    if not p_dry and p_action = 'extend' then
      update billing.subscriptions s set started_at = p_ends, period_end = p_ends, version = version + 1,
             billing_day = extract(day from p_ends at time zone (select default_time_zone from billing.markets where code = a.market))
       where s.id = (billing.booked_sub(p_account, p_at)).id;
    end if;
    if not p_dry then
      update billing.grants set ends_at = case when p_action = 'end' then p_at else p_ends end where id = g.id;
    end if;
  end if;

  acct := jsonb_build_object('state', st.state, 'plan', st.plan, 'places', st.places, 'chosen', st.chosen, 'linked', st.linked,
                             'trial_ends_at', st.trial_ends_at, 'access_ended_at', st.access_ended_at);
  if p_dry then
    return jsonb_build_object('action', p_action, 'dry', true, 'account', acct,
      'given', case when g.id is not null then jsonb_build_object('places', g.places, 'starts', g.starts_at, 'ends', g.ends_at) end,
      'would', jsonb_build_object('places', case when p_action = 'give' then p_places else g.places end,
                                  'ends', case when p_action = 'end' then p_at else p_ends end));
  end if;
  update billing.invoices set status = 'void' where account = p_account and status = 'open' and kind in ('purchase', 'upgrade');
  perform billing.bump(p_account);
  perform billing.log_event(p_account, p_at, p_actor, 'given_plan_' || p_action,
    acct || jsonb_build_object('ends', case when p_action <> 'give' then g.ends_at end),
    jsonb_build_object('grant', g.id, 'places', g.places, 'ends', case when p_action = 'end' then p_at else p_ends end), btrim(p_reason));
  st := billing.account_status(p_account, p_at);
  return jsonb_build_object('action', p_action, 'dry', false, 'grant', g.id,
    'ends', case when p_action = 'end' then p_at else p_ends end,
    'account', jsonb_build_object('state', st.state, 'places', st.places, 'chosen', st.chosen, 'must_choose', st.must_choose));
end $function$;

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
  -- tries whose lease ran out: the card service is asked before anything new is charged
  select coalesce(jsonb_agg(reference order by verify_unanswered_at nulls first, created_at), '[]') into verify from (
    select reference, created_at, verify_unanswered_at from billing.payment_attempts
     where status in ('created', 'pending', 'unknown') and claimed_until <= p_at
     -- tries the card service did not answer last time go to the back, so they cannot starve the rest
     order by verify_unanswered_at nulls first, created_at limit 200) v;
  for r in select id from billing.subscriptions where status in ('active', 'past_due')
              and started_at <= p_at order by account loop      -- not one booked for a free plan's end
    exit when jsonb_array_length(charges) >= 300;
    one := billing.run_one(r.id, p_at);
    continue when one is null;
    steps := jsonb_set(steps, array[one->>'step'], to_jsonb(coalesce((steps->>(one->>'step'))::int, 0) + 1));
    if one ? 'charge' then charges := charges || jsonb_build_array(one->'charge'); end if;
  end loop;
  -- refunds still to send: only named here, each claimed just before it is sent (claim_refund)
  select coalesce(jsonb_agg(jsonb_build_object('refund', id, 'reference', reference, 'amount_minor', amount_minor)), '[]') into refunds from (
    select r2.id, r2.reference, r2.amount_minor from billing.refunds r2
     where (r2.status in ('due', 'failed', 'sending') or (r2.status = 'pending' and r2.bank_back <> '{}')) and billing.refund_sendable(r2, p_at)
     order by r2.next_try_at nulls first, r2.created_at limit 200) x;
  return jsonb_build_object('verify', verify, 'charges', charges, 'refunds', refunds, 'steps', steps);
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
  if not found then return null; end if;         -- a booking cancelled meanwhile
  perform billing.lock_account(s.account);
  select * into s from billing.subscriptions where id = p_sub for update;
  if not found or s.status not in ('active', 'past_due') or s.started_at > p_at then return null; end if;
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
    when 'cancel'           then billing.cancel(acc)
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

CREATE OR REPLACE FUNCTION billing.price_shown(p_account uuid, p_plan text, p_interval text, p_at timestamp with time zone)
 RETURNS billing.prices
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  s billing.subscriptions;
  pr billing.prices;
  off text;
begin
  select * into a from billing.accounts where id = p_account;
  if (billing.account_status(p_account, p_at)).sub is not null then
    s := billing.live_sub(p_account);
    return billing.price_keeping_offer(p_plan, a.market, p_interval, s.offer, p_at);
  end if;
  -- booked for the free plan's end: picked again, it keeps its offer
  s := billing.booked_sub(p_account, p_at);
  if s.id is not null then return billing.price_keeping_offer(p_plan, a.market, p_interval, s.offer, p_at); end if;
  off := billing.offer_for(p_account, p_at);
  if off is not null then pr := billing.price_for(p_plan, a.market, p_interval, off, p_at); end if;
  if pr.id is null then pr := billing.price_for(p_plan, a.market, p_interval, null, p_at); end if;
  return pr;
end $function$;

CREATE OR REPLACE FUNCTION billing.apply_purchase(p_inv billing.invoices, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  m billing.markets;
  sid uuid;
  day int;
  pe timestamptz;
  had bigint[];
  restart boolean;
  old billing.subscriptions;
  tz text;
begin
  select mk.* into m from billing.markets mk join billing.accounts a on a.market = mk.code where a.id = p_inv.account;
  tz := coalesce((select a.time_zone from billing.accounts a where a.id = p_inv.account), m.default_time_zone);
  restart := (billing.account_status(p_inv.account, p_at)).state = 'ended';
  old := billing.live_sub(p_inv.account);
  if old.id is not null then
    if old.cancel_at_period_end and old.period_end <= p_at then
      perform billing.end_sub(old.id, old.period_end, 'cancelled', p_at, 'paystack', false);
    else
      perform billing.end_sub(old.id, coalesce(billing.past_due_cutoff(old.past_due_since, m.retry_days, tz), p_at),
                              'unpaid', p_at, 'paystack', false);
    end if;
  end if;
  day := extract(day from p_at at time zone m.default_time_zone)::int;
  pe := billing.add_period(p_at, p_inv.interval, day, m.default_time_zone);
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor,
                                     extra_places, offer, status, started_at, billing_day, period_start, period_end)
  values (p_inv.account, p_inv.price, p_inv.plan, p_inv.currency, p_inv.interval, p_inv.plan_amount_minor,
          p_inv.extra_place_minor, p_inv.extra_places, p_inv.offer, 'active', p_at, day, p_at, pe)
  returning id into sid;
  update billing.invoices set subscription = sid, period_start = p_at, period_end = pe where id = p_inv.id;
  -- paying in the free week ends the week and starts billing that day
  update billing.accounts set trial_ends_at = least(trial_ends_at, p_at)
   where id = p_inv.account and trial_started_at is not null;
  had := array(select plant from billing.seats where account = p_inv.account and closed_at is null);
  perform billing.lock_plants(p_inv.plants || had);
  perform billing.write_seats(p_inv.account, p_inv.plants, p_at);
  -- a drop booked on a plan that ended unpaid or cancelled is not the new plan's
  update billing.seats set drop_at_period_end = false where account = p_inv.account and closed_at is null and drop_at_period_end;
  if restart then
    perform billing.request_history(p_inv.account, array(select x from unnest(p_inv.plants) x where x = any (had)), p_at, false, 'restart');
  end if;
end $function$;

-- a free plan's end, whole months from p_from: the next midnight of the owner's clock, so the day shown
-- is the day a plan booked after it is charged (the job runs in the morning). For the script and sign-up.
CREATE OR REPLACE FUNCTION billing.given_end(p_account uuid, p_months integer, p_from timestamp with time zone DEFAULT now())
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select ceil_day at time zone tz from (
    select tz, case when l = date_trunc('day', l) then l else date_trunc('day', l) + interval '1 day' end as ceil_day
      from (select coalesce(a.time_zone, m.default_time_zone) as tz,
                   (p_from at time zone coalesce(a.time_zone, m.default_time_zone)) + make_interval(months => p_months) as l
              from billing.accounts a join billing.markets m on m.code = a.market where a.id = p_account) x) y
$function$;


revoke all on function billing.free_until(uuid, timestamptz), billing.booked_sub(uuid, timestamptz), billing.given_end(uuid, int, timestamptz),
  billing.start_checkout(uuid, text, text, int, bigint[], timestamptz, text, int, boolean),
  billing.book_plan(uuid, text, text, bigint[], timestamptz, text, int, billing.invoices) from public, anon, authenticated;
grant execute on function billing.given_end(uuid, int, timestamptz) to service_role;

commit;
