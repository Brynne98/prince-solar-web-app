CREATE OR REPLACE FUNCTION billing.payment_hold(p_plant bigint, p_at timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select exists (
    select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
     where pa.status in ('created', 'pending', 'unknown')
       and pa.created_at <= p_at and pa.created_at > p_at - interval '24 hours'
       and (p_plant = any (i.plants)
            or exists (select 1 from billing.seats s where s.account = i.account and s.plant = p_plant
                          -- A renewal or debt has no plant list. Keep the seats that overlapped
                          -- the attempt, even after switching, unclaiming or removing a login.
                          and s.chosen_at <= p_at and (s.closed_at is null or s.closed_at >= pa.created_at))))
$function$;
CREATE OR REPLACE FUNCTION billing.seat_decision_at(p_account uuid, p_at timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE sql
 VOLATILE
 SET search_path TO ''
AS $function$
  -- After acquiring account and plant locks, advance the transaction clock only if
  -- a pending attempt committed while we waited. Preserve explicit simulation times.
  select case when p_at = now() and exists (
    select 1 from billing.invoices i join billing.payment_attempts pa on pa.invoice = i.id
     where i.account = p_account and pa.status in ('created', 'pending', 'unknown')
       and pa.created_at > p_at and pa.created_at <= clock_timestamp()
  ) then clock_timestamp() else p_at end
$function$;
CREATE OR REPLACE FUNCTION billing.set_chosen_plants(p_account uuid, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  a billing.accounts;
  m billing.markets;
  st billing.status;
  want bigint[];
  had bigint[];
  bad bigint;
  next_places int;
  counted boolean;
begin
  a := billing.lock_account(p_account);
  select * into m from billing.markets where code = a.market;
  want := array(select distinct x from unnest(coalesce(p_plants, '{}')) x order by 1);
  had := array(select plant from billing.seats where account = p_account and closed_at is null order by 1);
  perform billing.lock_plants(want || had);
  p_at := billing.seat_decision_at(p_account, p_at);
  st := billing.account_status(p_account, p_at);

  if st.state not in ('none', 'trialing', 'active') then
    raise exception 'plants cannot be chosen while the account is %', st.state using errcode = '22023';
  end if;
  -- a plant already chosen may stay chosen with no route (a share removed: kept, not read)
  select x into bad from unnest(want) x where not billing.has_route(p_account, x, false) and x <> all (had) limit 1;
  if found then
    raise exception 'plant % is not on this account''s logins', bad using errcode = '22023';
  end if;

  -- 0277: a plant switched back while its old history is still being deleted
  select x into bad from unnest(want) x where x <> all (had) and private.history_deleting(x) limit 1;
  if found then
    raise exception 'history of plant % is still being deleted', bad using errcode = '22023';
  end if;

  if st.state in ('none', 'trialing') then
    if cardinality(want) = 0 and st.state = 'none' then
      raise exception 'choose at least one plant to start the free week' using errcode = '22023';
    end if;
    select x into bad from unnest(want) x join billing.plant_facts p on p.plant = x
     where p.trial_used_at is not null and p.trial_used_by is distinct from p_account limit 1;
    if found then
      raise exception 'plant % already had its free week', bad using errcode = '22023';
    end if;
    if cardinality(want) > m.trial_places then
      raise exception 'the free week reads up to % plants', m.trial_places using errcode = '22023';
    end if;
    if st.state = 'none' then
      update billing.accounts set trial_started_at = p_at, trial_ends_at = p_at + make_interval(days => m.trial_days)
       where id = p_account;
    end if;
  elsif cardinality(want) > st.places then
    raise exception 'your plan has % places', st.places using errcode = '22023';
  else
    -- a booked downgrade: the plants not marked to drop must fit the next plan
    select coalesce(np.places, cp.places) + coalesce(sub.next_extra_places, sub.extra_places)
           + (st.places - cp.places - sub.extra_places)
      into next_places
      from billing.subscriptions sub
      join billing.plans cp on cp.code = sub.plan
      left join billing.prices pr on pr.id = sub.next_price
      left join billing.plans np on np.code = pr.plan
     where sub.id = st.sub and (sub.next_price is not null or sub.next_extra_places is not null);
    -- or a plan booked for the free plan's end
    if st.sub is null then
      next_places := (select pl.places from billing.plans pl where pl.code = (billing.booked_sub(p_account, p_at)).plan);
    end if;
    if next_places is not null and
       (select count(*) from unnest(want) x
         where not exists (select 1 from billing.seats se where se.account = p_account and se.plant = x
                              and se.closed_at is null and se.drop_at_period_end)) > next_places then
      raise exception 'your next plan has % places: pick the plants to drop first', next_places using errcode = '22023';
    end if;
  end if;

  -- the first choice after a login or a claim is linked is not a switch: its fetch never
  -- counts toward the slower history speed (0246 request_history)
  counted := exists (select 1 from billing.account_events e
                      where e.account = p_account and e.kind = 'set_chosen_plants'
                        and e.at > coalesce((select max(x.at) from billing.account_events x
                                              where x.account = p_account and x.kind in ('link_login', 'claim_plant')),
                                            '-infinity'));
  perform billing.write_seats(p_account, want, p_at, 'switched', counted);
  update billing.accounts set version = version + 1 where id = p_account;
  perform billing.log_event(p_account, p_at, p_actor, 'set_chosen_plants',
                            jsonb_build_object('state', st.state, 'plants', to_jsonb(had)),
                            jsonb_build_object('plants', to_jsonb(want)));
  return billing.account_state(p_account, p_at);
end $function$;
CREATE OR REPLACE FUNCTION plants.remove_login(p_account uuid, p_login uuid, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  st billing.status;
  reached bigint[];
  closed bigint[];
  unprotected bigint[];
  v_secret uuid;
begin
  perform pg_advisory_xact_lock_shared(3, 0);
  perform pg_advisory_xact_lock(1, hashtext(p_login::text));
  perform billing.lock_account(p_account);
  select l.refresh_secret_id into v_secret from plants.logins l where l.id = p_login and l.account = p_account;
  if not found then raise exception 'no such login on this account' using errcode = 'P0002'; end if;
  reached := array(select plant from plants.login_plants where login = p_login order by 1);
  perform billing.lock_plants(reached);
  p_at := billing.seat_decision_at(p_account, p_at);

  st := billing.account_status(p_account, p_at);
  delete from plants.logins where id = p_login;   -- its list and events go with it
  if v_secret is not null and not exists (select 1 from plants.logins o where o.refresh_secret_id = v_secret) then
    delete from vault.secrets s where s.id = v_secret;
  end if;
  with c as (
    update billing.seats set closed_at = p_at, close_reason = 'login_removed'
     where account = p_account and closed_at is null and plant = any (reached)
       and not billing.has_route(p_account, plant, false)
    returning plant)
  select coalesce(array_agg(plant order by plant), '{}') into closed from c;
  perform billing.plan_link_seen(p_account);       -- 0346
  perform plants.bump(closed);
  unprotected := array(select x from unnest(closed) x
                        where not (billing.plant_state(x, p_at)->>'protected')::boolean);
  perform billing.purge_now(x, p_at) from unnest(closed) x;
  update billing.accounts set version = version + 1 where id = p_account;
  perform billing.log_event(p_account, p_at, p_actor, 'remove_login',
                            jsonb_build_object('state', st.state, 'login', p_login, 'plants', to_jsonb(reached)),
                            jsonb_build_object('closed', to_jsonb(closed), 'unprotected', to_jsonb(unprotected)));
  return billing.account_state(p_account, p_at) || jsonb_build_object('unprotected', to_jsonb(unprotected));
end $function$;
CREATE OR REPLACE FUNCTION plants.unclaim(p_account uuid, p_plants bigint[], p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare closed bigint[];
begin
  perform pg_advisory_xact_lock_shared(3, 0);   -- waits for a billing run (SOLAR-438)
  perform billing.lock_account(p_account);
  perform billing.lock_plants(p_plants);
  p_at := billing.seat_decision_at(p_account, p_at);
  delete from plants.claims where account = p_account and plant = any (p_plants);
  with c as (
    update billing.seats set closed_at = p_at, close_reason = 'login_removed'
     where account = p_account and closed_at is null and plant = any (p_plants)
       and not billing.has_route(p_account, plant, false)
    returning plant)
  select coalesce(array_agg(plant order by plant), '{}') into closed from c;
  perform billing.plan_link_seen(p_account);       -- 0346
  perform plants.bump(p_plants);
  perform billing.purge_now(x, p_at) from unnest(closed) x;
  update billing.accounts set version = version + 1 where id = p_account;
  perform billing.log_event(p_account, p_at, p_actor, 'unclaim', null,
                            jsonb_build_object('plants', to_jsonb(p_plants), 'closed', to_jsonb(closed)));
  return billing.account_state(p_account, p_at);
end $function$;
revoke all on function billing.seat_decision_at(uuid,timestamptz) from public, anon, authenticated, service_role;
