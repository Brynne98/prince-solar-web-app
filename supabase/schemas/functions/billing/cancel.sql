CREATE OR REPLACE FUNCTION billing.cancel(p_account uuid, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_unpaid boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare st billing.status; s billing.subscriptions; gone billing.subscriptions;
begin
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  -- a plan never paid: booked for the free plan's end, or its first charge on that day refused
  select * into gone from billing.subscriptions sb
   where sb.account = p_account and sb.status in ('active', 'past_due') and sb.started_at = sb.period_end;
  if gone.id is not null and (gone.started_at > p_at or st.sub = gone.id) then
    -- a charge that may still be paid is answered first: never paid on a plan that is gone
    if gone.started_at <= p_at and billing.try_open(p_account) then
      raise exception 'a payment is already in progress' using errcode = '22023';
    end if;
    update billing.invoices set status = 'void' where subscription = gone.id and kind = 'renewal' and status = 'open';
    delete from billing.subscriptions where id = gone.id;
    -- read until now at no charge: the free plan ended now
    if gone.started_at <= p_at then
      update billing.grants set ends_at = p_at where account = p_account and ends_at = gone.started_at;
    end if;
    update billing.seats set drop_at_period_end = false where account = p_account and closed_at is null;
    perform billing.bump(p_account);
    perform billing.log_event(p_account, p_at, p_actor, 'booking_cancelled',
                              jsonb_build_object('plan', gone.plan, 'interval', gone.interval, 'from', gone.started_at,
                                                 'status', gone.status), null);
    return billing.account_state(p_account, p_at);
  end if;
  -- asked for a plan never paid: paid meanwhile, or gone already (a second tap)
  if p_unpaid then
    if st.sub is not null then raise exception 'this payment has already been made' using errcode = '22023'; end if;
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
