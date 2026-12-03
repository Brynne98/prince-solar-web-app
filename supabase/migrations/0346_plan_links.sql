-- SOLAR-768: sign-up links. A link gives one person a chosen plan for a chosen time; the time starts
-- when they link an inverter. The plan itself is given by billing.given_plan, nothing else.
--
-- The token is never stored. It is HMAC-SHA256(key in Vault, link id), so the admin page can copy it
-- again; the table holds its SHA-256 for the lookup. 256 bits: not guessable, so reading one link
-- (api_plan_link) has no limit; a signed-in claim has 10 wrong tries an hour all the same.
--
-- Locks: the account, then the link. An admin's cancel takes the link only.

begin;

-- the key the tokens are made with; a new key ends every open link (plan_link_find)
select vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'plan_link_key', 'sign-up link tokens (SOLAR-768)')
 where not exists (select 1 from vault.secrets where name = 'plan_link_key');

create table billing.plan_links (
  id            uuid primary key,                        -- the page's own, so a double tap makes one
  token_hash    bytea not null unique,
  name          text check (char_length(btrim(name)) between 1 and 80),   -- null: that person deleted their account
  plan          text not null references billing.plans (code),
  places        int  not null check (places > 0),         -- as it was when made
  months        int  not null check (months in (6, 12)),
  days          int  not null check (days in (7, 30)),
  created_at    timestamptz not null,
  created_by    uuid not null,
  expires_at    timestamptz not null,                    -- unused until then
  claimed_at    timestamptz,
  claimed_by    uuid references billing.accounts (id) on delete set null,
  started_at    timestamptz,
  grant_id      uuid references billing.grants (id) on delete set null,
  start_error   text,                                    -- why a claimed one could not start yet
  cancelled_at  timestamptz,
  cancelled_by  uuid,
  cancel_reason text check (cancel_reason in ('admin', 'paid')),
  check (expires_at > created_at),
  check (claimed_by is null or claimed_at is not null),
  check (started_at is null or claimed_at is not null),
  check (cancelled_at is null or started_at is null),
  check ((cancelled_at is null) = (cancel_reason is null)),
  check ((cancel_reason = 'admin') = (cancelled_by is not null))
);
create unique index plan_links_one_waiting on billing.plan_links (claimed_by)
  where claimed_by is not null and started_at is null and cancelled_at is null;
create index plan_links_claimed_by on billing.plan_links (claimed_by);
create index plan_links_created on billing.plan_links (created_at desc);
create index plan_links_grant on billing.plan_links (grant_id);
alter table billing.plan_links enable row level security;
revoke all on billing.plan_links from public, anon, authenticated, service_role;

create table private.plan_link_misses (
  user_id uuid not null references auth.users (id) on delete cascade,
  at      timestamptz not null default now()
);
create index plan_link_misses_user on private.plan_link_misses (user_id, at);
alter table private.plan_link_misses enable row level security;
revoke all on private.plan_link_misses from public, anon, authenticated, service_role;

-- What an admin did. Append only; no foreign key, so it outlives both sides.
create table private.admin_actions (
  id     bigint generated always as identity primary key,
  at     timestamptz not null default now(),
  actor  uuid not null,
  action text not null,
  target uuid,
  detail jsonb not null default '{}'
);
create index admin_actions_at on private.admin_actions (at desc);
alter table private.admin_actions enable row level security;
revoke all on private.admin_actions from public, anon, authenticated, service_role;

create function private.admin_actions_keep()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'admin actions are only added' using errcode = '42501';
end $$;
create trigger admin_actions_keep before update or delete or truncate on private.admin_actions
  for each statement execute function private.admin_actions_keep();

create function private.admin_note(p_action text, p_target uuid, p_detail jsonb default '{}')
returns void language sql security definer set search_path = '' as $$
  insert into private.admin_actions (actor, action, target, detail) values (auth.uid(), p_action, p_target, coalesce(p_detail, '{}'))
$$;

