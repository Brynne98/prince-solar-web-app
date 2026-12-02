-- SOLAR-761: monthly to yearly on the same plan is paid now, as a bigger plan already is
-- (SOLAR-675): the year in full less the unused days of the paid month, the year from the
-- payment. billing.year_now is the rule; quote, upgrade, switch_interval and downgrade ask it.
--
--   upgrade      takes the same plan with p_interval 'year'; its plants and extra places stay
--   apply_upgrade  one date rule: the year starts at the payment
--   switch_interval, downgrade  never book yearly on the plan it has. A switch booked before this
--                release stays: charged on the billing date as booked, undone with 'month', or
--                replaced when the owner pays the year now
--   screen_state  a paid bill says when it bought a new period (Billing: "Home, yearly")

-- Same-plan yearly bills of the old billing (copy_from_old, 0243; dropped in 0252) were for the
-- year after the paid month: full price, no days taken off. One still open would get the new
-- dates at that price, so it is void: a payment on it goes back (stale) and the plan runs on.
with old as (
  update billing.invoices i set status = 'void'
    from billing.subscriptions s
   where s.id = i.subscription and i.kind = 'upgrade' and i.status = 'open' and i.interval = 'year'
     and s.interval = 'month' and i.plan = s.plan and i.period_key like '%:year'
  returning i.id)
select billing.replace_card_pages(array(select id from old), now());

