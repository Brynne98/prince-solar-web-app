CREATE OR REPLACE FUNCTION billing.refund_over(r billing.refunds, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  att billing.payment_attempts;
  inv billing.invoices;
  bank bigint := (select coalesce(sum(v::bigint), 0) from jsonb_each_text(r.bank_back) e(k, v));
  over bigint;
begin
  -- The refund went out after all and the bank took money back too: what the owner got over the
  -- payment is owed, once. The caller holds the account's lock.
  if bank = 0 or r.status <> 'processed' or r.attempt is null then return; end if;
  select * into att from billing.payment_attempts where id = r.attempt;
  select * into inv from billing.invoices where id = att.invoice;
  over := least(bank, coalesce(r.amount_minor, att.amount_minor) + bank
                      - coalesce(r.paid_minor, case when r.reason = 'wrong_amount' then r.amount_minor end, att.amount_minor));
  if over > 0 then perform billing.money_back(att, inv, over::int, 'dispute_lost', 'refund:' || r.id, p_at); end if;
end $function$;
