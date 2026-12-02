CREATE OR REPLACE FUNCTION billing.refund_unclaimed(p_refund uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare r billing.refunds; att billing.payment_attempts; hand bigint;
begin
  -- For a billing function from before 0335 (the deploy gap, a rollback): it names no 'claims', sends
  -- what it is given and can't look anything up. Claimed here for it, and only when our own record
  -- says the sum: never tried, no dispute, no bank money, whole or the rest after the hand refunds on
  -- record. Anything else is null, so it waits for a function that claims (claim_refund).
  select * into r from billing.refunds where id = p_refund for update skip locked;
  if not found or not billing.refund_sendable(r, clock_timestamp()) then return null; end if;
  select * into att from billing.payment_attempts where id = r.attempt;
  hand := (select coalesce(sum(x.amount_minor), 0) from billing.refunds x where x.reference = r.reference and x.reason = 'manual' and x.status <> 'failed');
  if r.status <> 'due' or r.tries > 0 or r.bank_back <> '{}' or att.dispute_status is not null
     or exists (select 1 from billing.refunds x where x.reference = r.reference and x.reason = 'manual' and x.status <> 'failed' and x.amount_minor is null)
     or not (case when hand = 0 then r.amount_minor is null or att.id is null or r.amount_minor = att.amount_minor
                 else r.reason <> 'wrong_amount' and coalesce(r.amount_minor = att.amount_minor - hand, false) end) then
    return null;
  end if;
  update billing.refunds set status = 'sending', claimed_until = clock_timestamp() + interval '10 minutes', tries = tries + 1, updated_at = now()
   where id = r.id;
  return jsonb_build_object('refund', r.id, 'reference', r.reference, 'amount_minor', r.amount_minor);
end $function$;
