-- SOLAR-765: every refund request takes one claim (billing.claim_refund) just before it goes: the one
-- sent at once with a payment took none, so it and the daily job could both send. The daily job now
-- only names the refunds; the billing function claims each. A refund tried before is looked up at
-- Paystack first (refund_checked): it sends what is not on its way back, or nothing. An answer
-- "already exists" no longer counts as sent unless Paystack's list says so.
-- A part refund made by hand is never taken for ours, which would have left the rest unsent.

begin;

-- Paystack's ids of this refund's tries that failed: a late notice of one is not a new refund by hand
alter table billing.refunds add column failed_ids text[] not null default '{}';

CREATE OR REPLACE FUNCTION billing.refund_sendable(r billing.refunds, p_at timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- no request of it may still be on its way (the claim), and it is owed, failed or was left half sent
  select r.reason <> 'manual' and (r.claimed_until is null or r.claimed_until <= p_at)
     and (r.status = 'sending' or (r.status in ('due', 'failed') and (r.next_try_at is null or r.next_try_at <= p_at)))
$function$;

CREATE OR REPLACE FUNCTION billing.claim_refund(p_refund uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare r billing.refunds; ask boolean;
begin
  -- The one claim every refund request takes just before it goes (SOLAR-765): at once or from the
  -- daily job. Null: another request holds it, or nothing is left to send. The row is locked first
  -- and judged after, so of two at once the second sees the first's claim.
  select * into r from billing.refunds where id = p_refund for update;
  if not found or not billing.refund_sendable(r, p_at) then return null; end if;
  -- tried before, or some of it went back by hand: the card service is asked what it holds first
  ask := r.status <> 'due' or r.tries > 0
      or exists (select 1 from billing.refunds x where x.reference = r.reference and x.reason = 'manual');
  update billing.refunds set status = 'sending', claimed_until = p_at + interval '10 minutes', tries = tries + 1, updated_at = p_at
   where id = r.id returning * into r;
  return jsonb_build_object('refund', r.id, 'reference', r.reference, 'amount_minor', r.amount_minor, 'try', r.tries, 'ask', ask);
end $function$;

CREATE OR REPLACE FUNCTION billing.refund_checked(p_refund uuid, p_try integer, p_paid bigint, p_listed jsonb, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  r billing.refunds;
  back bigint;
  stuck boolean;
  done boolean;
  mine record;
begin
  -- What the card service holds for the payment (paid: the sum; listed: its refunds, {id, amount, status}).
  -- Ours is always the whole payment or the rest, so what is not on its way back is what to send:
  -- {send}. None left: ours went (or it all went by hand); recorded, {} back, nothing is sent.
  select * into r from billing.refunds where id = p_refund for update;
  if not found or r.status <> 'sending' or r.tries <> p_try then return '{}'; end if;
  -- only a failed refund's money stays here; needs-attention still goes out once its details are in
  select coalesce(sum(x.amount), 0), coalesce(bool_or(x.status = 'needs-attention'), false),
         coalesce(bool_and(x.status = 'processed'), true) into back, stuck, done from jsonb_to_recordset(p_listed) x(amount bigint, status text) where x.status <> 'failed';
  if back < p_paid then
    update billing.refunds set amount_minor = p_paid - back, provider_refund_id = null,
                               failed_ids = array(select x.id from jsonb_to_recordset(p_listed) x(id text, status text) where x.status = 'failed'
                                 and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id))
     where id = r.id;
    return jsonb_build_object('send', p_paid - back);
  end if;
  select x.* into mine from jsonb_to_recordset(p_listed) x(id text, amount bigint, status text)
   where x.status <> 'failed'
     and not exists (select 1 from billing.refunds o where o.provider_refund_id = x.id and o.id <> r.id)
   order by (x.id = r.provider_refund_id) desc nulls last, x.id::bigint desc limit 1;
  update billing.refunds
     -- any part of it that needs attention keeps it open (alerted); all by hand but not all there yet: asked again
     set status = case when stuck then 'failed' when mine.id is null and not done then 'due'
                       when mine.id is null or mine.status = 'processed' then 'processed' else 'pending' end,
         last_error = case when stuck then 'needs attention at the card service' when mine.id is null then 'refunded by hand' end,
         provider_refund_id = coalesce(mine.id, provider_refund_id), amount_minor = coalesce(mine.amount, amount_minor),
         claimed_until = null, next_try_at = case when stuck or (mine.id is null and not done) then p_at + interval '1 hour' end, updated_at = p_at
   where id = r.id;
  return '{}';
end $function$;

drop function billing.record_refund(uuid, text, text, timestamptz);
CREATE OR REPLACE FUNCTION billing.record_refund(p_refund uuid, p_error text, p_provider_id text, p_at timestamp with time zone DEFAULT now(), p_try integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare r billing.refunds;
begin
  -- p_try: the claim's own try, so an answer that comes after another claim changes nothing.
  -- Refused or no answer: failed, and the card service is asked before it is sent again (claim_refund). The
  -- claim then runs out on its own, so nothing is sent while the lost request may still be on its way.
  -- A notice that it failed can come before the answer is recorded: that stands, and is looked up.
  select * into r from billing.refunds where id = p_refund for update;
  update billing.refunds
     set status = case when p_error is null and (p_try is null or status <> 'failed') then 'pending' else 'failed' end,
         last_error = case when p_error is null and p_try is not null and status = 'failed' then last_error else p_error end,
         provider_refund_id = case when exists (select 1 from billing.refunds x where x.provider_refund_id = p_provider_id and x.id <> p_refund)
                                   then provider_refund_id else coalesce(p_provider_id, provider_refund_id) end,
         claimed_until = case when p_error is null then null else claimed_until end,
         next_try_at = case when p_error is not null then p_at + interval '1 hour'
                            when p_try is not null and status = 'failed' then next_try_at end,
         updated_at = p_at
   where id = p_refund and status in ('due', 'sending', 'failed') and (p_try is null or tries = p_try)
  returning * into r;
  return to_jsonb(r);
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
  for r in select id from billing.subscriptions where status in ('active', 'past_due') order by account loop
    exit when jsonb_array_length(charges) >= 300;
    one := billing.run_one(r.id, p_at);
    continue when one is null;
    steps := jsonb_set(steps, array[one->>'step'], to_jsonb(coalesce((steps->>(one->>'step'))::int, 0) + 1));
    if one ? 'charge' then charges := charges || jsonb_build_array(one->'charge'); end if;
  end loop;
  -- refunds still to send: only named here, each claimed just before it is sent (claim_refund)
  select coalesce(jsonb_agg(jsonb_build_object('refund', id, 'reference', reference, 'amount_minor', amount_minor)), '[]') into refunds from (
    select r2.id, r2.reference, r2.amount_minor from billing.refunds r2
     where r2.status in ('due', 'failed', 'sending') and billing.refund_sendable(r2, p_at)
     order by r2.next_try_at nulls first, r2.created_at limit 200) x;
  return jsonb_build_object('verify', verify, 'charges', charges, 'refunds', refunds, 'steps', steps);
end $function$;

CREATE OR REPLACE FUNCTION billing.record_refund_event(p_reference text, p_status text, p_provider_id text, p_amount integer, p_reason text, p_at timestamp with time zone DEFAULT now(), p_provider_ref text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st text := case lower(p_status) when 'processed' then 'processed' when 'failed' then 'failed'
                                  when 'needs-attention' then 'failed' else 'pending' end;
  r billing.refunds;
  att billing.payment_attempts;
  acc uuid;
begin
  -- a late notice of a try that failed and was sent again
  select * into r from billing.refunds where p_provider_id = any(failed_ids);
  if found then return to_jsonb(r); end if;
  -- events arrive out of order: processed is final, and a late pending does not undo failed
  update billing.refunds
     set status = case when status = 'processed' or (st = 'pending' and status in ('failed', 'sending')) then status else st end,
         provider_refund_id = coalesce(provider_refund_id, p_provider_id, p_provider_ref),
         amount_minor = coalesce(amount_minor, p_amount),
         last_error = case when st = 'failed' and status <> 'processed' then p_reason else last_error end,
         next_try_at = case when status = 'processed' then null
                            -- 10 minutes: the check that mails it runs every 5 (SOLAR-759)
                            when st = 'failed' and reason <> 'manual' then p_at + interval '10 minutes'
                            when st = 'pending' and status in ('failed', 'sending') then next_try_at else null end,
         updated_at = p_at
   where (p_provider_id is not null and provider_refund_id = p_provider_id)
      or (p_provider_id is null and p_provider_ref is not null and provider_refund_id = p_provider_ref)
      or (reference = p_reference and reason <> 'manual' and (provider_refund_id is null or p_provider_id is null)
          and not exists (select 1 from billing.refunds x where x.provider_refund_id = coalesce(p_provider_id, p_provider_ref))
          -- a part refund made by hand is not ours: ours is the whole payment, or the rest
          and (p_amount is null
               or case when reason in ('wrong_amount', 'unknown_account') then status in ('sending', 'pending')
                       else p_amount = coalesce(amount_minor, (select pa.amount_minor from billing.payment_attempts pa where pa.id = refunds.attempt), p_amount) end))
  returning * into r;
  if found then return to_jsonb(r); end if;
  select * into att from billing.payment_attempts where reference = p_reference;
  select i.account into acc from billing.invoices i where i.id = att.invoice;
  insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, last_error,
                               provider_refund_id, created_at, updated_at)
  values (att.id, p_reference, acc, p_amount, att.currency, 'manual', st, case when st = 'failed' then p_reason end,
          coalesce(p_provider_id, p_provider_ref), p_at, p_at)
  returning * into r;
  return to_jsonb(r);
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
    when 'claim_refund'     then billing.claim_refund((p_args->>'refund')::uuid)
    when 'refund_checked'   then billing.refund_checked((p_args->>'refund')::uuid, (p_args->>'try')::int, (p_args->>'paid')::bigint, p_args->'listed')
    when 'record_refund'    then billing.record_refund((p_args->>'refund')::uuid, p_args->>'error', p_args->>'provider_id', now(), (p_args->>'try')::int)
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
  -- (another sum was taken than asked: left whole, the claim asks the card service what is left)
  if rid is not null and p_reason <> 'wrong_amount' and left_minor < p_att.amount_minor then
    if left_minor > 0 then
      update billing.refunds set amount_minor = left_minor where id = rid and status = 'due';
    -- not all of it there yet: left due, the claim asks the card service
    elsif not exists (select 1 from billing.refunds rf where rf.attempt = p_att.id and rf.reason = 'manual' and rf.status = 'pending') then
      update billing.refunds set status = 'processed', last_error = 'refunded by hand', updated_at = p_at
       where id = rid and status = 'due';
      rid := null;
    end if;
  end if;
  return rid;
end $function$;

revoke all on function billing.refund_sendable(billing.refunds, timestamptz), billing.claim_refund(uuid, timestamptz),
  billing.refund_checked(uuid, integer, bigint, jsonb, timestamptz),
  billing.record_refund(uuid, text, text, timestamptz, integer) from public, anon, authenticated;

-- sent before this without counting a try: asked about before they go again
update billing.refunds set tries = 1 where status in ('due', 'failed', 'sending') and reason <> 'manual' and tries = 0;

commit;