-- ---- the token ----
create function billing.plan_link_token(p_id uuid)
returns text language plpgsql stable security definer set search_path = '' as $$
declare k text := (select decrypted_secret from vault.decrypted_secrets where name = 'plan_link_key');
begin
  if coalesce(k, '') = '' then raise exception 'plan_link_key is missing'; end if;
  return translate(encode(extensions.hmac(p_id::text, k, 'sha256'), 'base64'), '+/=', '-_');
end $$;

create function billing.plan_link_hash(p_token text)
returns bytea language sql immutable set search_path = '' as $$
  select case when octet_length(p_token) = 43 and p_token ~ '^[A-Za-z0-9_-]{43}$' then extensions.digest(p_token, 'sha256') end
$$;

-- the link a token opens: its hash, and made with today's key. p_lock: for a claim
create function billing.plan_link_find(p_token text, p_lock boolean default false)
returns billing.plan_links language plpgsql security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links; h bytea := billing.plan_link_hash(p_token);
begin
  if h is null then return null; end if;
  if p_lock then select * into l from billing.plan_links where token_hash = h for update;
  else select * into l from billing.plan_links where token_hash = h; end if;
  if l.id is null or billing.plan_link_hash(billing.plan_link_token(l.id)) <> h then return null; end if;
  return l;
end $$;

create function billing.plan_link_status(p_link billing.plan_links, p_at timestamptz default now())
returns text language sql stable set search_path = '' as $$
  select case when (p_link).cancelled_at is not null then 'cancelled'
              when (p_link).claimed_at is not null then 'used'
              when (p_link).expires_at <= p_at then 'expired'
              else 'open' end
$$;

-- one link as the admin page gets it
create function billing.plan_link_out(p_link billing.plan_links, p_url boolean default false)
returns jsonb language plpgsql stable set search_path = billing, pg_temp as $$
declare
  st text := billing.plan_link_status(p_link);
  stage text;
  g billing.grants;
begin
  select * into g from billing.grants where id = p_link.grant_id;
  stage := case when st <> 'used' then null
                when p_link.claimed_by is null then 'deleted'
                when p_link.started_at is null then 'waiting'
                when g.ends_at is null or g.ends_at > now() then 'running'
                else 'ended' end;
  return jsonb_build_object(
    'id', p_link.id, 'name', p_link.name, 'plan', p_link.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = p_link.plan),
    'places', p_link.places, 'months', p_link.months, 'days', p_link.days,
    'status', st, 'stage', stage, 'why_waiting', case when stage = 'waiting' then p_link.start_error end,
    'created_at', p_link.created_at, 'created_by', (select u.email from auth.users u where u.id = p_link.created_by),
    'expires_at', p_link.expires_at,
    'used_at', p_link.claimed_at,
    'used_by', (select u.email from billing.accounts a join auth.users u on u.id = a.user_id where a.id = p_link.claimed_by),
    'starts_at', p_link.started_at, 'ends_at', g.ends_at,
    'cancelled_at', p_link.cancelled_at, 'cancelled_by', (select u.email from auth.users u where u.id = p_link.cancelled_by),
    'cancel_reason', p_link.cancel_reason,
    'can_copy', st = 'open', 'can_cancel', st = 'open' or coalesce(stage = 'waiting', false),
    'url', case when p_url and st = 'open'
                then 'https://app.princesolarhub.co.za/?signup#plan=' || billing.plan_link_token(p_link.id) end);
end $$;

-- ---- the owner's side ----
create function billing.plan_link_waiting(p_account uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from billing.plan_links l
                  where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null)
$$;

create function billing.plan_link_of(p_account uuid)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('plan', l.plan, 'plan_name', pl.name, 'places', l.places, 'months', l.months)
    from billing.plan_links l join billing.plans pl on pl.code = l.plan
   where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null
$$;

-- a plan of theirs was ever paid for: a paid bill (not the card check), or a plan row past its first
-- charge (a booked one not charged yet starts and ends on the same instant)
create function billing.ever_paid(p_account uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from billing.invoices i where i.account = p_account and i.status = 'paid' and i.kind <> 'card_check')
      or exists (select 1 from billing.subscriptions s where s.account = p_account and s.started_at < s.period_end)
