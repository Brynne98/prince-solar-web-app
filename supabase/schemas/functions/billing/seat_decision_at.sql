CREATE OR REPLACE FUNCTION billing.seat_decision_at(p_account uuid, p_at timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE sql
 VOLATILE
 SET search_path TO ''
AS $function$
  -- After acquiring account and plant locks, advance the transaction clock only if
  -- a pending attempt committed while we waited. Preserve explicit simulation times.
  select case when p_at = now() and exists (
    select 1 from billing.invoices i join billing.payment_attempts pa on pa.invoice = i.id
     where i.account = p_account and pa.status in ('created', 'pending', 'unknown')
       and pa.created_at > p_at and pa.created_at <= clock_timestamp()
  ) then clock_timestamp() else p_at end
$function$;
