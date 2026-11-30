CREATE OR REPLACE FUNCTION billing.charge_open(p_account uuid, p_at timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- a try that may still take money: a saved-card charge not answered yet, or a card page inside
  -- its hour or one the provider called under way (a page left long ago that pays after all is refunded)
  select exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                  where i.account = p_account and pa.status in ('created', 'pending', 'unknown')
                    and (pa.channel <> 'card_page' or pa.claimed_until > p_at or pa.verified_processing))
$function$;
