CREATE OR REPLACE FUNCTION billing.refund_held(r billing.refunds)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- The bank may take this payment's money back, or took it and the owner is billed for it: a refund
  -- now would pay twice (SOLAR-766). By this payment only. A card check's is never held.
  select r.reason not in ('manual', 'card_check')
     and (r.dispute_open
          or exists (select 1 from billing.payment_attempts pa where pa.id = r.attempt and pa.dispute_open)
          or exists (select 1 from billing.invoices i where i.kind = 'owed' and i.status = 'open'
                        and i.period_key like 'owed:' || r.attempt || ':%'))
$function$;