$$;

-- The claimed plan starts once an inverter is linked. Called where one is linked and where the app
-- reads the account, so one that could not start yet does later. Never fails the caller.
create function billing.plan_link_start(p_account uuid, p_at timestamptz default now())
returns boolean language plpgsql security definer set search_path = billing, pg_temp as $$
declare
  l billing.plan_links;
  given jsonb;
begin
  if not billing.plan_link_waiting(p_account) then return false; end if;
  perform billing.lock_account(p_account);
  select * into l from billing.plan_links
   where claimed_by = p_account and started_at is null and cancelled_at is null for update;
  if not found then return false; end if;
  -- bought one before linking: that is what they have
  if billing.ever_paid(p_account) then
    update billing.plan_links set cancelled_at = p_at, cancel_reason = 'paid', start_error = null where id = l.id;
    return false;
  end if;
  if not exists (select 1 from billing.linked_plants(p_account)) then return false; end if;
  begin
    given := billing.given_plan(p_account, 'give', billing.given_end(p_account, l.months, p_at), l.places,
                                'sign-up link', false, p_at, 'plan_link');
  exception when sqlstate '22023' then
    update billing.plan_links set start_error = sqlerrm where id = l.id and start_error is distinct from sqlerrm;
    return false;
  end;
  update billing.plan_links set started_at = p_at, grant_id = (given->>'grant')::uuid, start_error = null where id = l.id;
  return true;
end $$;

-- the person's name goes with their account
create function billing.plan_link_forget()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update billing.plan_links set name = null, claimed_by = null where claimed_by = old.id;
  return old;
end $$;
create trigger accounts_plan_link_forget before delete on billing.accounts
  for each row execute function billing.plan_link_forget();

-- what a link gives and whether it still works, for the screen it opens (signed out too)
-- volatile, so the API takes it by POST only: a token never sits in a logged address
create function public.api_plan_link(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links;
begin
  l := billing.plan_link_find(p_token);
  if l.id is null then return jsonb_build_object('status', 'unknown'); end if;
  return jsonb_build_object('status', billing.plan_link_status(l), 'plan', l.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan),
    'places', l.places, 'months', l.months, 'expires_at', l.expires_at);
end $$;

-- Claims it for the signed-in account. Every answer is a result, never an error: a wrong try is kept.
-- claimed, yours; unknown, used, cancelled, expired: no plan on this link; paid, has_plan, has_link,
-- payment_open, too_many, refused, too_many_tries: not this account now, the link is not spent.
create function public.api_plan_link_claim(p_token text)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare
  uid uuid := auth.uid();
  acc uuid;
  l billing.plan_links;
  r text;
  said text;
