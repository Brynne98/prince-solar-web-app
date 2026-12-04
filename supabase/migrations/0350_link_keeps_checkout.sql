-- SOLAR-776: linking an inverter (plants.link_login) or claiming a shared plant (plants.claim) no longer
-- moves billing.accounts.version. A checkout open at the time kept the old version, so its payment
-- was refunded as stale and the owner had to pay again. A plant added changes nothing a bill bought
-- (plan, interval, extra places, the bill's own plants); list_seen already leaves the version alone
-- for a plant found by the poller. Removals (a relink that drops a plant, unclaim, remove_login) and
-- plan changes still move it. public.admin_free_plan's confirm string now names the linked plants,
-- since the version no longer moves when one is linked.
-- Going back: link_login and claim bodies in 0346, admin_free_plan in 0347.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION plants.link_login(p_account uuid, p_brand text, p_username text, p_plants jsonb, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text, p_id uuid DEFAULT NULL::uuid, p_access text DEFAULT NULL::text, p_expires bigint DEFAULT NULL::bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  st billing.status;
  l plants.logins;
  uid uuid := (select a.user_id from billing.accounts a where a.id = p_account);
  is_new boolean;
  seen jsonb;
begin
  -- the same login whatever the case of its email (the brand ignores it)
  select * into l from plants.logins x
   where x.account = p_account and x.brand = p_brand and lower(x.username) = lower(p_username)
   order by x.username = p_username desc, x.id limit 1;
  if l.id is not null then perform pg_advisory_xact_lock(1, hashtext(l.id::text)); end if;
  perform billing.lock_account(p_account);
  -- read again under the locks: a remove or another link may have finished while this waited
  select * into l from plants.logins x
   where x.account = p_account and x.brand = p_brand and lower(x.username) = lower(p_username)
   order by x.username = p_username desc, x.id limit 1;
  is_new := l.id is null;
  st := billing.account_status(p_account, p_at);
  if is_new then
    if st.state = 'ended' and not (billing.plan_link_waiting(p_account)                       -- 0346
                                   and not exists (select 1 from plants.logins x where x.account = p_account)) then
      raise exception 'no login can be added without a plan' using errcode = '22023';
    end if;
    if st.state in ('none', 'trialing') and exists (select 1 from plants.logins x where x.account = p_account) then
      raise exception 'one login during the free week' using errcode = '22023';
    end if;
    insert into plants.logins (id, account, user_id, brand, kind, username, status, linked_at,
                               access_token, access_expires_at, last_ok_at)
    values (coalesce(p_id, gen_random_uuid()), p_account, uid, p_brand, 'login', p_username, 'ok', p_at,
            p_access, p_expires, case when p_access is not null then p_at end)
    returning * into l;
  else
    -- before the update wipes status and last_error
    insert into plants.login_events (account_id, event, reason, last_ok_at, access_expires_at)
    values (l.id, 'relinked', l.status || coalesce(': ' || l.last_error, ''), l.last_ok_at, l.access_expires_at);
    update plants.logins x set status = 'ok', last_error = null,
           access_token = coalesce(p_access, x.access_token), access_expires_at = coalesce(p_expires, x.access_expires_at),
           last_ok_at = case when p_access is not null then p_at else x.last_ok_at end
     where x.id = l.id returning * into l;
  end if;
  seen := plants.list_seen(l.id, p_plants, p_at, 'relink');
  -- a plant added changes nothing bought, so a checkout open now stays good (SOLAR-776); a relink
  -- that took a plant away does change it, so the version moves and that payment goes back
  if jsonb_array_length(coalesce(seen->'gone', '[]')) > 0 then
    update billing.accounts set version = version + 1 where id = p_account;
  end if;
  perform billing.log_event(p_account, p_at, p_actor, case when is_new then 'link_login' else 'relink_login' end,
                            jsonb_build_object('state', st.state),
                            jsonb_build_object('login', l.id, 'plants', seen->'plants'));
  perform billing.plan_link_start(p_account, p_at, true);                                        -- 0346
  return l.id;
end $function$;

CREATE OR REPLACE FUNCTION plants.claim(p_account uuid, p_brand text, p_vendor_id text, p_name text, p_at timestamp with time zone DEFAULT now(), p_actor text DEFAULT 'owner'::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  st billing.status;
  holder uuid;
  pid bigint;
  share uuid := (select s.id from plants.logins s where s.kind = 'share' and s.brand = p_brand);
begin
  if share is null then raise exception 'claim: no share login for %', p_brand; end if;
  perform pg_advisory_xact_lock(1, hashtext(share::text));
  perform billing.lock_account(p_account);
  st := billing.account_status(p_account, p_at);
  pid := plants.plant_for(p_brand, p_vendor_id);
  perform billing.lock_plants(array[pid]);
  select c.account into holder from plants.claims c where c.plant = pid;
  if holder is not null and holder <> p_account then raise exception 'taken' using errcode = '22023'; end if;
  insert into plants.login_plants as lp (login, plant, plant_name, last_seen_at, linked_at)
  values (share, pid, p_name, p_at, p_at)
  on conflict (login, plant) do update set gone_at = null, missing_since = null, last_seen_at = excluded.last_seen_at,
                                           plant_name = coalesce(excluded.plant_name, lp.plant_name);
  if holder is not null then
    update plants.claims set plant_name = coalesce(p_name, plant_name) where plant = pid;
    return pid;
  end if;
  if st.state = 'ended' and not billing.has_route(p_account, pid, false)
     and not billing.plan_link_waiting(p_account) then                                          -- 0346
    raise exception 'no plant can be added without a plan' using errcode = '22023';
  end if;
  insert into plants.claims (plant, account, claimed_at, plant_name) values (pid, p_account, p_at, p_name);
  perform plants.bump(array[pid]);
  -- no account version bump: a plant added changes nothing bought, so a checkout open now stays
  -- good, as when the poller finds one (list_seen). SOLAR-776
  perform billing.log_event(p_account, p_at, p_actor, 'claim_plant', jsonb_build_object('state', st.state),
                            jsonb_build_object('plant', pid, 'name', p_name));
  perform billing.plan_link_start(p_account, p_at, true);                                        -- 0346
  return pid;
end $function$;

CREATE OR REPLACE FUNCTION public.admin_free_plan(p_user uuid, p_action text, p_months integer DEFAULT NULL::integer, p_places integer DEFAULT NULL::integer, p_seen text DEFAULT NULL::text, p_dry boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  acc uuid;
  ver bigint;
  g billing.grants;
  ends timestamptz;
  seen text;
  dry boolean := coalesce(p_dry, true);
begin
  perform private.require_admin();
  acc := (select a.id from billing.accounts a where a.user_id = p_user);
  if acc is null then raise exception 'They open the app once first' using errcode = 'P0002'; end if;
  if p_action is null or p_action not in ('give', 'extend', 'end') then
    raise exception 'give, extend or end' using errcode = '22023';
  end if;
  if p_action <> 'end' and (p_months is null or p_months not in (3, 6, 12)) then
    raise exception '3, 6 or 12 months' using errcode = '22023';
  end if;
  -- the account first, as every billing command, so what is read here is what is changed
  if not dry then perform billing.lock_account(acc); end if;
  ver := (select a.version from billing.accounts a where a.id = acc);
  if p_action <> 'give' then
    select * into g from billing.grants x
     where x.account = acc and x.starts_at <= now() and (x.ends_at is null or x.ends_at > now())
     order by x.ends_at desc nulls first limit 1;
  end if;
  ends := case p_action when 'give' then billing.given_end(acc, p_months)
                        when 'extend' then billing.given_end(acc, p_months, g.ends_at) end;
  -- what was asked about is what is written: a second press, other choices or any change since is refused
  -- the linked plants too: a link or claim no longer moves the version (SOLAR-776)
  seen := concat_ws('|', acc, ver, p_action, coalesce(p_months, 0), coalesce(p_places, 0), g.id, g.ends_at, ends,
                    (select string_agg(x::text, ',' order by x) from billing.linked_plants(acc) x));
  if not dry and p_seen is distinct from seen then
    raise exception 'The plan has changed. Open it again' using errcode = '22023';
  end if;
  return billing.given_plan(acc, p_action, ends, coalesce(p_places, 5), 'launch tester', dry, now(), 'admin:' || auth.uid())
         || jsonb_build_object('seen', seen);
end $function$;

commit;
