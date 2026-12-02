-- SOLAR-764: the last launch place goes to one checkout, however many are made at once.
--   offer_for      counted only bills made before the asking checkout began; one that waited for
--                  the offer lock missed the bill made just ahead of it
--   begin_attempt  asked for the lock and the free places in one statement, so it did not see what
--                  was sold while it waited; and it read the 30 minutes at its start, so a quote that
--                  lapsed while it waited was not asked at all

CREATE OR REPLACE FUNCTION billing.offer_for(p_account uuid, p_at timestamp with time zone)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select o.code from billing.offers o
   where o.valid_from <= p_at and (o.valid_until is null or o.valid_until > p_at)
     and (not o.first_time_only or not exists (select 1 from billing.subscriptions s where s.account = p_account))
     and (o.max_members is null
          or (select count(*) from (
                select s.account from billing.subscriptions s where s.offer = o.code and s.account <> p_account
                union
                select i.account from billing.invoices i
                 where i.offer = o.code and i.kind = 'purchase' and i.status = 'open' and i.account <> p_account
                   -- made by now, not only before this one began: a checkout that waited its turn for
                   -- the offer lock counts the one just ahead of it (SOLAR-764)
                   and i.created_at <= greatest(p_at, clock_timestamp())
                   -- a checkout holds its place for 30 minutes from the quote or its card page, and
                   -- after that only while a payment is under way: a saved-card charge not answered,
                   -- or a page the provider called processing. A payment that lands after its place went
                   -- still gets the price it was quoted: the only way past the cap (alert offer_over_cap)
                   and (i.created_at > p_at - interval '30 minutes'
                        or exists (select 1 from billing.payment_attempts pa where pa.invoice = i.id
                                      and pa.status in ('created', 'pending', 'unknown')
                                      and (pa.created_at > p_at - interval '30 minutes' or pa.verified_processing
                                           or pa.channel <> 'card_page')))) x
               where not exists (select 1 from billing.accounts a join private.test_users t on t.user_id = a.user_id
                                  where a.id = x.account)) < o.max_members)
   order by o.valid_from desc limit 1
$function$;

