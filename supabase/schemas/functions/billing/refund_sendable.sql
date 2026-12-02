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
