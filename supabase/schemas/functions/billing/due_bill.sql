CREATE OR REPLACE FUNCTION billing.due_bill(p_account uuid, p_sub uuid)
 RETURNS billing.invoices
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- the bill to pay first: money taken back (oldest first, plan or not), then the plan's renewal
  select * from billing.invoices
   where status = 'open' and ((account = p_account and kind = 'owed') or (subscription = p_sub and kind = 'renewal'))
   order by kind = 'owed' desc, case when kind = 'owed' then created_at end, created_at desc, id
   limit 1
$function$;
