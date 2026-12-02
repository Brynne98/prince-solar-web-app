CREATE OR REPLACE FUNCTION billing.cancel(p_account uuid, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare st billing.status; s billing.subscriptions; gone billing.subscriptions;
begin
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  -- a plan booked for the free plan's end: gone, nothing was charged
  -- (or its day has come and nothing was tried yet: the same)
  select * into gone from billing.subscriptions sb
   where sb.account = p_account and sb.status = 'active' and sb.started_at = sb.period_end
     and (sb.started_at > p_at or not exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                                               where i.subscription = sb.id));
  if st.state = 'active' and gone.id is not null then
    update billing.invoices set status = 'void' where subscription = gone.id and kind = 'renewal' and status = 'open';
    delete from billing.subscriptions where id = gone.id;
    update billing.seats set drop_at_period_end = false where account = p_account and closed_at is null;
    perform billing.bump(p_account);
    perform billing.log_event(p_account, p_at, p_actor, 'booking_cancelled',
                              jsonb_build_object('plan', gone.plan, 'interval', gone.interval, 'from', gone.started_at), null);
    return billing.account_state(p_account, p_at);
  end if;
  if st.state <> 'active' or st.sub is null then raise exception 'no running plan to cancel' using errcode = '22023'; end if;
  update billing.subscriptions set cancel_at_period_end = true, version = version + 1
   where id = st.sub and not cancel_at_period_end returning * into s;
  if found then
    perform billing.bump(p_account);
    perform billing.log_event(p_account, p_at, p_actor, 'cancel', null, jsonb_build_object('ends', s.period_end));
  end if;
  return billing.account_state(p_account, p_at);
end $function$;