begin
  acc := billing.account_of(uid);          -- 42501 when signed out
  perform pg_advisory_xact_lock_shared(3, 0);
  perform billing.lock_account(acc);
  delete from private.plan_link_misses where user_id = uid and at < now() - interval '1 hour';
  if (select count(*) from private.plan_link_misses where user_id = uid) >= 10 then
    return jsonb_build_object('result', 'too_many_tries');
  end if;
  l := billing.plan_link_find(p_token, true);
  if l.id is null then
    insert into private.plan_link_misses (user_id) values (uid);
    r := 'unknown';
  elsif l.cancelled_at is not null then r := 'cancelled';
  elsif l.claimed_by = acc then r := 'yours';
  elsif l.claimed_at is not null then r := 'used';
  elsif l.expires_at <= clock_timestamp() then r := 'expired';    -- it may have waited for another claim
  elsif billing.ever_paid(acc) then r := 'paid';
  elsif exists (select 1 from billing.grants g where g.account = acc and (g.ends_at is null or g.ends_at > now())) then r := 'has_plan';
  elsif billing.plan_link_waiting(acc) then r := 'has_link';
  else
    -- what the giving itself would refuse, asked before the link is spent
    begin
      perform billing.given_plan(acc, 'give', billing.given_end(acc, l.months), l.places, 'sign-up link', true);
    exception when sqlstate '22023' then
      said := sqlerrm;
      r := case when said = 'a payment is in progress' then 'payment_open'
                when said like '% plants are chosen' then 'too_many'
                else 'refused' end;
    end;
  end if;
  if r is null then
    update billing.plan_links set claimed_at = now(), claimed_by = acc where id = l.id;
    perform billing.log_event(acc, now(), 'owner', 'plan_link_claim', null,
      jsonb_build_object('link', l.id, 'plan', l.plan, 'places', l.places, 'months', l.months));
    perform billing.plan_link_start(acc);
    r := 'claimed';
  end if;
  -- a sign-up by email carries the token in the user's own data, so it works where the email is opened
  if r not in ('payment_open', 'too_many') then
    update auth.users set raw_user_meta_data = raw_user_meta_data - 'plan_link' where id = uid and raw_user_meta_data ? 'plan_link';
  end if;
  if l.id is null then return jsonb_build_object('result', r); end if;
  select * into l from billing.plan_links where id = l.id;
  return jsonb_build_object('result', r, 'plan', l.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan), 'places', l.places, 'months', l.months)
    || case when r in ('claimed', 'yours') then jsonb_build_object('started', l.started_at is not null,
         'ends_at', (select g.ends_at from billing.grants g where g.id = l.grant_id)) else '{}' end;
end $$;

-- ---- the admin page ----
create function public.admin_links(p_status text default null, p_limit int default 100, p_before timestamptz default null)
returns jsonb language plpgsql stable security definer set search_path = billing, pg_temp as $$
begin
  perform private.require_admin();
  if p_status not in ('open', 'used', 'cancelled', 'expired') then raise exception 'bad_status' using errcode = '22023'; end if;
  return jsonb_build_object('at', now(), 'links', coalesce((
    select jsonb_agg(billing.plan_link_out(x) order by x.created_at desc, x.id)
      from (select l.* from billing.plan_links l
             where (p_status is null or billing.plan_link_status(l) = p_status) and (p_before is null or l.created_at < p_before)
             order by l.created_at desc, l.id limit least(greatest(coalesce(p_limit, 100), 1), 200)) x), '[]'::jsonb));
end $$;

create function public.admin_link_make(p_id uuid, p_name text, p_plan text, p_months int, p_days int)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare
  l billing.plan_links;
  who text := btrim(p_name);
  made boolean;
begin
  perform private.require_admin();
  if p_id is null then raise exception 'bad_id' using errcode = '22023'; end if;
  if who is null or char_length(who) not between 1 and 80 then raise exception 'bad_name' using errcode = '22023'; end if;
  if p_plan is null or p_plan not in ('home', 'family') then raise exception 'bad_plan' using errcode = '22023'; end if;
  if p_months is null or p_months not in (6, 12) then raise exception 'bad_months' using errcode = '22023'; end if;
  if p_days is null or p_days not in (7, 30) then raise exception 'bad_days' using errcode = '22023'; end if;
  insert into billing.plan_links (id, token_hash, name, plan, places, months, days, created_at, created_by, expires_at)
  values (p_id, billing.plan_link_hash(billing.plan_link_token(p_id)), who, p_plan,
          (select pl.places from billing.plans pl where pl.code = p_plan), p_months, p_days,
          now(), auth.uid(), now() + make_interval(days => p_days))
  on conflict (id) do nothing;
  made := found;
  select * into l from billing.plan_links where id = p_id;
  if not made and (l.created_by, l.name, l.plan, l.months, l.days) is distinct from (auth.uid(), who, p_plan, p_months, p_days) then
    raise exception 'bad_id' using errcode = '22023';
  end if;
  if made then
    perform private.admin_note('link_make', l.id, jsonb_build_object('plan', l.plan, 'places', l.places, 'months', l.months, 'days', l.days));
  end if;
  return jsonb_build_object('at', now(), 'links', jsonb_build_array(billing.plan_link_out(l, true)));
