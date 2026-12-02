-- SOLAR-767: a plan given for free (a launch tester's 6 or 12 months). One command gives, extends and
-- ends it; scripts/given-plan.mjs runs it. And the cancel dates of a payer who also has one:
-- readings and history go on to the given plan's end (screen_state).

begin;

create or replace function billing.given_plan(p_account uuid, p_action text, p_ends timestamptz default null, p_places int default 5,
                                              p_reason text default 'launch tester', p_dry boolean default true,
                                              p_at timestamptz default now(), p_actor text default 'support')
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare
  a billing.accounts;
  st billing.status;
  g billing.grants;
  had bigint[];
  acct jsonb;
begin
  p_dry := coalesce(p_dry, true);
  -- a dry run takes no lock and writes nothing: it runs read only
  if p_dry then
    select * into a from billing.accounts where id = p_account;
    if not found then raise exception 'no such account' using errcode = 'P0002'; end if;
  else
    a := billing.lock_account(p_account);
  end if;
  -- the two households these never touch: by plant, login or user
  if exists (select 1 from plants.plant_info p
              where (p.id in (538820, 495944) or p.vendor_id in ('538820', '495944'))
                and (p.id in (select billing.linked_plants(p_account))
                     or exists (select 1 from plants.list_info lp join plants.login_info l on l.id = lp.login
                                 where l.account = p_account and lp.plant = p.id)                    -- gone from the login too
                     or exists (select 1 from billing.seats se where se.account = p_account and se.plant = p.id and se.closed_at is null)))
     or exists (select 1 from plants.login_info l where l.account = p_account and left(l.id::text, 8) in ('d0adadfe', 'ac230374', '8b2d208c'))
     or left(a.user_id::text, 8) in ('d0adadfe', 'ac230374', '8b2d208c')
     or left(a.id::text, 8) in ('d0adadfe', 'ac230374', '8b2d208c') then
    raise exception 'a protected account is never changed' using errcode = '22023';
  end if;
  if p_action is null or p_action not in ('give', 'extend', 'end') then
    raise exception 'give, extend or end' using errcode = '22023';
  end if;
  if p_action = 'end' and p_ends is not null then raise exception 'end is now: no date' using errcode = '22023'; end if;
  if p_action <> 'end' then
    if p_ends is null or not isfinite(p_ends) or p_ends <= p_at then raise exception 'the end date must be ahead' using errcode = '22023'; end if;
    if p_ends > p_at + interval '13 months' then raise exception 'at most 13 months ahead' using errcode = '22023'; end if;
  end if;
  st := billing.account_status(p_account, p_at);
  had := array(select plant from billing.seats where account = p_account and closed_at is null order by 1);
  -- the version moves, so a payment that lands later would be sent back: every try is answered first
  -- (a card page left long ago too), and a bill not tried yet is void below
  if exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
              where i.account = p_account and pa.status in ('created', 'pending', 'unknown')) then
    raise exception 'a payment is in progress' using errcode = '22023';
  end if;
  -- one at a time: running now or still to start
  if (select count(*) from billing.grants where account = p_account and (ends_at is null or ends_at > p_at)) > 1 then
    raise exception 'more than one given plan: not by this command' using errcode = '22023';
  end if;
  select * into g from billing.grants where account = p_account and (ends_at is null or ends_at > p_at);

  if p_action = 'give' then
    if g.id is not null then raise exception 'a given plan is already running' using errcode = '22023'; end if;
    -- it would not stop the charges
    if st.sub is not null then raise exception 'a paid plan is running' using errcode = '22023'; end if;
    if p_places is null or p_places not in (select places from billing.plans) then
      raise exception 'places are those of a plan' using errcode = '22023';
    end if;
    if cardinality(had) > p_places then raise exception '% plants are chosen', cardinality(had) using errcode = '22023'; end if;
    if coalesce(btrim(p_reason), '') = '' then raise exception 'say why' using errcode = '22023'; end if;
    if not p_dry then
      perform billing.lock_plants(had);
      insert into billing.grants (account, places, reason, starts_at, ends_at)
      values (p_account, p_places, btrim(p_reason), p_at, p_ends) returning * into g;
      -- as a restart does (apply_purchase): the plants chosen before go on, with the days missed
      perform billing.write_seats(p_account, had, p_at);
      if st.state = 'ended' then perform billing.request_history(p_account, had, p_at, false, 'restart'); end if;
    end if;
  else
    if g.id is null or g.starts_at >= p_at then raise exception 'no given plan is running' using errcode = '22023'; end if;
    if p_action = 'extend' and (g.ends_at is null or p_ends <= g.ends_at) then
      raise exception 'it already runs until then' using errcode = '22023';
    end if;
    -- a payer over the places left: nothing would be read on the plan they pay for
    if p_action = 'end' and st.sub is not null and st.chosen > st.places - g.places then
      raise exception 'the paid plan has % places and % plants are chosen', st.places - g.places, st.chosen using errcode = '22023';
    end if;
    if not p_dry then
      update billing.grants set ends_at = case when p_action = 'end' then p_at else p_ends end where id = g.id;
    end if;
  end if;

  acct := jsonb_build_object('state', st.state, 'plan', st.plan, 'places', st.places, 'chosen', st.chosen, 'linked', st.linked,
                             'trial_ends_at', st.trial_ends_at, 'access_ended_at', st.access_ended_at);
  if p_dry then
    return jsonb_build_object('action', p_action, 'dry', true, 'account', acct,
      'given', case when g.id is not null then jsonb_build_object('places', g.places, 'starts', g.starts_at, 'ends', g.ends_at) end,
      'would', jsonb_build_object('places', case when p_action = 'give' then p_places else g.places end,
                                  'ends', case when p_action = 'end' then p_at else p_ends end));
  end if;
  update billing.invoices set status = 'void' where account = p_account and status = 'open' and kind in ('purchase', 'upgrade');
  perform billing.bump(p_account);
  perform billing.log_event(p_account, p_at, p_actor, 'given_plan_' || p_action,
    acct || jsonb_build_object('ends', case when p_action <> 'give' then g.ends_at end),
    jsonb_build_object('grant', g.id, 'places', g.places, 'ends', case when p_action = 'end' then p_at else p_ends end), btrim(p_reason));
  st := billing.account_status(p_account, p_at);
  return jsonb_build_object('action', p_action, 'dry', false, 'grant', g.id,
    'ends', case when p_action = 'end' then p_at else p_ends end,
    'account', jsonb_build_object('state', st.state, 'places', st.places, 'chosen', st.chosen, 'must_choose', st.must_choose));