CREATE OR REPLACE FUNCTION billing.begin_attempt(p_invoice uuid, p_channel text, p_at timestamp with time zone DEFAULT now(), p_account uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  inv billing.invoices;
  pm billing.payment_methods;
  att billing.payment_attempts;
  stale jsonb;
  st billing.status;
  held_from timestamptz;
begin
  -- share lock first: pause_payments' insert then waits for every try already under way, so
  -- none is written after switch_off has looked (go-live review, Astra)
  lock table billing.payments_pause in share mode;
  if exists (select 1 from billing.payments_pause) then
    raise exception 'payments are on hold for an update' using errcode = '55000';
  end if;
  select * into inv from billing.invoices where id = p_invoice;
  if not found or inv.account is null or inv.account is distinct from coalesce(p_account, inv.account) then
    raise exception 'no such bill' using errcode = 'P0002';
  end if;
  perform billing.lock_account(inv.account);
  select * into inv from billing.invoices where id = p_invoice for update;
  if inv.status = 'paid' then raise exception 'this payment has already been made' using errcode = '22023'; end if;
  if inv.status <> 'open' then raise exception 'this payment is no longer due' using errcode = '22023'; end if;
  -- a renewal is payable while its plan runs: past due, or active on its due day before the
  -- job (pay_now, a new card). Not between the cutoff and the job, when the bill is still open.
  if inv.kind = 'renewal' then
    st := billing.account_status(inv.account, p_at);
    if st.state not in ('active', 'past_due') or st.sub is distinct from inv.subscription then
      raise exception 'this payment is no longer due' using errcode = '22023';
    end if;
    -- past the cutoff and still running: a payment on it is being checked
    if st.plan_ends_at <= p_at then raise exception 'a payment is already in progress' using errcode = '22023'; end if;
  end if;
  -- no new plan or renewal while money taken back is owed (B19): it is paid first
  if inv.kind in ('purchase', 'renewal') and exists (select 1 from billing.invoices where account = inv.account and kind = 'owed' and status = 'open') then
    raise exception 'money is owed: pay it first' using errcode = '22023';
  end if;
  -- a new plan waits for a renewal paid before its plan ended (before the cached page below)
  if inv.kind = 'purchase' and (select h.in_flight from billing.renewal_hold(inv.account, p_at) h) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  if p_channel not in ('saved_card', 'card_page') then raise exception 'bad channel' using errcode = '22023'; end if;
  -- an offer price held 30 minutes (billing.offer_for): past that, with no payment under way, the
  -- quote is paid only while a place is still free; else a new quote at today's price
  if inv.kind = 'purchase' and inv.offer is not null then
    -- the offer lock as checkout takes it (after the account's): the last place goes to one. A
    -- statement of its own, so what was sold while it waited is seen; and the 30 minutes are read
    -- after it, so a place given away meanwhile is known to have lapsed (SOLAR-764)
    perform 1 from billing.offers order by code for update;
    held_from := greatest(p_at, clock_timestamp()) - interval '30 minutes';
    if inv.created_at <= held_from
       and not exists (select 1 from billing.payment_attempts pa where pa.invoice = inv.id
                          and pa.status in ('created', 'pending', 'unknown') and pa.created_at > held_from)
       and billing.offer_for(inv.account, p_at) is distinct from inv.offer then
      raise exception 'that price has ended: choose your plan again' using errcode = '22023';
    end if;
  end if;
  -- the bill's plants and the account's seats, so the delete job cannot purge them under a
  -- payment that is starting (it skips a plant held by a try: payment_hold)
  perform billing.lock_plants(coalesce(inv.plants, '{}')
                              || array(select plant from billing.seats where account = inv.account and closed_at is null));

  if p_channel = 'card_page' then
    select * into att from billing.payment_attempts
     where invoice = p_invoice and channel = 'card_page' and status = 'pending' and pay_url is not null
       and claimed_until > p_at and replaced_at is null
     order by created_at desc limit 1;
    if found then
      return jsonb_build_object('reference', att.reference, 'invoice', inv.id, 'kind', inv.kind,
                                'amount_minor', att.amount_minor, 'currency', att.currency, 'url', att.pay_url);
    end if;
  end if;

  -- any open bill of the account, or a saved-card charge on any bill (B16): a try there may still take money
  select jsonb_agg(pa.reference order by pa.created_at) into stale
    from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
   where i.account = inv.account and (i.status = 'open' or pa.channel = 'saved_card') and pa.status in ('created', 'pending', 'unknown')
     and pa.claimed_until <= p_at;
  if stale is not null then return jsonb_build_object('verify', stale); end if;
  if billing.payment_in_flight(inv.account) then return jsonb_build_object('busy', true); end if;

  if p_channel = 'saved_card' then
    pm := billing.active_method(inv.account);
    if pm.id is null then raise exception 'no saved card' using errcode = 'P0002'; end if;
    -- an open card page can still take money, on any bill (a replaced bill's page too):
    -- Paystack is asked first, and while it may still settle nothing is charged (the caller
    -- gets {verify} again and says a payment is under way)
    select jsonb_agg(pa.reference order by pa.created_at) into stale
      from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
     where i.account = inv.account and pa.channel = 'card_page' and pa.status = 'pending';
    if stale is not null then return jsonb_build_object('verify', stale); end if;
  end if;
  perform billing.replace_card_pages(array[p_invoice], p_at);
  insert into billing.payment_attempts (invoice, reference, provider, channel, payment_method, amount_minor, currency,
                                        status, claimed_until, created_at)
  values (p_invoice, billing.new_reference(), 'paystack', p_channel, pm.id, inv.amount_minor, inv.currency,
          case p_channel when 'saved_card' then 'created' else 'pending' end,
          p_at + case p_channel when 'saved_card' then interval '10 minutes' else interval '1 hour' end, p_at)
  returning * into att;
  return jsonb_build_object('reference', att.reference, 'invoice', inv.id, 'kind', inv.kind,
                            'amount_minor', att.amount_minor, 'currency', att.currency,
                            'auth_ref', pm.auth_ref,
                            'auth_email', case when pm.id is not null then billing.charge_email(pm.auth_email, inv.account) end);
end $function$;
