CREATE OR REPLACE FUNCTION billing.try_open(p_account uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                  where i.account = p_account and pa.status in ('created', 'pending', 'unknown'))
$function$;
