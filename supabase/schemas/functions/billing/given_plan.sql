CREATE OR REPLACE FUNCTION billing.given_plan(p_account uuid, p_action text, p_ends timestamp with time zone DEFAULT NULL::timestamp with time zone, p_places integer DEFAULT 5, p_reason text DEFAULT 'launch tester'::text, p_dry boolean DEFAULT true, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'support'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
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
    if cardinality(had) > p_places and p_actor is distinct from 'plan_link' then raise exception '% plants are chosen', cardinality(had) using errcode = '22023'; end if;
    if coalesce(btrim(p_reason), '') = '' then raise exception 'say why' using errcode = '22023'; end if;
    if not p_dry then
      perform billing.lock_plants(had);
      insert into billing.grants (account, places, reason, starts_at, ends_at)
      values (p_account, p_places, btrim(p_reason), p_at, p_ends) returning * into g;
      -- as a restart does (apply_purchase): the plants chosen before go on, with the days missed
      perform billing.write_seats(p_account, had, p_at);
      -- a sign-up link waiting on them would start by itself when this ends (0346)
      if p_actor is distinct from 'plan_link' then perform billing.plan_link_end(p_account, p_at, 'given'); end if;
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
    if p_action = 'end' and (billing.booked_sub(p_account, p_at)).id is not null then
      raise exception 'a plan is booked for its end' using errcode = '22023';
    end if;
    -- a plan booked for its end starts at the new one
    if not p_dry and p_action = 'extend' then
      update billing.subscriptions s set started_at = p_ends, period_end = p_ends, version = version + 1,
             billing_day = extract(day from p_ends at time zone (select default_time_zone from billing.markets where code = a.market))
       where s.id = (billing.booked_sub(p_account, p_at)).id;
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
end $function$;