CREATE OR REPLACE FUNCTION billing.year_now(s billing.subscriptions, p_interval text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- a paid month moved to yearly: the year is paid now and starts at the payment, on a bigger
  -- plan (SOLAR-675) and on the same one (SOLAR-761). Yearly to monthly waits for the year's end.
  select coalesce(p_interval = 'year' and s.interval = 'month', false)
$function$;

revoke all on function billing.year_now(billing.subscriptions, text) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION billing.quote(p_account uuid, p_plan text, p_interval text, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  s billing.subscriptions;
  pl billing.plans;
  pr billing.prices;
  npr billing.prices;
  cur_places int;
  due int;
  ex int;
  iv text;
  nxt text;
begin
  select * into a from billing.accounts where id = p_account;
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  if st.sub is null then
    -- a first plan is monthly unless asked (api_plan_quote passes null through since 0279)
    p_interval := coalesce(p_interval, 'month');
    pr := billing.price_shown(p_account, p_plan, p_interval, p_at);
    return jsonb_build_object('kind', 'purchase', 'plan', p_plan, 'plan_name', pl.name, 'places', pl.places,
      'interval', p_interval, 'due_minor', pr.amount_minor, 'next_amount_minor', pr.amount_minor,
      'next_at', billing.add_period(p_at, p_interval, extract(day from p_at at time zone m.default_time_zone)::int, m.default_time_zone),
      'currency', m.currency, 'offer', pr.offer);
  end if;
  s := billing.live_sub(p_account);
  cur_places := (select places from billing.plans where code = s.plan) + s.extra_places;
  if pl.places > cur_places or (p_plan = s.plan and billing.year_now(s, p_interval)) then
    iv := case when billing.year_now(s, p_interval) then 'year' else s.interval end;
    ex := case when p_plan = s.plan then s.extra_places else 0 end;    -- as upgrade
    nxt := case when iv = s.interval then p_interval end;
    pr := billing.price_keeping_offer(p_plan, a.market, iv, s.offer, p_at);
    if nxt is not null then npr := billing.price_keeping_offer(p_plan, a.market, nxt, s.offer, p_at); end if;
    due := billing.upgrade_due(s, m, pr.amount_minor + ex * pr.extra_place_minor, iv, p_at);
    return jsonb_build_object('kind', 'upgrade', 'plan', p_plan, 'plan_name', pl.name, 'places', pl.places,
      'interval', coalesce(nxt, iv), 'starts_now', iv <> s.interval,
      'due_minor', case when due < m.min_charge_minor then 0 else due end,
      'next_amount_minor', coalesce(npr.amount_minor + ex * npr.extra_place_minor, pr.amount_minor + ex * pr.extra_place_minor),
      'next_at', case when iv <> s.interval
                      then billing.add_period(p_at, iv, extract(day from p_at at time zone m.default_time_zone)::int, m.default_time_zone)
                      else s.period_end end,
      'currency', s.currency, 'offer', pr.offer);
  end if;
  pr := billing.price_keeping_offer(p_plan, a.market, coalesce(p_interval, s.interval), s.offer, p_at);
  return jsonb_build_object('kind', case when pl.places < cur_places then 'downgrade' else 'interval' end,
    'plan', p_plan, 'plan_name', pl.name, 'places', pl.places, 'interval', pr.interval, 'due_minor', 0,
    'next_amount_minor', pr.amount_minor, 'next_at', s.period_end, 'currency', s.currency, 'offer', pr.offer,
    'drop', greatest(st.chosen - pl.places - billing.grant_places(p_account, p_at), 0));
end $function$;

CREATE OR REPLACE FUNCTION billing.upgrade(p_account uuid, p_plan text, p_extra_places integer, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_interval text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  s billing.subscriptions;
  pl billing.plans;
  pr billing.prices;
  extras int;
  cur_places int;
  new_amt int;
  due int;
  same boolean;   -- the plan and places it has: only the interval changes
  want bigint[];
  inv billing.invoices;
  iv text;    -- the interval paid for now
  nxt text;   -- the interval from the billing date, when it changes then
begin
  a := billing.lock_account(p_account);
  select * into m from billing.markets where code = a.market;
  st := billing.account_status(p_account, p_at);
  if st.state = 'past_due' then raise exception 'pay the failed payment first' using errcode = '22023'; end if;
  if st.state <> 'active' or st.sub is null then raise exception 'no running plan' using errcode = '22023'; end if;
  if p_interval is not null and p_interval not in ('month', 'year') then
    raise exception 'monthly or yearly' using errcode = '22023';
  end if;
  select * into s from billing.subscriptions where id = st.sub for update;
  -- a cancelled plan buys nothing more: the screen offers Keep first
  if s.cancel_at_period_end then raise exception 'the plan is cancelled' using errcode = '22023'; end if;
  if s.period_end <= p_at then raise exception 'the renewal is due: pay it first' using errcode = '22023'; end if;
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  extras := coalesce(p_extra_places, case when p_plan = s.plan then s.extra_places else 0 end);
  if extras < 0 or (extras > 0 and not pl.allows_extra) then
    raise exception 'extra places are not sold on %', pl.name using errcode = '22023';
  end if;
  cur_places := (select places from billing.plans where code = s.plan) + s.extra_places;
  same := p_plan = s.plan and extras = s.extra_places;
  if pl.places + extras <= cur_places and not (same and billing.year_now(s, p_interval)) then
    raise exception 'that is not more places' using errcode = '22023';
  end if;

  -- monthly to yearly: the year now (billing.year_now). Otherwise the plan's interval now, and a given
  -- interval from the billing date (it replaces a switch booked earlier)
  iv := case when billing.year_now(s, p_interval) then 'year' else s.interval end;
  nxt := case when iv = s.interval then p_interval end;
  pr := billing.price_keeping_offer(p_plan, a.market, iv, s.offer, p_at);
  new_amt := pr.amount_minor + extras * pr.extra_place_minor;
  due := billing.upgrade_due(s, m, new_amt, iv, p_at);
  -- the same plan keeps the plants it has, whatever the page sent
  want := case when same then array(select plant from billing.seats where account = p_account and closed_at is null order by 1)
               else billing.final_choice(p_account, p_plants, pl.places + extras + billing.grant_places(p_account, p_at)) end;

  -- the same upgrade again (the card page closed, tried again): the same bill, while its sum is
  -- still today's (a day later the days left are fewer: a new bill at the new sum)
  select * into inv from billing.invoices
   where subscription = s.id and kind = 'upgrade' and status = 'open' and plan = p_plan and extra_places = extras
     and plants = want and expected_version = a.version and period_start = s.period_start
     and interval = iv and next_interval is not distinct from nxt and amount_minor = due
   order by created_at desc limit 1;
  if inv.id is not null then return billing.invoice_out(inv) || jsonb_build_object('applied', false); end if;
  if billing.payment_in_flight(p_account) then
    raise exception 'a payment is already in progress' using errcode = '22023';
  end if;
  perform billing.replace_card_pages(array(select id from billing.invoices
                                            where subscription = s.id and kind = 'upgrade' and status = 'open'), p_at);
  update billing.invoices set status = 'void' where subscription = s.id and kind = 'upgrade' and status = 'open';
  -- the bill names the period it is bought in; apply_upgrade moves it to the new year when the
  -- interval changes now
  insert into billing.invoices (account, subscription, kind, status, price, plan, interval, next_interval, offer, extra_places,
                                plan_amount_minor, extra_place_minor, amount_minor, tax_minor, currency, period_start,
                                period_end, period_key, expected_version, plants, created_at)
  values (p_account, s.id, 'upgrade', case when due < m.min_charge_minor then 'waived' else 'open' end, pr.id, p_plan,
          iv, nxt, s.offer, extras, pr.amount_minor, pr.extra_place_minor, due, pr.tax_minor, s.currency,
          s.period_start, s.period_end,
          extract(epoch from s.period_start)::bigint || ':' || p_plan || '+' || extras
            || case when iv <> s.interval then '@' || iv when nxt is not null then '>' || nxt else '' end,
          a.version, want, p_at)
  returning * into inv;
  perform billing.log_event(p_account, p_at, p_actor, 'upgrade',
                            jsonb_build_object('plan', s.plan, 'extras', s.extra_places, 'interval', s.interval),
                            jsonb_build_object('invoice', inv.id, 'plan', p_plan, 'extras', extras, 'due', due,
                                               'interval', iv, 'next_interval', nxt,
                                               'waived', inv.status = 'waived', 'plants', to_jsonb(want)));
  if inv.status = 'waived' then
    declare held boolean := billing.reading_held(p_account, p_at);              -- 0256
    begin
      perform billing.apply_upgrade(inv, p_at);
      if held and not billing.reading_held(p_account, p_at) then perform billing.readings_resume(p_account, p_at); end if;
    end;
    perform billing.bump(p_account);
    return billing.invoice_out(inv) || jsonb_build_object('applied', true);
  end if;
  return billing.invoice_out(inv) || jsonb_build_object('applied', false);
end $function$;

CREATE OR REPLACE FUNCTION billing.apply_upgrade(p_inv billing.invoices, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  s billing.subscriptions;
  a billing.accounts;
  np billing.prices;
  had bigint[];
  m billing.markets;
  day int;
begin
  select * into s from billing.subscriptions where id = p_inv.subscription;
  select * into a from billing.accounts where id = p_inv.account;
  -- a booked interval switch carries over to the new plan; a booked downgrade is cleared
  if s.next_price is not null then
    select * into np from billing.prices where id = s.next_price;
    if np.interval <> s.interval then
      np := billing.price_keeping_offer(p_inv.plan, a.market, np.interval, s.offer, p_at);
    else
      np := null;
    end if;
  end if;
  update billing.subscriptions
     set price = p_inv.price, plan = p_inv.plan, amount_minor = p_inv.plan_amount_minor,
         extra_place_minor = p_inv.extra_place_minor, extra_places = p_inv.extra_places,
         next_price = np.id, next_extra_places = null, version = version + 1
   where id = s.id;
  -- the interval the move was made at, from the billing date (0279): it wins over a switch
  -- booked earlier
  if p_inv.next_interval is not null and p_inv.interval = s.interval then
    update billing.subscriptions
       set next_price = case when p_inv.next_interval <> s.interval
                             then (billing.price_keeping_offer(p_inv.plan, a.market, p_inv.next_interval, s.offer, p_at)).id end
     where id = s.id;
  end if;
  -- another interval now: monthly to yearly (billing.year_now) runs yearly from the payment, on a
  -- new billing day
  if p_inv.interval is distinct from s.interval then
    select mk.* into m from billing.markets mk where mk.code = a.market;
    day := extract(day from p_at at time zone m.default_time_zone)::int;
    update billing.subscriptions
       set interval = p_inv.interval, next_price = null,
           billing_day = day, period_start = p_at,
           period_end = billing.add_period(p_at, p_inv.interval, day, m.default_time_zone)
     where id = s.id
    returning * into s;
    -- the bill names the period it bought, for the receipt and a later reversal
    update billing.invoices set period_start = s.period_start, period_end = s.period_end where id = p_inv.id;
  end if;
  update billing.seats set drop_at_period_end = false where account = p_inv.account and closed_at is null and drop_at_period_end;
  had := array(select plant from billing.seats where account = p_inv.account and closed_at is null);
  perform billing.lock_plants(p_inv.plants || had);
  perform billing.write_seats(p_inv.account, p_inv.plants, p_at);
end $function$;

CREATE OR REPLACE FUNCTION billing.switch_interval(p_account uuid, p_interval text, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  st billing.status;
  s billing.subscriptions;
  np billing.prices;
  plan text;
  nid uuid;
begin
  a := billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  if st.state <> 'active' or st.sub is null then raise exception 'no running plan' using errcode = '22023'; end if;
  if p_interval is null or p_interval not in ('month', 'year') then
    raise exception 'monthly or yearly' using errcode = '22023';
  end if;
  select * into s from billing.subscriptions where id = st.sub for update;
  -- a cancelled plan has no next billing date to switch
  if s.cancel_at_period_end then raise exception 'the plan is cancelled' using errcode = '22023'; end if;
  if s.period_end <= p_at then raise exception 'the renewal is due: pay it first' using errcode = '22023'; end if;
  if s.next_price is not null then select * into np from billing.prices where id = s.next_price; end if;
  plan := coalesce(np.plan, s.plan);
  if p_interval = s.interval and plan = s.plan and s.next_extra_places is null then
    nid := null;
  else
    nid := (billing.price_keeping_offer(plan, a.market, p_interval, s.offer, p_at)).id;
  end if;
  -- nothing changes (a repeat click): no write, no version bump, no event, as cancel does, so an
  -- open checkout stays good and the first change's email still goes
  if nid is not distinct from s.next_price then return billing.account_state(p_account, p_at); end if;
  -- yearly on the plan it has is paid now (upgrade), never booked; a smaller plan booked with it is
  if plan = s.plan and billing.year_now(s, p_interval) then
    raise exception 'yearly starts when it is paid' using errcode = '22023';
  end if;
  update billing.subscriptions set next_price = nid, version = version + 1 where id = s.id;
  perform billing.bump(p_account);
  perform billing.log_event(p_account, p_at, p_actor, 'switch_interval',
                            jsonb_build_object('interval', s.interval, 'next_price', s.next_price),
                            jsonb_build_object('interval', p_interval, 'next_price', nid));
  return billing.account_state(p_account, p_at);
end $function$;

CREATE OR REPLACE FUNCTION billing.downgrade(p_account uuid, p_plan text, p_extra_places integer, p_drop bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_interval text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  st billing.status;
  s billing.subscriptions;
  pl billing.plans;
  pr billing.prices;
  np billing.prices;
  extras int;
  cur_places int;
  new_places int;
  drop_ids bigint[];
  bad bigint;
  iv text;
begin
  a := billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  if st.state <> 'active' or st.sub is null then raise exception 'no running plan' using errcode = '22023'; end if;
  if p_interval is not null and p_interval not in ('month', 'year') then
    raise exception 'monthly or yearly' using errcode = '22023';
  end if;
  select * into s from billing.subscriptions where id = st.sub for update;
  if s.cancel_at_period_end then raise exception 'the plan is cancelled' using errcode = '22023'; end if;
  if s.period_end <= p_at then raise exception 'the renewal is due: pay it first' using errcode = '22023'; end if;
  select * into pl from billing.plans where code = p_plan;
  if not found then raise exception 'no such plan' using errcode = '22023'; end if;
  extras := coalesce(p_extra_places, case when p_plan = s.plan then s.extra_places else 0 end);
  if extras < 0 or (extras > 0 and not pl.allows_extra) then
    raise exception 'extra places are not sold on %', pl.name using errcode = '22023';
  end if;
  cur_places := (select places from billing.plans where code = s.plan) + s.extra_places;
  new_places := pl.places + extras;
  if s.next_price is not null then select * into np from billing.prices where id = s.next_price; end if;
  iv := coalesce(p_interval, np.interval, s.interval);

  if p_plan = s.plan and extras = s.extra_places then
    -- undo: keep a booked interval switch only (yearly is paid now, never booked here)
    if billing.year_now(s, p_interval) then raise exception 'yearly starts when it is paid' using errcode = '22023'; end if;
    -- (a switch booked on this plan before SOLAR-761 stays)
    if billing.year_now(s, iv) and np.plan is distinct from s.plan then iv := s.interval; end if;
    update billing.subscriptions
       set next_price = case when iv <> s.interval then (billing.price_keeping_offer(s.plan, a.market, iv, s.offer, p_at)).id end,
           next_extra_places = null, version = version + 1
     where id = s.id;
    update billing.seats set drop_at_period_end = false where account = p_account and closed_at is null;
  else
    if new_places >= cur_places then raise exception 'that is not fewer places' using errcode = '22023'; end if;
    drop_ids := array(select distinct x from unnest(coalesce(p_drop, '{}')) x order by 1);
    select x into bad from unnest(drop_ids) x
     where not exists (select 1 from billing.seats se where se.account = p_account and se.plant = x and se.closed_at is null)
     limit 1;
    if found then raise exception 'plant % is not chosen', bad using errcode = '22023'; end if;
    if st.chosen - cardinality(drop_ids) > new_places + billing.grant_places(p_account, p_at) then
      raise exception 'pick % more plants to drop', st.chosen - cardinality(drop_ids) - new_places - billing.grant_places(p_account, p_at)
        using errcode = '22023';
    end if;
    pr := billing.price_keeping_offer(p_plan, a.market, iv, s.offer, p_at);
    update billing.subscriptions set next_price = pr.id, next_extra_places = extras, version = version + 1 where id = s.id;
    update billing.seats set drop_at_period_end = (plant = any (drop_ids)) where account = p_account and closed_at is null;
  end if;
  perform billing.bump(p_account);
  perform billing.log_event(p_account, p_at, p_actor, 'downgrade',
                            jsonb_build_object('plan', s.plan, 'extras', s.extra_places),
                            jsonb_build_object('plan', p_plan, 'extras', extras, 'drop', to_jsonb(drop_ids), 'interval', iv));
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
  prices jsonb;
  plant_list jsonb;
begin
  s := billing.account_state(p_account, p_at);
  if s is null then return null; end if;
  select * into a from billing.accounts where id = p_account;
  select * into m from billing.markets where code = a.market;
  if s->>'state' in ('active', 'past_due') then sub := billing.live_sub(p_account); end if;
  select * into last_sub from billing.subscriptions where account = p_account and started_at <= p_at
   order by started_at desc limit 1;
  if sub.id is not null then
    next_places := coalesce((select pl.places from billing.prices pr join billing.plans pl on pl.code = pr.plan
                              where pr.id = sub.next_price),
                            (select places from billing.plans where code = sub.plan))
                   + coalesce(sub.next_extra_places, sub.extra_places) + billing.grant_places(p_account, p_at);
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
           'logins', coalesce((select jsonb_agg(l.id order by l.linked_at) from plants.login_info l
                                 join plants.list_info lp on lp.login = l.id
                                where l.account = p_account and lp.plant = (p->>'plant')::bigint and lp.gone_at is null), '[]'::jsonb),
           'gone_logins', coalesce((select jsonb_agg(l.id order by l.linked_at) from plants.login_info l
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
    'retention_days', m.retention_days,
    'trial_places', m.trial_places,
    -- the free week's last two days; a booked cancel's last three
    'trial_ends_soon', s->>'state' = 'trialing' and (s->>'trial_ends_at')::timestamptz - p_at <= interval '2 days',
    'cancel_soon', (s->>'cancel_at')::timestamptz - p_at <= interval '3 days',
    -- what a cancel (booked now, or already booked) means: this account's deadline, shown when
    -- it is the one that decides for a chosen plant, that is no other account would keep that
    -- plant's history longer on what is booked now. Null: no such plant.
    'if_cancelled_delete_at', case when sub.id is not null
                                    and exists (select 1 from jsonb_array_elements(plant_list) p
                                                 where (p->>'chosen')::boolean and not (p->>'purged')::boolean
                                                   and coalesce(billing.kept_by_others_until(p_account, (p->>'plant')::bigint, p_at),
                                                                '-infinity') <= sub.period_end + make_interval(days => m.retention_days))
                                   then sub.period_end + make_interval(days => m.retention_days) end,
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