end $$;
revoke all on function billing.given_plan(uuid, text, timestamptz, int, text, boolean, timestamptz, text) from public, anon, authenticated;
grant execute on function billing.given_plan(uuid, text, timestamptz, int, text, boolean, timestamptz, text) to service_role;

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
  cancel_end timestamptz;     -- when a cancel would stop readings: a given plan may go on past the paid one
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
    select greatest(sub.period_end, coalesce(max(coalesce(g.ends_at, 'infinity')), '-infinity')) into cancel_end
      from billing.grants g where g.account = p_account and g.starts_at <= sub.period_end;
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

CREATE OR REPLACE FUNCTION billing.kept_by_others_until(p_account uuid, p_plant bigint, p_at timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare se record; st billing.status; latest timestamptz; ends timestamptz;
begin
  for se in select s.account, s.drop_at_period_end from billing.seats s
             where s.plant = p_plant and s.account <> p_account and s.closed_at is null loop
    st := billing.account_status(se.account, p_at);
    ends := case when st.state = 'active' and st.sub is null then
                   -- grants only: the latest end (none: no end)
                   (select case when bool_or(g.ends_at is null) then 'infinity'::timestamptz else max(g.ends_at) end
                      from billing.grants g where g.account = se.account and g.starts_at <= p_at
                       and (g.ends_at is null or g.ends_at > p_at))
                 when st.state = 'past_due' or (st.state = 'active' and st.cancel_at is null) then 'infinity'
                 -- a given plan may go on past the paid one (SOLAR-767)
                 when st.state = 'active' then (select greatest(st.cancel_at, max(coalesce(g.ends_at, 'infinity'))) from billing.grants g
                                                  where g.account = se.account and g.starts_at <= st.cancel_at)
                 when st.state = 'trialing' then st.trial_ends_at
                 when st.state = 'ended' then st.access_ended_at end;
    if se.drop_at_period_end and st.state in ('active', 'past_due') and st.sub is not null then
      ends := st.period_end;                     -- dropped then, no retention
    elsif ends is not null and ends <> 'infinity' then
      ends := ends + make_interval(days => st.retention_days);
    end if;
    latest := greatest(latest, ends);
  end loop;
  return latest;
end $function$;

commit;
