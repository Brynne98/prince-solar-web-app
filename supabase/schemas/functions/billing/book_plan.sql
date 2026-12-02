CREATE OR REPLACE FUNCTION billing.book_plan(p_account uuid, p_plan text, p_interval text, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_due integer DEFAULT NULL::integer, p_card billing.invoices DEFAULT NULL::billing.invoices)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  pl billing.plans;
  pr billing.prices;
  off text;
  free timestamptz;
  want bigint[];
  had bigint[];
  bad bigint;
  inv billing.invoices;
  old billing.subscriptions;
  given int;
begin
  a := billing.lock_account(p_account);
  perform 1 from billing.offers order by code for update;      -- the last offer place goes to one
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  if st.sub is not null then raise exception 'a plan is already running' using errcode = '22023'; end if;
  free := billing.free_until(p_account, p_at);
  if free is null then raise exception 'no free plan is running' using errcode = '22023'; end if;
  if exists (select 1 from billing.invoices where account = p_account and kind = 'owed' and status = 'open') then
    raise exception 'money is owed: pay it first' using errcode = '22023';
  end if;
  -- a payment that may still start a plan now (its page opened before the free plan) is answered first
  if exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
              where i.account = p_account and i.kind <> 'card_check' and pa.status in ('created', 'pending', 'unknown')) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  if p_interval is null or p_interval not in ('month', 'year') then raise exception 'monthly or yearly' using errcode = '22023'; end if;
  off := billing.offer_for(p_account, p_at);
  if off is not null then pr := billing.price_for(p_plan, a.market, p_interval, off, p_at); end if;
  if pr.id is null then
    off := null;
    pr := billing.price_for(p_plan, a.market, p_interval, null, p_at);
  end if;
  if pr.id is null then raise exception 'no price for % %', p_plan, p_interval using errcode = '22023'; end if;
  if p_due <> pr.amount_minor then raise exception 'price changed' using errcode = '22023'; end if;
  -- the plants it keeps, of the ones chosen: the rest go when it is paid (as a booked smaller plan)
  if p_plants is null then raise exception 'choose the plants first' using errcode = '22023'; end if;
  had := array(select plant from billing.seats where account = p_account and closed_at is null order by 1);
  want := array(select distinct x from unnest(p_plants) x order by 1);
  select x into bad from unnest(want) x where x <> all (had) limit 1;
  if found then raise exception 'plant % is not chosen', bad using errcode = '22023'; end if;
  if cardinality(want) > pl.places then raise exception 'that plan has % places', pl.places using errcode = '22023'; end if;

  if (billing.active_method(p_account)).id is null then
    if p_card.id is not null then raise exception 'no saved card' using errcode = 'P0002'; end if;
    -- one choice waits at a time: an earlier card check with one books nothing now
    perform billing.replace_card_pages(array(select id from billing.invoices where account = p_account and kind = 'card_check'
                                               and status = 'open' and plan is not null), p_at);
    update billing.invoices set status = 'void' where account = p_account and kind = 'card_check' and status = 'open' and plan is not null;
    insert into billing.invoices (account, kind, price, plan, interval, offer, plan_amount_minor, amount_minor, currency,
                                  expected_version, plants, created_at)
    values (p_account, 'card_check', pr.id, p_plan, p_interval, off, pr.amount_minor, m.min_charge_minor, m.currency,
            a.version, want, p_at)
    returning * into inv;
    return billing.invoice_out(inv);
  end if;

  given := billing.grant_places(p_account, p_at);
  old := billing.booked_sub(p_account, p_at);
  if old.id is not null then delete from billing.subscriptions where id = old.id; end if;
  -- its first charge is a renewal due the day it starts. Until that is paid it keeps the free plan's
  -- places, so no plant stops over a payment being tried again.
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor, extra_places,
                                     offer, status, started_at, billing_day, period_start, period_end, next_price, next_extra_places, created_at)
  values (p_account, pr.id, p_plan, m.currency, p_interval, pr.amount_minor, 0, greatest(given - pl.places, 0),
          off, 'active', free, extract(day from free at time zone m.default_time_zone), least(p_at, free - interval '1 second'), free, pr.id, 0, p_at);
  update billing.seats set drop_at_period_end = (plant <> all (want)) where account = p_account and closed_at is null;
  perform billing.bump(p_account);
  perform billing.log_event(p_account, p_at, p_actor, 'plan_booked',
    case when old.id is not null then jsonb_build_object('plan', old.plan, 'interval', old.interval) end,
    jsonb_build_object('plan', p_plan, 'interval', p_interval, 'amount', pr.amount_minor, 'offer', off, 'from', free, 'plants', to_jsonb(want)));
  return jsonb_build_object('kind', 'booked', 'status', 'booked', 'from', free);
end $function$;
