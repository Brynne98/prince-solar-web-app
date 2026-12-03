CREATE OR REPLACE FUNCTION billing.money_state(p_account uuid, p_at timestamp with time zone, p_state text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  pm billing.payment_methods;
  s billing.subscriptions;
  np billing.prices;
  owed int;
  dispute boolean;
  due billing.invoices;
  url text;
  tz text;
  bk billing.subscriptions;
begin
  pm := billing.active_method(p_account);
  select mk.default_time_zone into tz from billing.markets mk join billing.accounts a on a.market = mk.code where a.id = p_account;
  owed := (select coalesce(sum(amount_minor), 0) from billing.invoices where account = p_account and kind = 'owed' and status = 'open');
  dispute := exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                      where i.account = p_account and pa.dispute_open);
  -- a row the clock has ended (the job not run yet) is no running plan
  if p_state in ('active', 'past_due') then s := billing.live_sub(p_account); end if;
  -- booked for the free plan's end: not running yet
  bk := billing.booked_sub(p_account, p_at);
  if s.id = bk.id then s := null; end if;
  if s.id is not null then
    if s.next_price is not null then select * into np from billing.prices where id = s.next_price; end if;
  end if;
  due := billing.due_bill(p_account, s.id);
  if due.id is not null then
    select pay_url into url from billing.payment_attempts
     where invoice = due.id and status = 'pending' and pay_url is not null and replaced_at is null
     order by created_at desc limit 1;
  end if;
  return jsonb_build_object(
    'card', case when pm.id is not null then jsonb_build_object('last4', pm.last4, 'exp_month', pm.exp_month,
                                                                 'exp_year', pm.exp_year, 'card_type', pm.card_type) end,
    'card_expires_first', coalesce(pm.id is not null and (bk.id is not null or not s.cancel_at_period_end)
                          and (make_date(pm.exp_year::int, pm.exp_month::int, 1) + interval '1 month')::timestamp
                              at time zone tz <= coalesce(bk.started_at, s.period_end), false),
    'booked', case when bk.id is not null then jsonb_build_object('plan', bk.plan, 'plan_name', (select name from billing.plans where code = bk.plan),
                'interval', bk.interval, 'amount_minor', bk.amount_minor, 'from', bk.started_at) end,
    'next_plan', case when s.id is not null and not s.cancel_at_period_end then coalesce(np.plan, s.plan) end,
    'next_interval', case when s.id is not null and not s.cancel_at_period_end then coalesce(np.interval, s.interval) end,
    'next_amount_minor', case when s.id is not null and not s.cancel_at_period_end then
                           coalesce(np.amount_minor, s.amount_minor)
                           + coalesce(s.next_extra_places, s.extra_places) * coalesce(np.extra_place_minor, s.extra_place_minor) end,
    'amount_due_minor', due.amount_minor,
    'pay_url', url,
    'owed_minor', owed,
    'dispute_open', dispute,
    'charge_open', billing.charge_open(p_account, p_at),
    'may_delete', (p_state in ('none', 'trialing', 'ended') or (p_state = 'active' and (s.id is null or s.cancel_at_period_end)))
                  and owed = 0 and not dispute and not billing.charge_open(p_account, p_at))
    -- past due with no card to charge: no retry or charge date to promise
    || case when p_state = 'past_due' and pm.id is null
            then jsonb_build_object('next_retry_at', null, 'next_charge_at', null) else '{}'::jsonb end;
end $function$;
