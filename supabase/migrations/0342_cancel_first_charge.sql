-- SOLAR-767: the first charge of a plan booked for a free plan's end, refused: the owner may cancel
-- at once. The plan is gone, nothing is owed, and the free plan ended that moment (its readings went
-- on until then), so its history is kept from there. Never while a try is open. Only that charge.

begin;

-- the plan whose first charge, on the free plan's last day, was never paid (null: none). Its period
-- moves only when a payment is applied.
CREATE OR REPLACE FUNCTION billing.first_charge_unpaid(p_account uuid, p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select id from billing.subscriptions
   where account = p_account and status in ('active', 'past_due') and started_at = period_end and started_at <= p_at
$function$;

-- a try on any of the account's bills with no final answer yet
CREATE OR REPLACE FUNCTION billing.try_open(p_account uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                  where i.account = p_account and pa.status in ('created', 'pending', 'unknown'))
$function$;

drop function billing.cancel(uuid, timestamptz, text);
-- p_unpaid: the plan shown as never paid (screen_state unpaid_plan). Only that one is cancelled: paid
-- meanwhile it is refused, gone already nothing happens, another one booked since stays.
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

CREATE OR REPLACE FUNCTION billing.screen_state(p_account uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s jsonb;
  a billing.accounts;
  m billing.markets;
  sub billing.subscriptions;
  last_sub billing.subscriptions;
  next_places int;
  first boolean := false;
  free timestamptz;           -- the free plan's end
  cancel_end timestamptz;     -- when a cancel would stop readings: a given plan may go on past the paid one
  prices jsonb;
  plant_list jsonb;
begin
  s := billing.account_state(p_account, p_at);
  if s is null then return null; end if;
  select * into a from billing.accounts where id = p_account;
  select * into m from billing.markets where code = a.market;
  if s->>'state' in ('active', 'past_due') then
    sub := billing.live_sub(p_account);
    if sub.started_at > p_at then sub := null; end if;      -- booked, not running
  end if;
  free := case when s->>'state' = 'active' and s->>'plan' is null then billing.free_until(p_account, p_at) end;
  select * into last_sub from billing.subscriptions where account = p_account and started_at <= p_at
   order by started_at desc limit 1;
  if sub.id is not null then
    next_places := coalesce((select pl.places from billing.prices pr join billing.plans pl on pl.code = pr.plan
                              where pr.id = sub.next_price),
                            (select places from billing.plans where code = sub.plan))
                   + coalesce(sub.next_extra_places, sub.extra_places) + billing.grant_places(p_account, p_at);
    select greatest(sub.period_end, coalesce(max(coalesce(g.ends_at, 'infinity')), '-infinity')) into cancel_end
      from billing.grants g where g.account = p_account and g.starts_at <= sub.period_end;
    -- its first charge never paid: a cancel ends it at once
    first := coalesce(billing.first_charge_unpaid(p_account, p_at) = sub.id, false);
    if first then cancel_end := p_at; end if;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'plan', pl.code, 'name', pl.name, 'places', pl.places, 'interval', iv.x,
           'amount_minor', pr.amount_minor, 'list_minor', lp.amount_minor, 'offer', pr.offer,
           'currency', m.currency) order by pl.places, iv.x), '[]'::jsonb)
    into prices
    from billing.plans pl cross join (values ('month'), ('year')) iv (x)
    cross join lateral billing.price_shown(p_account, pl.code, iv.x, p_at) pr
    cross join lateral billing.price_for(pl.code, a.market, iv.x, null, p_at) lp
   where pr.id is not null;

  -- each plant: what letting it go would do, and a booked drop
  select coalesce(jsonb_agg(p || jsonb_build_object(
           'kept_elsewhere', billing.kept_elsewhere(p_account, (p->>'plant')::bigint, p_at),
           -- a payment on its way: letting it go now keeps its history until that payment is answered
           'payment_hold', billing.payment_hold((p->>'plant')::bigint, p_at),
           'drop_at_period_end', coalesce((select se.drop_at_period_end from billing.seats se
                                             where se.account = p_account and se.plant = (p->>'plant')::bigint
                                               and se.closed_at is null), false),
           -- the logins that list it now, and the ones it went from (removing the last route deletes it)
           'logins', coalesce((select jsonb_agg(l.id order by l.linked_at, l.id) from plants.login_info l
                                 join plants.list_info lp on lp.login = l.id
                                where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is null), '[]'::jsonb),
           'gone_logins', coalesce((select jsonb_agg(l.id order by l.linked_at, l.id) from plants.login_info l
                                      join plants.list_info lp on lp.login = l.id
                                     where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is not null), '[]'::jsonb),
           'claimed', exists (select 1 from plants.claim_info c where c.account = p_account and c.plant = (p->>'plant')::bigint),
           -- it came through the share: removing the shared group lets it go (api_link_remove)
           'shared', exists (select 1 from plants.user_plants pu join plants.login_info sa on sa.id = pu.account_id
                              where sa.kind = 'share' and pu.plant_id = (p->>'plant')::bigint
                                and pu.user_id = a.user_id))
         order by (p->>'plant')::bigint), '[]'::jsonb)
    into plant_list from jsonb_array_elements(s->'plants') p;

  return s || jsonb_build_object(
    'plants', plant_list,
    'at', p_at,                                  -- when this was read: dates before it have passed
    'time_zone', coalesce(a.time_zone, m.default_time_zone),
    'locale', a.locale,
    'plan_name', (select name from billing.plans where code = s->>'plan'),
    'next_plan_name', (select name from billing.plans where code = s->>'next_plan'),
    'next_places', next_places,
    'fit_all_name', (select name from billing.plans where code = s->>'fit_all_plan'),
    'last_plan', last_sub.plan,
    'last_plan_name', (select name from billing.plans where code = last_sub.plan),
    'had_plan', last_sub.id is not null,
    -- ended on a plan from us (a grant ended last), not on a paid plan or the free week
    'grant_ended', s->>'state' = 'ended' and exists (select 1 from billing.grants g where g.account = p_account
                      and g.ends_at = (s->>'access_ended_at')::timestamptz),
    'free_until', free,
    -- the first charge after a free plan not paid: cancelled at once, unless a charge is open
    'may_cancel_unpaid', first and not billing.try_open(p_account),
    -- the plan never paid (booked, or that one): what a cancel names
    'unpaid_plan', coalesce((billing.booked_sub(p_account, p_at)).id, case when first then sub.id end),
    -- the free plan's last 14 and last 2 days, with no plan booked after it
    'free_ends_soon', case when s->'booked' <> 'null' then null when free - p_at <= interval '2 days' then 2
                           when free - p_at <= interval '14 days' then 14 end,
    -- a cancelled paid plan with a free one that goes on past it: until when (null inside: no end)
    'free_after', case when cancel_end > sub.period_end then
                    jsonb_build_object('until', case when cancel_end <> 'infinity' then cancel_end end) end,
    'retention_days', m.retention_days,
    'trial_places', m.trial_places,
    -- the free week's last two days; a booked cancel's last three
    'trial_ends_soon', s->>'state' = 'trialing' and (s->>'trial_ends_at')::timestamptz - p_at <= interval '2 days',
    'cancel_soon', (s->>'cancel_at')::timestamptz - p_at <= interval '3 days',
    -- what a cancel (booked now, or already booked) means: this account's deadline, shown when
    -- it is the one that decides for a chosen plant, that is no other account would keep that
    -- plant's history longer on what is booked now. Null: no such plant.
    'if_cancelled_delete_at', case when sub.id is not null and cancel_end <> 'infinity'
                                    and exists (select 1 from jsonb_array_elements(plant_list) p
                                                 where (p->>'chosen')::boolean and not (p->>'purged')::boolean
                                                   and coalesce(billing.kept_by_others_until(p_account, (p->>'plant')::bigint, p_at),
                                                                '-infinity') <= cancel_end + make_interval(days => m.retention_days))
                                   then cancel_end + make_interval(days => m.retention_days) end,
    -- the earliest "kept until" among the chosen plant_list (null: nothing waits to be deleted)
    'history_kept_until', (select min((p->>'delete_at')::timestamptz) from jsonb_array_elements(plant_list) p
                            where (p->>'chosen')::boolean and (p->>'delete_at')::timestamptz > p_at),
    'history_purged', exists (select 1 from jsonb_array_elements(plant_list) p where (p->>'chosen')::boolean and (p->>'purged')::boolean),
    'prices', prices,
    'logins', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'brand', l.brand, 'username', l.username,
                          'status', l.status) order by l.linked_at)
                          from plants.login_info l where l.account = p_account), '[]'::jsonb),
    'bills', coalesce((select jsonb_agg(b order by b->>'paid_at' desc) from (
                select jsonb_build_object('id', i.id, 'kind', i.kind, 'plan', i.plan,
                         'plan_name', i.plan_name, 'interval', i.interval,
                         'starts_now', i.kind = 'upgrade' and i.period_key like '%@%',
                         'amount_minor', i.amount_minor, 'currency', i.currency, 'paid_at', i.paid_at,
                         'period_start', i.period_start, 'period_end', i.period_end,
                         'taken_at', case when i.kind = 'owed' then i.created_at end,
                         -- what came back of it (all, or part): the payment stays listed (SOLAR-489)
                         'refunded_minor', (select coalesce(sum(coalesce(r.amount_minor, pa.amount_minor)), 0)
                                              from billing.payment_attempts pa join billing.refunds r on r.attempt = pa.id
                                             where pa.invoice = i.id and r.status = 'processed'
                                               and pa.status in ('success', 'reversed'))) b
                  from billing.invoices i
                 where i.account = p_account and i.status = 'paid' and i.kind <> 'card_check' and i.amount_minor > 0
                 order by i.paid_at desc limit 6) x), '[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION public.billing_v2(p_cmd text, p_args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  acc uuid;
  uid uuid;
  plant_list bigint[];
  mk text;
  out jsonb;
  one jsonb;
  x jsonb;
begin
  if p_args ? 'user' then
    select id into acc from billing.accounts where user_id = (p_args->>'user')::uuid;
    if acc is null and p_cmd <> 'delete_account' then
      mk := coalesce(p_args->>'market', (select min(code) from billing.markets having count(*) = 1));
      if mk is null then raise exception 'which market?' using errcode = '22023'; end if;
      insert into billing.accounts (user_id, market) values ((p_args->>'user')::uuid, mk)
      on conflict (user_id) do nothing;
      select id into acc from billing.accounts where user_id = (p_args->>'user')::uuid;
    end if;
  end if;
  if jsonb_typeof(p_args->'plants') = 'array' then
    plant_list := array(select jsonb_array_elements_text(p_args->'plants')::bigint);
  end if;
  if p_cmd = 'apply_payment' then
    -- for the billing function's counts: the user id, and for a first plan whether it is a return
    out := billing.apply_payment(p_args->>'reference', p_args->'tx');
    if p_args->'claims' is null and out->>'refund' is not null and (out->>'action' = 'refund' or out->>'kind' = 'card_check') then
      one := billing.refund_unclaimed((out->>'refund')::uuid);
      out := out || jsonb_build_object('refund', one->'refund', 'refund_minor', one->'amount_minor');
    end if;
    select a.user_id, a.id into uid, acc from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
      join billing.accounts a on a.id = i.account where pa.reference = p_args->>'reference';
    if out->>'action' = 'applied' and out->>'kind' = 'purchase' then
      out := out || jsonb_build_object('days_since_plan',
        (select extract(day from now() - max(ended_at))::int from billing.subscriptions where account = acc and status = 'ended'));
    end if;
    return out || jsonb_build_object('user', uid);
  end if;
  if p_cmd = 'run' then
    out := billing.run();
    if p_args->'claims' is null and out ? 'refunds' then
      -- one a run: it sends the first it is given, whatever its time budget
      for x in select value from jsonb_array_elements(out->'refunds') loop
        one := billing.refund_unclaimed((x->>'refund')::uuid);
        exit when one is not null;
      end loop;
      out := out || jsonb_build_object('refunds', case when one is null then '[]' else jsonb_build_array(one) end);
    end if;
    return out;
  end if;
  return case p_cmd
    when 'account_state'    then billing.account_state(acc)
    when 'start_checkout'   then billing.start_checkout(acc, p_args->>'plan', p_args->>'interval', null, plant_list, p_due => (p_args->>'due')::int,
                                   p_book => (p_args->>'book')::boolean)
    when 'upgrade'          then billing.upgrade(acc, p_args->>'plan', null, plant_list, p_interval => p_args->>'interval', p_due => (p_args->>'due')::int)
    when 'quote'            then billing.quote(acc, p_args->>'plan', p_args->>'interval')
    when 'downgrade'        then billing.downgrade(acc, p_args->>'plan', null,
                                   array(select jsonb_array_elements_text(coalesce(p_args->'drop', '[]'))::bigint),
                                   p_interval => p_args->>'interval')
    when 'switch_interval'  then billing.switch_interval(acc, p_args->>'interval')
    when 'cancel'           then billing.cancel(acc, p_unpaid => (p_args->>'unpaid')::uuid)
    when 'undo_cancel'      then billing.undo_cancel(acc)
    when 'pay_now'          then billing.pay_now(acc)
    when 'start_card_check' then billing.start_card_check(acc)
    when 'delete_account'   then case when acc is null then jsonb_build_object('deleted', false) else billing.delete_account(acc) end
    when 'begin_attempt'    then billing.begin_attempt((p_args->>'invoice')::uuid, p_args->>'channel', now(), acc)
    when 'renewal_pages'    then billing.renewal_pages(acc)
    when 'verify_unanswered' then billing.verify_unanswered(p_args->>'reference')
    when 'attempt_page'     then coalesce(billing.attempt_page(p_args->>'reference', p_args->>'url'), '{}'::jsonb)
    when 'claim_refund'     then billing.claim_refund((p_args->>'refund')::uuid)
    when 'refund_checked'   then billing.refund_checked((p_args->>'refund')::uuid, (p_args->>'try')::int, (p_args->>'paid')::bigint, p_args->'listed')
    when 'record_refund'    then billing.record_refund((p_args->>'refund')::uuid, p_args->>'error', p_args->>'provider_id', now(), (p_args->>'try')::int)
    when 'record_refund_event' then billing.record_refund_event(p_args->>'reference', p_args->>'status', p_args->>'provider_id',
                                   (p_args->>'amount')::int, p_args->>'reason', now(), p_args->>'provider_ref')
    when 'record_dispute'   then billing.record_dispute(p_args->>'reference', p_args->>'event', p_args->>'status',
                                   (p_args->>'lost')::boolean, (p_args->>'amount')::int, now(), p_args->>'dispute_id')
    when 'event_begin'      then billing.event_begin(p_args->>'provider', p_args->>'type', p_args->>'entity', p_args->>'status', p_args->'payload')
    when 'event_done'       then (select '{}'::jsonb from (select billing.event_done((p_args->>'id')::bigint, p_args->>'error')) x)
    when 'events_to_replay' then billing.events_to_replay()
    -- who opened the try, and the bill it pays (the paid message and its count)
    when 'attempt_user'     then (select jsonb_build_object('user', a.user_id, 'kind', i.kind, 'plan', i.plan,
                                   'plan_name', i.plan_name, 'interval', i.interval,
                                   'changed', i.kind = 'renewal' and i.plan is distinct from
                                     (select x.plan from billing.invoices x where x.subscription = i.subscription
                                         and x.status = 'paid' and x.kind in ('purchase', 'renewal', 'upgrade')
                                         and x.id <> i.id and x.period_start < i.period_start
                                       order by x.period_start desc, x.paid_at desc limit 1))
                                   from billing.payment_attempts pa
                                   join billing.invoices i on i.id = pa.invoice join billing.accounts a on a.id = i.account
                                  where pa.reference = p_args->>'reference')
  end;
end $function$;

CREATE OR REPLACE FUNCTION billing.start_checkout(p_account uuid, p_plan text, p_interval text, p_extra_places integer, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_due integer DEFAULT NULL::integer, p_book boolean DEFAULT NULL::boolean)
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
  extras int := coalesce(p_extra_places, 0);
  want bigint[];
  inv billing.invoices;
begin
  a := billing.lock_account(p_account);
  perform 1 from billing.offers order by code for update;      -- the last offer place goes to one checkout
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  -- shown as booked, and a plan runs now: shown again
  if p_book and st.sub is not null then raise exception 'price changed' using errcode = '22023'; end if;
  if st.sub is not null then raise exception 'a plan is already running' using errcode = '22023'; end if;
  -- on a free plan with an end: booked for that day, nothing charged now (SOLAR-767)
  if billing.free_until(p_account, p_at) is not null then
    return billing.book_plan(p_account, p_plan, p_interval, p_plants, p_at, p_actor, p_due);
  end if;
  -- shown as booked, and the free plan ended meanwhile: shown again as a payment, never charged unseen
  if p_book then raise exception 'price changed' using errcode = '22023'; end if;
  -- no new plan while money taken back is owed (B19): it is paid first
  if exists (select 1 from billing.invoices where account = p_account and kind = 'owed' and status = 'open') then
    raise exception 'money is owed: pay it first' using errcode = '22023';
  end if;
  -- a renewal paid before its plan ended may still be on its way: answered first (0248)
  if (select h.in_flight from billing.renewal_hold(p_account, p_at) h) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  if p_interval is null or p_interval not in ('month', 'year') then
    raise exception 'monthly or yearly' using errcode = '22023';
  end if;
  if extras < 0 or (extras > 0 and not pl.allows_extra) then
    raise exception 'extra places are not sold on %', pl.name using errcode = '22023';
  end if;
  off := billing.offer_for(p_account, p_at);
  if off is not null then pr := billing.price_for(p_plan, a.market, p_interval, off, p_at); end if;
  if pr.id is null then
    off := null;
    pr := billing.price_for(p_plan, a.market, p_interval, null, p_at);
  end if;
  if pr.id is null then raise exception 'no price for % %', p_plan, p_interval using errcode = '22023'; end if;

  -- the sum the owner was shown: never another one (SOLAR-763)
  if p_due <> pr.amount_minor + extras * pr.extra_place_minor then raise exception 'price changed' using errcode = '22023'; end if;

  want := billing.final_choice(p_account, p_plants, pl.places + extras + billing.grant_places(p_account, p_at));
  -- one open purchase bill per account: the same checkout again gets the same bill; another
  -- one replaces it, unless a payment on it may still take money
  select * into inv from billing.invoices
   where account = p_account and kind = 'purchase' and status = 'open' order by created_at desc limit 1;
  if inv.id is not null then
    if inv.price = pr.id and inv.offer is not distinct from off and inv.extra_places = extras and inv.plants = want
       and inv.expected_version = a.version then
      return billing.invoice_out(inv);
    end if;
    if billing.payment_in_flight(p_account) then
      raise exception 'a payment is already in progress' using errcode = '22023';
    end if;
    perform billing.replace_card_pages(array(select id from billing.invoices
                                              where account = p_account and kind = 'purchase' and status = 'open'), p_at);
    update billing.invoices set status = 'void' where account = p_account and kind = 'purchase' and status = 'open';
  end if;
  insert into billing.invoices (account, kind, price, plan, interval, offer, extra_places, plan_amount_minor,
                                extra_place_minor, amount_minor, tax_minor, currency, expected_version, plants, created_at)
  values (p_account, 'purchase', pr.id, p_plan, p_interval, off, extras, pr.amount_minor, pr.extra_place_minor,
          pr.amount_minor + extras * pr.extra_place_minor, pr.tax_minor, m.currency, a.version, want, p_at)
  returning * into inv;
  perform billing.log_event(p_account, p_at, p_actor, 'start_checkout', jsonb_build_object('state', st.state),
                            jsonb_build_object('invoice', inv.id, 'plan', p_plan, 'interval', p_interval,
                                               'extras', extras, 'offer', off, 'plants', to_jsonb(want)));
  return billing.invoice_out(inv);
end $function$;

revoke all on function billing.first_charge_unpaid(uuid, timestamptz), billing.try_open(uuid),
  billing.cancel(uuid, timestamptz, text, uuid) from public, anon, authenticated;

commit;