end $$;

create function public.admin_link_copy(p_id uuid)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links;
begin
  perform private.require_admin();
  select * into l from billing.plan_links where id = p_id;
  if not found then raise exception 'no_link' using errcode = '22023'; end if;
  if billing.plan_link_status(l) <> 'open' or billing.plan_link_hash(billing.plan_link_token(l.id)) <> l.token_hash then raise exception 'not_open' using errcode = '22023'; end if;
  perform private.admin_note('link_copy', l.id);
  return jsonb_build_object('at', now(), 'links', jsonb_build_array(billing.plan_link_out(l, true)));
end $$;

create function public.admin_link_cancel(p_id uuid)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links;
begin
  perform private.require_admin();
  select * into l from billing.plan_links where id = p_id for update;
  if not found then raise exception 'no_link' using errcode = '22023'; end if;
  if l.cancelled_at is null then
    if not (billing.plan_link_out(l)->>'can_cancel')::boolean then
      raise exception '%', case when l.claimed_at is null then 'expired' else 'started' end using errcode = '22023';
    end if;
    update billing.plan_links set cancelled_at = now(), cancelled_by = auth.uid(), cancel_reason = 'admin' where id = l.id returning * into l;
    perform private.admin_note('link_cancel', l.id, jsonb_build_object('claimed', l.claimed_at is not null));
  end if;
  return jsonb_build_object('at', now(), 'links', jsonb_build_array(billing.plan_link_out(l)));
end $$;

