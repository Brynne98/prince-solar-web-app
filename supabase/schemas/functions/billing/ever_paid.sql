CREATE OR REPLACE FUNCTION billing.ever_paid(p_account uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select exists (select 1 from billing.invoices i where i.account = p_account and i.status = 'paid' and i.kind is distinct from 'card_check')
      or exists (select 1 from billing.old_references o where o.account = p_account and o.status = 'paid' and o.kind is distinct from 'card_check')
      or exists (select 1 from billing.subscriptions s where s.account = p_account and s.started_at < s.period_end)
$function$;
