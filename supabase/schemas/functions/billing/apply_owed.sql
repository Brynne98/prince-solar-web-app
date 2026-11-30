CREATE OR REPLACE FUNCTION billing.apply_owed(p_inv billing.invoices, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
begin
  -- the money taken back is paid again: nothing owed on the bill it came from
  update billing.invoices set amount_owed_minor = 0 where id = substring(p_inv.period_key from 6)::uuid;
  -- the plan runs on unless another bill of it is still unpaid
  update billing.subscriptions s set status = 'active', past_due_since = null, version = s.version + 1
   where s.id = p_inv.subscription and s.status = 'past_due'
     and not exists (select 1 from billing.invoices x where x.subscription = s.id and x.status = 'open'
                        and x.kind in ('renewal', 'owed') and x.id <> p_inv.id);
end $function$;