CREATE OR REPLACE FUNCTION billing.account_state(p_account uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  st billing.status;
  live boolean;
  next_retry timestamptz;
  fit text;
  plant_list jsonb;
  login_count int;
begin
  st := billing.account_status(p_account, p_at);
  if st is null then return null; end if;
  live := st.state in ('trialing', 'active', 'past_due');

  if st.state = 'past_due' then
    select min(st.past_due_since + make_interval(days => d)) into next_retry
      from unnest(st.retry_days) d where st.past_due_since + make_interval(days => d) > p_at;
  end if;

  -- the smallest plan that fits every linked plant; null when none does
  select p.code into fit from billing.plans p where p.places >= st.linked order by p.places limit 1;

  login_count := (select count(*) from plants.login_info l where l.account = p_account);

  select coalesce(jsonb_agg(jsonb_build_object(
           'plant', x.plant,
           'name', coalesce((select lp.plant_name from plants.list_info lp join plants.login_info l on l.id = lp.login
                              where l.account = p_account and lp.plant = x.plant and lp.plant_name is not null limit 1),
                            (select c.plant_name from plants.claim_info c where c.account = p_account and c.plant = x.plant),
                            -- a share removed (no claim left): the name it had
                            (select pu.plant_name from plants.user_plants pu where pu.user_id = (select ac.user_id from billing.accounts ac where ac.id = p_account)
                                and pu.plant_id = x.plant and pu.plant_name is not null limit 1),
                            (select lp.plant_name from plants.list_info lp join plants.login_info s on s.id = lp.login and s.kind = 'share'
                              where lp.plant = x.plant and lp.plant_name is not null limit 1)),
           'chosen', x.chosen,
           'locked', not x.chosen,
           'read_now', x.chosen and live and not st.must_choose and billing.has_route(p_account, x.plant, true)
                       and not (ps->>'deleting')::boolean,                                         -- 0277
           'needs_reconnect', billing.has_route(p_account, x.plant, false) and not billing.has_route(p_account, x.plant, true),
           'trial_used_elsewhere', pf.trial_used_at is not null and pf.trial_used_by is distinct from p_account,
           'delete_at', ps->'delete_at',
           'purged', ps->'purged',
           'deleting', ps->'deleting') order by x.plant), '[]'::jsonb)          -- 0277: deleting
    into plant_list
    from (select y.plant, exists (select 1 from billing.seats se where se.account = p_account and se.plant = y.plant
                                     and se.chosen_at <= p_at and (se.closed_at is null or se.closed_at > p_at)) as chosen
            from (select t.x from billing.linked_plants(p_account) t (x)
                  union
                  select se.plant from billing.seats se where se.account = p_account
                     and se.chosen_at <= p_at and (se.closed_at is null or se.closed_at > p_at)) y (plant)) x
    left join billing.plant_facts pf on pf.plant = x.plant
    cross join lateral billing.plant_state(x.plant, p_at) ps;

  return jsonb_build_object(
    'state', st.state,
    'plan', st.plan,
    'interval', st.interval,
    'amount_minor', st.amount_minor,
    'currency', st.currency,
    'places', st.places,
    'chosen', st.chosen,
    'linked', st.linked,
    'open', greatest(st.places - st.chosen, 0),
    'must_choose', st.must_choose,
    'trial_ends_at', st.trial_ends_at,
    'period_end', st.period_end,
    'cancel_at', st.cancel_at,
    'next_charge_at', case when st.state = 'active' and st.sub is not null and st.cancel_at is null then st.period_end
                           when st.state = 'past_due' then next_retry end,
    'next_retry_at', next_retry,
    'past_due_since', st.past_due_since,
    'plan_ends_at', st.plan_ends_at,
    'access_ended_at', st.access_ended_at,
    'may_add_login', case st.state when 'ended' then login_count = 0 and billing.plan_link_waiting(p_account)   -- 0346
                                   when 'none' then login_count = 0
                                   when 'trialing' then login_count = 0
                                   else true end,
    'may_choose', st.state in ('trialing', 'active') or (st.state = 'none' and st.linked > 0),
    'may_switch', st.state in ('trialing', 'active'),
    'fit_all_plan', fit,
    'plants', plant_list) || billing.money_state(p_account, p_at, st.state) || billing.renewal_state(p_account, p_at, st);
end $function$;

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
  update billing.accounts set version = version + 1 where id = p_account;
  perform billing.log_event(p_account, p_at, p_actor, case when is_new then 'link_login' else 'relink_login' end,
                            jsonb_build_object('state', st.state),
                            jsonb_build_object('login', l.id, 'plants', seen->'plants'));
  perform billing.plan_link_start(p_account, p_at);                                           -- 0346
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
  update billing.accounts set version = version + 1 where id = p_account;
  perform billing.log_event(p_account, p_at, p_actor, 'claim_plant', jsonb_build_object('state', st.state),
                            jsonb_build_object('plant', pid, 'name', p_name));
  perform billing.plan_link_start(p_account, p_at);                                           -- 0346
  return pid;
end $function$;

CREATE OR REPLACE FUNCTION public.api_account_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare acc uuid := billing.account_of(auth.uid());
begin
  -- a sign-up link's plan not started yet: its plants may have come since (0346)
  perform billing.plan_link_start(acc);
  return billing.screen_state(acc) || jsonb_build_object('plan_link', billing.plan_link_of(acc));
end $function$;

revoke all on function private.admin_actions_keep(), private.admin_note(text, uuid, jsonb), billing.plan_link_token(uuid), billing.plan_link_hash(text),
  billing.plan_link_find(text, boolean),
  billing.plan_link_status(billing.plan_links, timestamptz), billing.plan_link_out(billing.plan_links, boolean),
  billing.plan_link_waiting(uuid), billing.plan_link_of(uuid), billing.ever_paid(uuid), billing.plan_link_start(uuid, timestamptz),
  billing.plan_link_forget() from public, anon, authenticated, service_role;
revoke all on function public.api_plan_link(text), public.api_plan_link_claim(text), public.admin_links(text, int, timestamptz),
  public.admin_link_make(uuid, text, text, int, int), public.admin_link_copy(uuid), public.admin_link_cancel(uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.api_plan_link(text) to anon, authenticated;
grant execute on function public.api_plan_link_claim(text), public.admin_links(text, int, timestamptz),
  public.admin_link_make(uuid, text, text, int, int), public.admin_link_copy(uuid), public.admin_link_cancel(uuid) to authenticated;

commit;
