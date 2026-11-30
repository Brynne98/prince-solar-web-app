CREATE OR REPLACE FUNCTION billing.money_back(p_att billing.payment_attempts, p_inv billing.invoices, p_amount integer, p_reason text, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s billing.subscriptions;
  st billing.status;
  owed int := coalesce(p_amount, p_att.amount_minor);
begin
  if p_inv.account is null or p_inv.kind = 'card_check' then return jsonb_build_object('action', 'recorded'); end if;
  update billing.invoices set amount_owed_minor = owed where id = p_inv.id;
  perform billing.bump(p_inv.account);
  perform billing.log_event(p_inv.account, p_at, 'paystack', 'money_owed', null,
                            jsonb_build_object('invoice', p_inv.id, 'amount', owed), p_reason);
  -- money taken back is unpaid (31 Oct), whichever bill it was: while a plan runs, the amount is a
  -- bill of its own, the plan goes past due, the job charges it on the retry days, and unpaid the
  -- plan ends on day 15. With no plan running it stays owed (delete waits for it).
  st := billing.account_status(p_inv.account, p_at);
  if st.sub is null or st.state not in ('active', 'past_due') then
    return jsonb_build_object('action', 'owed', 'amount_minor', owed);
  end if;
  select * into s from billing.subscriptions where id = st.sub for update;
  insert into billing.invoices (account, subscription, kind, status, plan, interval, amount_minor, currency,
                                period_key, created_at)
  values (p_inv.account, s.id, 'owed', 'open', s.plan, s.interval, owed, coalesce(p_inv.currency, s.currency),
          'owed:' || p_inv.id, p_at)
  on conflict do nothing;
  if s.status = 'active' then
    update billing.subscriptions set status = 'past_due', past_due_since = p_at, version = version + 1 where id = s.id;
  end if;
  return jsonb_build_object('action', 'past_due', 'amount_minor', owed);
end $function$;
