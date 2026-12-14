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
