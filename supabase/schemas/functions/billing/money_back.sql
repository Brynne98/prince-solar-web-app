CREATE OR REPLACE FUNCTION billing.money_back(p_att billing.payment_attempts, p_inv billing.invoices, p_amount integer, p_reason text, p_key text, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status;
  s billing.subscriptions;
  owed int := coalesce(p_amount, p_att.amount_minor);
  bill uuid;
begin
  if p_inv.account is null or p_inv.kind = 'card_check' then return jsonb_build_object('action', 'recorded'); end if;
  -- money taken back is unpaid (31 Oct, Q3), whichever bill it was: a bill of its own per loss
  -- (p_key: the dispute, or the reversal), so two losses on one payment add up
  st := billing.account_status(p_inv.account, p_at);
  if st.state in ('active', 'past_due') then select * into s from billing.subscriptions where id = st.sub for update; end if;
  insert into billing.invoices (account, subscription, kind, status, plan, interval, amount_minor, currency, period_key, created_at)
  values (p_inv.account, s.id, 'owed', 'open', p_inv.plan, p_inv.interval, owed, p_att.currency,
          'owed:' || p_att.id || ':' || p_key, p_at)
  on conflict (period_key) where kind = 'owed' do nothing
  returning id into bill;
  if bill is null then return jsonb_build_object('action', 'again'); end if;
  -- the card it came from is not charged again; a card added since is
  update billing.payment_methods set active = false, disabled_reason = case when p_reason = 'reversed' then 'reversed' else 'dispute' end
   where id = p_att.payment_method and active;
  -- a running plan goes past due from today (or stays in its window) and the job charges this
  -- bill first on the retry days; unpaid, the plan ends on day 15 and the bill stays owed
  if s.status = 'active' then
    update billing.subscriptions set status = 'past_due', past_due_since = p_at, version = version + 1 where id = s.id;
  elsif s.id is null then
    -- no plan running, so no job charges it: the owner is told it is due
    perform billing.outbox_put(p_inv.account, 'payment_due', bill, null, 'payment_due:' || bill, p_at, null, p_at);
  end if;
  perform billing.bump(p_inv.account);
  perform billing.log_event(p_inv.account, p_at, 'paystack', 'money_owed', null,
                            jsonb_build_object('invoice', p_inv.id, 'bill', bill, 'amount', owed), p_reason);
  return jsonb_build_object('action', case when s.id is not null then 'past_due' else 'owed' end, 'amount_minor', owed, 'bill', bill);
end $function$;
