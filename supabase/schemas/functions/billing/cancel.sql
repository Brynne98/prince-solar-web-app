CREATE OR REPLACE FUNCTION billing.cancel(p_account uuid, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_unpaid uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare st billing.status; s billing.subscriptions; gone billing.subscriptions; ended timestamptz;
begin
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  -- a plan never paid: booked for the free plan's end, or its first charge on that day refused. One
  -- the clock or the job ended meanwhile is taken too, so no late payment brings it back.
  select * into gone from billing.subscriptions sb
   where sb.account = p_account and (sb.id = p_unpaid or (p_unpaid is null and sb.status in ('active', 'past_due') and sb.started_at = sb.period_end));
  if p_unpaid is not null then
    if gone.id is null then return billing.account_state(p_account, p_at); end if;
    if gone.started_at <> gone.period_end then raise exception 'this payment has already been made' using errcode = '22023'; end if;
  end if;
  if gone.id is not null and (p_unpaid is not null or gone.started_at > p_at or st.sub = gone.id) then
    -- a charge that may still be paid is answered first: never paid on a plan that is gone. (Before its
    -- day only a card check can be open: its money goes back whatever happens here.)
    if gone.started_at <= p_at and billing.try_open(p_account) then
      raise exception 'a payment is already in progress' using errcode = '22023';
    end if;
    ended := least(p_at, coalesce(billing.sub_cutoff(gone.id), p_at));
    update billing.invoices set status = 'void' where subscription = gone.id and kind = 'renewal' and status = 'open';
    delete from billing.subscriptions where id = gone.id;
    -- read until then at no charge: the free plan ended then
    if gone.started_at <= p_at then
      update billing.grants set ends_at = greatest(ended, ends_at) where account = p_account and ends_at = gone.started_at;
    end if;
    -- (a plan paid since has drops of its own)
    if not exists (select 1 from billing.subscriptions where account = p_account and status in ('active', 'past_due')) then
      update billing.seats set drop_at_period_end = false where account = p_account and closed_at is null;
    end if;
    perform billing.bump(p_account);
    perform billing.log_event(p_account, p_at, p_actor, 'booking_cancelled',
                              jsonb_build_object('plan', gone.plan, 'interval', gone.interval, 'from', gone.started_at,
                                                 'status', gone.status), null);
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
