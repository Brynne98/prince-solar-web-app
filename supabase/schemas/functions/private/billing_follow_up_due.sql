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
