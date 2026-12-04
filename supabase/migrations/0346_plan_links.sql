-- SOLAR-768: sign-up links. A link gives one person a chosen plan for a chosen time; the time starts
-- when they link an inverter. The plan itself is given by billing.given_plan, nothing else.
--
-- The token is never stored. It is HMAC-SHA256(key in Vault, link id), so the admin page can copy it
-- again; the table holds its SHA-256 for the lookup. 256 bits: not guessable, so reading one link
-- (api_plan_link) has no limit; a signed-in claim has 10 wrong tries an hour all the same.
--
-- Locks: the account, then the link. An admin's cancel takes the link only.

begin;
set local lock_timeout = '5s';   -- a busy table: fails cleanly and is run again, nobody queues behind it

-- the key the tokens are made with; a new key ends every open link (plan_link_find)
select vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'plan_link_key', 'sign-up link tokens (SOLAR-768)')
 where not exists (select 1 from vault.secrets where name = 'plan_link_key');

create table billing.plan_links (
  id            uuid primary key,                        -- the page's own, so a double tap makes one
  token_hash    bytea not null unique,
  name          text check (char_length(btrim(name)) between 1 and 80),   -- null: cleared (account deleted, or unused for 90 days after its end)
  plan          text not null references billing.plans (code),
  places        int  not null check (places > 0),         -- as it was when made
  months        int  not null check (months in (3, 6, 12)),
  days          int  not null check (days in (7, 30)),
  created_at    timestamptz not null,
  created_by    uuid not null,
  expires_at    timestamptz not null,                    -- claimed by then
  lapsed_at     timestamptz,                             -- claimed, no inverter by then: the claim is over
  told_at       timestamptz,                             -- and its owner was told, once
  claimed_at    timestamptz,
  link_by       timestamptz,                             -- claimed: an inverter linked by then, 30 days on, the end of that day
  claimed_by    uuid references billing.accounts (id) on delete set null,
  linked_plants bigint[],                                -- inverters' plants linked in time and still there: it starts after the end too
  started_at    timestamptz,
  grant_id      uuid references billing.grants (id) on delete set null,
  start_error   text,                                    -- why a claimed one could not start yet
  made_from     uuid,                                    -- made again from that one
  cancelled_at  timestamptz,
  cancelled_by  uuid,
  cancel_reason text check (cancel_reason in ('admin', 'paid', 'given')),
  check (expires_at > created_at),
  check (claimed_by is null or claimed_at is not null),
  check ((claimed_at is null) = (link_by is null)),
  check (started_at is null or claimed_at is not null),
  check (cancelled_at is null or started_at is null),
  check (lapsed_at is null or (claimed_at is not null and started_at is null and cancelled_at is null)),
  check (told_at is null or lapsed_at is not null),
  check ((cancelled_at is null) = (cancel_reason is null)),
  check ((cancel_reason = 'admin') = (cancelled_by is not null))
);
create unique index plan_links_one_waiting on billing.plan_links (claimed_by)
  where claimed_by is not null and started_at is null and cancelled_at is null and lapsed_at is null;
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

-- the clock, not the transaction's start: a call may have waited for a lock past the end
-- What an email sign-up carries in the user's own data, so it works where the email is opened: the link's id and
-- a seal over it and the address. It opens for an account with that address only, and is no link itself.
create function billing.plan_link_seal(p_id uuid, p_email text)
returns text language plpgsql stable security definer set search_path = '' as $$
declare k text := (select decrypted_secret from vault.decrypted_secrets where name = 'plan_link_key');
begin
  if coalesce(k, '') = '' then raise exception 'plan_link_key is missing'; end if;
  return p_id || '.' || translate(encode(extensions.hmac('seal|' || p_id || '|' || lower(btrim(p_email)), k, 'sha256'), 'base64'), '+/=', '-_');
end $$;
-- the link's token for the user a seal was made for; else null
create function billing.plan_link_unseal(p_sealed text, p_user uuid)
returns text language plpgsql stable security definer set search_path = '' as $$
declare id uuid;
begin
  if octet_length(p_sealed) <> 80 or p_sealed !~ '^[0-9a-f-]{36}\.[A-Za-z0-9_-]{43}$' then return null; end if;
  begin id := left(p_sealed, 36)::uuid; exception when others then return null; end;
  if billing.plan_link_seal(id, (select u.email from auth.users u where u.id = p_user and u.email_confirmed_at is not null)) is distinct from p_sealed then return null; end if;
  return billing.plan_link_token(id);
end $$;

create function billing.plan_link_status(p_link billing.plan_links, p_at timestamptz default clock_timestamp())
returns text language sql stable security definer set search_path = '' as $$
  select case when (p_link).cancelled_at is not null then 'cancelled'
              when (p_link).started_at is not null then 'used'
              when (p_link).claimed_at is not null and (p_link).link_by <= p_at and (p_link).linked_plants is null then 'expired'
              when (p_link).claimed_at is not null then 'used'
              when (p_link).expires_at <= p_at then 'expired'
              -- made with a key since replaced: it opens nothing
              when billing.plan_link_hash(billing.plan_link_token((p_link).id)) <> (p_link).token_hash then 'expired'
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
    'expires_at', p_link.expires_at, 'link_by', p_link.link_by, 'made_from', p_link.made_from,
    'used_at', p_link.claimed_at,
    'used_by', (select u.email from billing.accounts a join auth.users u on u.id = a.user_id where a.id = p_link.claimed_by),
    'starts_at', p_link.started_at, 'ends_at', g.ends_at,
    'cancelled_at', p_link.cancelled_at, 'cancelled_by', (select u.email from auth.users u where u.id = p_link.cancelled_by),
    'cancel_reason', p_link.cancel_reason,
    'can_copy', st = 'open', 'can_cancel', st = 'open' or coalesce(stage = 'waiting', false),
    'can_make_again', st in ('cancelled', 'expired'),
    'url', case when p_url and st = 'open'
                then 'https://app.princesolarhub.co.za/?signup#plan=' || billing.plan_link_token(p_link.id) end);
end $$;

-- ---- the owner's side ----
create function billing.plan_link_waiting(p_account uuid)
returns boolean language sql volatile set search_path = '' as $$
  select exists (select 1 from billing.plan_links l
                  where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null and l.lapsed_at is null
                    and (l.link_by > clock_timestamp() or l.linked_plants is not null))
$$;

create function billing.plan_link_of(p_account uuid)
returns jsonb language sql volatile set search_path = '' as $$
  select jsonb_build_object('plan', l.plan, 'plan_name', pl.name, 'places', l.places, 'months', l.months, 'by', l.link_by)
    from billing.plan_links l join billing.plans pl on pl.code = l.plan
   where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null and l.lapsed_at is null
     and (l.link_by > clock_timestamp() or l.linked_plants is not null)
$$;

-- Which plants were linked in time and still are: until the end, what is linked now; after it, only what is
-- left of that. Called where an inverter comes or goes (linked, found or lost by a poll, login or share let go);
-- the caller holds the account.
create function billing.plan_link_seen(p_account uuid)
returns void language sql security definer set search_path = '' as $$
  update billing.plan_links l
     set linked_plants = n.left_of,
         -- held past its end by an inverter that is gone now: over from now
         lapsed_at = case when n.left_of is null and l.link_by <= clock_timestamp() then clock_timestamp() end
    from (select o.id, (select array_agg(x order by x) from billing.linked_plants(p_account) x
                         where o.link_by > clock_timestamp() or x = any (o.linked_plants)) as left_of
            from billing.plan_links o where o.claimed_by = p_account) n
   where n.id = l.id and l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null and l.lapsed_at is null
     and (l.link_by > clock_timestamp() or l.linked_plants is not null)
$$;

-- A claim past its end is over: marked so the account is free for another link. The caller holds the account.
create function billing.plan_link_lapse(p_account uuid, p_at timestamptz default clock_timestamp())
returns void language sql security definer set search_path = '' as $$
  update billing.plan_links set lapsed_at = link_by, start_error = null
   where claimed_by = p_account and started_at is null and cancelled_at is null and lapsed_at is null and linked_plants is null and link_by <= p_at
$$;

-- the owner's claim ended and they have not been told: said once, then as with no link. Nothing to say to
-- someone with another link or a plan since
create function billing.plan_link_over(p_account uuid)
returns boolean language sql volatile set search_path = billing, pg_temp as $$
  select exists (select 1 from billing.plan_links l where l.claimed_by = p_account and l.started_at is null and l.cancelled_at is null
                    and l.told_at is null and l.linked_plants is null and l.link_by <= clock_timestamp()
                    -- not months later, after a plan they had meanwhile
                    and coalesce(l.lapsed_at, l.link_by) > clock_timestamp() - interval '30 days')
     and not billing.try_open(p_account)                  -- a payment may still be answered: it decides what is said
     and not billing.plan_link_waiting(p_account)
     and (billing.account_status(p_account, now())).state not in ('active', 'past_due')
$$;
create function billing.plan_link_told(p_account uuid)
returns void language plpgsql security definer set search_path = billing, pg_temp as $$
begin
  perform billing.lock_account(p_account);
  if billing.try_open(p_account) then return; end if;      -- the payment decides what is said
  perform billing.plan_link_lapse(p_account);
  update billing.plan_links set told_at = clock_timestamp() where claimed_by = p_account and lapsed_at is not null and told_at is null;
end $$;
-- the app shows it and says so: reading the account alone never uses it up
create function public.api_plan_link_told()
returns void language plpgsql security definer set search_path = billing, pg_temp as $$
begin
  perform billing.plan_link_told(billing.account_of(auth.uid()));
end $$;

-- a plan of theirs was ever paid for: a paid bill (not the card check), or a plan row past its first
-- charge (a booked one not charged yet starts and ends on the same instant)
create function billing.ever_paid(p_account uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from billing.invoices i where i.account = p_account and i.status = 'paid' and i.kind is distinct from 'card_check')
      or exists (select 1 from billing.old_references o where o.account = p_account and o.status = 'paid' and o.kind is distinct from 'card_check')
      or exists (select 1 from billing.subscriptions s where s.account = p_account and s.started_at < s.period_end)
$$;

-- The claimed plan starts once an inverter is linked. Called where one is linked and where the app
-- reads the account, so one that could not start yet does later. Never fails the caller.
create function billing.plan_link_start(p_account uuid, p_at timestamptz default now(), p_linking boolean default false)
returns boolean language plpgsql security definer set search_path = billing, pg_temp as $$
declare
  l billing.plan_links;
  given jsonb;
begin
  if not billing.plan_link_waiting(p_account) then return false; end if;
  perform billing.lock_account(p_account);
  perform billing.plan_link_seen(p_account);
  select * into l from billing.plan_links
   where claimed_by = p_account and started_at is null and cancelled_at is null and lapsed_at is null for update;
  if not found then return false; end if;
  -- under both locks, by the clock: linked after the end starts nothing
  if l.link_by <= clock_timestamp() and l.linked_plants is null then return false; end if;
  -- bought one before linking: that is what they have
  if billing.ever_paid(p_account) then
    perform billing.plan_link_end(p_account, p_at, 'paid');
    return false;
  end if;
  if l.linked_plants is null then return false; end if;
  -- inside a link, plants are locked already: giving would lock the chosen ones out of order. The
  -- account is read right after, and that starts it
  if p_linking and exists (select 1 from billing.seats se where se.account = p_account and se.closed_at is null) then return false; end if;
  begin
    given := billing.given_plan(p_account, 'give', billing.given_end(p_account, l.months, p_at), l.places,
                                'sign-up link', false, p_at, 'plan_link');
  exception when deadlock_detected or serialization_failure or lock_not_available then
    raise;                                                   -- tried again by whoever called
  when others then
    -- kept for the admin page (why_waiting); the app and the link go on without it
    update billing.plan_links set start_error = sqlerrm where id = l.id and start_error is distinct from sqlerrm;
    if sqlstate <> '22023' then raise warning 'plan link % not started: %', l.id, sqlerrm; end if;
    return false;
  end;
  update billing.plan_links set started_at = p_at, grant_id = (given->>'grant')::uuid, start_error = null where id = l.id;
  return true;
end $$;

-- the name on a link nobody used goes 90 days after it was cancelled or ran out (its daily job)
-- and the claims past their end are marked, whoever never comes back
create function billing.plan_link_names_trim(p_at timestamptz default now())
returns int language plpgsql security definer set search_path = billing, pg_temp as $$
declare n int; ids uuid[];
begin
  if not private.jobs_on() then return 0; end if;   -- a restored copy changes nothing (0339)
  -- one anyone holds is left for tomorrow, so this job never waits for a row and can't be part of a deadlock.
  -- Every other that changes more than one link holds its account, and changes that account's only
  ids := array(
    select id from billing.plan_links
     where started_at is null
       and ((claimed_at is not null and cancelled_at is null and lapsed_at is null and linked_plants is null and link_by <= clock_timestamp())
            or (name is not null and (cancelled_at < p_at - interval '90 days'
                                      or cancelled_at is null and linked_plants is null and coalesce(lapsed_at, link_by, expires_at) < p_at - interval '90 days')))
     order by id for update skip locked);
  update billing.plan_links set lapsed_at = link_by, start_error = null
   where id = any (ids) and claimed_at is not null and cancelled_at is null and lapsed_at is null and linked_plants is null and link_by <= clock_timestamp();
  -- (linked in time and still to start: kept)
  update billing.plan_links set name = null
   where id = any (ids) and name is not null
     and (cancelled_at < p_at - interval '90 days'
          or cancelled_at is null and linked_plants is null and coalesce(lapsed_at, link_by, expires_at) < p_at - interval '90 days');
  get diagnostics n = row_count;
  return n;
end $$;

-- a claimed link ends without starting: they paid first, or were given a plan by hand. One past its end is
-- over, not this. The caller holds the account.
-- p_at: when they paid, though we may be told later, after the end.
create function billing.plan_link_end(p_account uuid, p_at timestamptz, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare l uuid;
begin
  perform billing.plan_link_lapse(p_account, case when p_reason = 'paid' then p_at else clock_timestamp() end);
  for l in
    update billing.plan_links set cancelled_at = p_at, cancel_reason = p_reason, start_error = null, lapsed_at = null, told_at = null
     where claimed_by = p_account and started_at is null and cancelled_at is null
       and (lapsed_at is null or (p_reason = 'paid' and claimed_at <= p_at and lapsed_at > p_at))
    returning id loop
    perform billing.log_event(p_account, p_at, 'system', 'plan_link_end', null, jsonb_build_object('link', l), p_reason);
    if p_reason = 'given' and exists (select 1 from private.admins a where a.user_id = auth.uid()) then
      perform private.admin_note('link_end_given', l);
    end if;
  end loop;
  -- a plan starts: a claim that ran out before is not told after it
  update billing.plan_links set told_at = clock_timestamp() where claimed_by = p_account and lapsed_at is not null and told_at is null;
end $$;

-- the person's name goes with their account
create function billing.plan_link_forget()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update billing.plan_links set name = null, claimed_by = null
   where id in (select id from billing.plan_links where claimed_by = old.id
                   or grant_id in (select g.id from billing.grants g where g.account = old.id) order by id for update)
     and claimed_by = old.id;
  return old;
end $$;
create trigger accounts_plan_link_forget before delete on billing.accounts
  for each row execute function billing.plan_link_forget();

-- Why this account may not use an open link, or null. Reads only: what the giving itself would refuse
-- is asked of it (a dry run).
create function billing.plan_link_refusal(p_account uuid, p_link billing.plan_links)
returns text language plpgsql stable security definer set search_path = billing, pg_temp as $$
begin
  if billing.ever_paid(p_account) then return 'paid'; end if;
  if exists (select 1 from billing.grants g where g.account = p_account and (g.ends_at is null or g.ends_at > now())) then return 'has_plan'; end if;
  if billing.plan_link_waiting(p_account) then return 'has_link'; end if;
  perform billing.given_plan(p_account, 'give', billing.given_end(p_account, p_link.months), p_link.places, 'sign-up link', true,
    p_actor => 'plan_link');                -- more plants chosen than it gives: they are asked to choose after (must_choose)
  return null;
exception when sqlstate '22023' then
  return case when sqlerrm = 'a payment is in progress' then 'payment_open'
              when sqlerrm = 'a paid plan is running' then 'has_plan'     -- booked, its first charge not paid
              else 'refused' end;
end $$;

-- what a link gives and whether it still works, for the screen it opens (signed out too)
-- by POST only (the API would take a GET too): a token is not put in a logged address
create function public.api_plan_link(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links; acc uuid; st text;
begin
  if current_setting('request.method', true) in ('GET', 'HEAD') then raise exception 'post only' using errcode = 'PT405'; end if;
  l := billing.plan_link_find(p_token);
  if l.id is null then return jsonb_build_object('status', 'unknown'); end if;
  st := billing.plan_link_status(l);
  if auth.uid() is not null then acc := billing.account_of(auth.uid(), false); end if;
  -- theirs, its time over and a payment not answered yet: nothing said (plan_link_over)
  if st = 'expired' and l.claimed_by = acc and billing.try_open(acc) then st := 'used'; end if;
  return jsonb_build_object('status', st, 'plan', l.plan,
    -- signed in: theirs already, or why it can't be used on this account
    'mine', case when acc is null then null when l.claimed_by = acc then 'yours'
                 when st = 'open' then billing.plan_link_refusal(acc, l) end,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan),
    'places', l.places, 'months', l.months, 'expires_at', l.expires_at);
end $$;

-- for an email sign-up: what it carries instead of the token; null when the link no longer works
create function public.api_plan_link_seal(p_token text, p_email text)
returns text language plpgsql volatile security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links;
begin
  if current_setting('request.method', true) in ('GET', 'HEAD') then raise exception 'post only' using errcode = 'PT405'; end if;
  if p_email is null or char_length(p_email) not between 3 and 320 then return null; end if;
  l := billing.plan_link_find(p_token);
  if l.id is null or billing.plan_link_status(l) <> 'open' then return null; end if;
  return billing.plan_link_seal(l.id, p_email);
end $$;

-- Claims it for the signed-in account. Every answer is a result, never an error: a wrong try is kept.
-- claimed, yours; unknown, used, cancelled, expired: no plan on this link; paid, has_plan, has_link,
-- payment_open, refused, too_many_tries: not this account now, the link is not spent.
-- p_user: the account the screen named. Signed in as another by now: nothing is spent or cleared (other_account).
create function public.api_plan_link_claim(p_token text, p_user uuid)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare
  uid uuid := auth.uid();
  acc uuid;
  l billing.plan_links;
  r text;
begin
  if uid is not null and p_user is distinct from uid then return jsonb_build_object('result', 'other_account'); end if;
  acc := billing.account_of(uid);          -- 42501 when signed out
  perform pg_advisory_xact_lock_shared(3, 0);
  perform billing.lock_account(acc);
  delete from private.plan_link_misses where user_id = uid and at < now() - interval '1 hour';
  if (select count(*) from private.plan_link_misses where user_id = uid) >= 10 then
    return jsonb_build_object('result', 'too_many_tries');
  end if;
  l := billing.plan_link_find(case when p_token like '%.%' then billing.plan_link_unseal(p_token, uid) else p_token end, true);
  if l.id is null then
    insert into private.plan_link_misses (user_id) values (uid);
    r := 'unknown';
  elsif l.cancelled_at is not null then r := 'cancelled';
  elsif billing.plan_link_status(l) = 'expired' and l.claimed_by = acc and billing.try_open(acc) then r := 'payment_open';
  elsif billing.plan_link_status(l) = 'expired' then r := 'expired';    -- it may have waited for another claim
  elsif l.claimed_by = acc then r := 'yours';
  elsif l.claimed_at is not null then r := 'used';
  else r := billing.plan_link_refusal(acc, l);     -- null: none
  end if;
  if r is null then
    -- only now: held with another's link, two claims could wait on each other
    perform billing.plan_link_lapse(acc);
    update billing.plan_links set claimed_at = now(), claimed_by = acc,
           -- the end of that day on the owner's clock, so "by 3 January" is all of 3 January
           link_by = (select (date_trunc('day', (now() + interval '30 days') at time zone z) + interval '1 day') at time zone z - interval '1 second'
                        from (select coalesce(a.time_zone, m.default_time_zone) as z from billing.accounts a
                                join billing.markets m on m.code = a.market where a.id = acc) t)
     where id = l.id;
    perform billing.log_event(acc, now(), 'owner', 'plan_link_claim', null,
      jsonb_build_object('link', l.id, 'plan', l.plan, 'places', l.places, 'months', l.months));
    perform billing.plan_link_start(acc);
    r := 'claimed';
  end if;
  -- what the sign-up carried is done with once its own link is answered for good; another link's stays
  if r <> 'payment_open' then
    update auth.users set raw_user_meta_data = raw_user_meta_data - 'plan_link'
     where id = uid and (raw_user_meta_data->>'plan_link' = p_token or left(raw_user_meta_data->>'plan_link', 36) = l.id::text);
  end if;
  if l.id is null then return jsonb_build_object('result', r); end if;
  select * into l from billing.plan_links where id = l.id;
  return jsonb_build_object('result', r, 'plan', l.plan,
    'plan_name', (select pl.name from billing.plans pl where pl.code = l.plan), 'places', l.places, 'months', l.months)
    || case when r in ('claimed', 'yours') then jsonb_build_object('started', l.started_at is not null, 'by', l.link_by,
         'time_zone', (select coalesce(a.time_zone, m.default_time_zone) from billing.accounts a join billing.markets m on m.code = a.market where a.id = acc),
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

-- the one way a link is made: a new one, or again from one that ended
create function billing.plan_link_make(p_id uuid, p_name text, p_plan text, p_months int, p_days int, p_from uuid default null)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare
  l billing.plan_links;
  who text := btrim(p_name);
  made boolean;
begin
  if p_id is null then raise exception 'bad_id' using errcode = '22023'; end if;
  if who is null or char_length(who) not between 1 and 80 then raise exception 'bad_name' using errcode = '22023'; end if;
  if p_plan is null or p_plan not in ('home', 'family') then raise exception 'bad_plan' using errcode = '22023'; end if;
  if p_months is null or p_months not in (3, 6, 12) then raise exception 'bad_months' using errcode = '22023'; end if;
  if p_days is null or p_days not in (7, 30) then raise exception 'bad_days' using errcode = '22023'; end if;
  insert into billing.plan_links (id, token_hash, name, plan, places, months, days, created_at, created_by, expires_at, made_from)
  values (p_id, billing.plan_link_hash(billing.plan_link_token(p_id)), who, p_plan,
          (select pl.places from billing.plans pl where pl.code = p_plan), p_months, p_days,
          now(), auth.uid(), now() + make_interval(days => p_days), p_from)
  on conflict (id) do nothing;
  made := found;
  select * into l from billing.plan_links where id = p_id;
  if not made and (l.created_by, l.name, l.plan, l.months, l.days, l.made_from) is distinct from (auth.uid(), who, p_plan, p_months, p_days, p_from) then
    raise exception 'bad_id' using errcode = '22023';
  end if;
  if made then
    perform private.admin_note(case when p_from is null then 'link_make' else 'link_again' end, l.id,
      jsonb_build_object('plan', l.plan, 'places', l.places, 'months', l.months, 'days', l.days)
      || case when p_from is null then '{}' else jsonb_build_object('from', p_from) end);
  end if;
  return jsonb_build_object('at', now(), 'links', jsonb_build_array(billing.plan_link_out(l, true)));
end $$;

create function public.admin_link_make(p_id uuid, p_name text, p_plan text, p_months int, p_days int)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
begin
  perform private.require_admin();
  return billing.plan_link_make(p_id, p_name, p_plan, p_months, p_days);
end $$;

-- The same again: a new link and token from one cancelled or expired. p_name only when its name was cleared.
create function public.admin_link_again(p_id uuid, p_from uuid, p_name text default null)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links;
begin
  perform private.require_admin();
  select * into l from billing.plan_links where id = p_from;
  if not found then raise exception 'no_link' using errcode = '22023'; end if;
  if billing.plan_link_status(l) not in ('cancelled', 'expired') then raise exception 'not_ended' using errcode = '22023'; end if;
  if l.name is null and p_name is null then raise exception 'no_name' using errcode = '22023'; end if;
  return billing.plan_link_make(p_id, coalesce(l.name, p_name), l.plan, l.months, l.days, l.id);
end $$;

create function public.admin_link_copy(p_id uuid)
returns jsonb language plpgsql security definer set search_path = billing, pg_temp as $$
declare l billing.plan_links;
begin
  perform private.require_admin();
  select * into l from billing.plan_links where id = p_id;
  if not found then raise exception 'no_link' using errcode = '22023'; end if;
  if billing.plan_link_status(l) <> 'open' then raise exception 'not_open' using errcode = '22023'; end if;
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
      raise exception '%', case when billing.plan_link_status(l) = 'expired' then 'expired' else 'started' end using errcode = '22023';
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
  update billing.accounts set version = version + 1 where id = p_account;
  perform billing.log_event(p_account, p_at, p_actor, 'claim_plant', jsonb_build_object('state', st.state),
                            jsonb_build_object('plant', pid, 'name', p_name));
  perform billing.plan_link_start(p_account, p_at, true);                                        -- 0346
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
  return billing.screen_state(acc) || jsonb_build_object('plan_link', billing.plan_link_of(acc), 'plan_link_over', billing.plan_link_over(acc));
end $function$;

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

CREATE OR REPLACE FUNCTION public.api_choose_plants(p_plants bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare acc uuid := billing.account_of(auth.uid());
begin
  -- 0346: a sign-up link's plan first, not the free week. Every plant this call locks, once and in order, before
  -- the start locks the chosen ones
  if billing.plan_link_waiting(acc) then
    perform billing.lock_account(acc);
    perform billing.lock_plants(coalesce(p_plants, '{}') || array(select plant from billing.seats where account = acc and closed_at is null));
    perform billing.plan_link_start(acc);
  end if;
  perform billing.set_chosen_plants(acc, p_plants);
  return billing.screen_state(acc);
end $function$;

CREATE OR REPLACE FUNCTION private.schedule_jobs()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_temp'
AS $function$
declare j record;
begin
  -- pg_cron keys a job by name and user: run as anyone else, every job would be made twice
  if current_user <> 'postgres' then
    raise exception 'run private.schedule_jobs() as postgres, not %', current_user using errcode = '42501';
  end if;
  -- Off :00 and :30 (SOLAR-711): the edge platform is crowded at round minutes, and the reader's
  -- minute starts there. Every-minute jobs stay; jobs every 5 or 15 minutes, hourly or daily, don't
  -- start on a multiple of 5.
  for j in select * from (values
    ('agg-minute-rollup',    '40 4 * * *',         $c$select private.agg_minute_rollup(31)$c$),
    ('alerts',               '* * * * *',          $c$select private.alerts_minute()$c$),
    ('plant-check',          '* * * * *',          $c$select private.plant_checks()$c$),
    ('plant-now',            '* * * * *',          $c$call plants.now_due_run()$c$),
    ('plant-sync',           '* * * * *',          $c$select private.call_fn('plant-jobs', '{"task":"sync"}', 55000)$c$),
    ('temps',                '* * * * *',          $c$select private.call_fn('history', '{"task":"temps"}', 55000)$c$),
    ('billing-delete',       '4-59/5 * * * *',     $c$select billing.delete_due()$c$),
    -- every 3 minutes, 04:01-05:58 UTC (40 calls; was 24 every 5): at 5-10 s a charge one call starts
    -- about 175, so 5,000 due renewals fit one window. 3 minutes, not 2: a call ends inside 150 s, so
    -- two never overlap (SOLAR-719). Its last start is billing.next_run_at's 05:58.
    ('billing-run',          '1-58/3 4-5 * * *',   $c$select private.call_fn('billing/run', '{}', 120000)$c$),
    -- error emails to admin@ by the 28 Nov rules (SOLAR-682), sent directly, not through the owner queue
    ('error-mail',           '* * * * *',          $c$select private.call_fn('error-alert', '{}', 55000)$c$),
    ('ensure-partitions',    '7 3 * * *',          $c$select private.ensure_partitions()$c$),
    ('history',              '* * * * *',          $c$select private.call_fn('history', jsonb_build_object('task', 'queue', 'shard', s.shard, 'shards', s.shards), 60000) from history.shards() s$c$),
    ('history-check',        '6 4,10,16,22 * * *', $c$select private.call_fn('history', '{"task":"check"}', 60000)$c$),
    -- SOLAR-715: each finished day's figures, and the first fill of every past day; off the reader's :00 and :30 (SOLAR-711)
    ('day-energy',           '2-27/5,32-57/5 * * * *', $c$select plants.day_energy_run(300)$c$),
    ('history-totals',       '15 2 * * *',         $c$select history.totals_queue()$c$),
    ('history-trim',         '20 3 * * *',         $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$),
    ('grid-off',             '10 4 * * *',         $c$select private.grid_off_update_all()$c$),
    ('history-delete',       '* * * * *',          $c$call private.history_delete_run()$c$),
    ('history-delete-slow',  '7-59/15 * * * *',    $c$call private.history_delete_check()$c$),
    -- 30 s past its minute: on the reader's seconds it held the reader's groups about 10 s (SOLAR-690)
    ('job-check',            '2-59/5 * * * *',     $c$select pg_sleep(30); select private.call_fn('job-check', '{}', 30000)$c$),
    ('reader-watch',         '* * * * *',          $c$call private.reader_watch_minute()$c$),
    ('notify-email',         '* * * * *',          $c$select private.call_fn('notify-email', '{}', 55000)$c$),
    ('notify-push',          '* * * * *',          $c$select private.call_fn('notify-push', '{}', 55000)$c$),
    ('purge-cron-log',       '45 4 * * *',         $c$delete from cron.job_run_details where end_time < now() - make_interval(days => 7)$c$),
    -- SOLAR-757: error reports over 364 days
    ('client-errors-trim', '48 4 * * *',         $c$call private.client_errors_trim()$c$),
    -- SOLAR-768: names on links never used, 90 days after their end
    ('plan-link-names',     '51 4 * * *',         $c$select billing.plan_link_names_trim()$c$),
    ('rollup-old-days',      '1-59/5 5-7 * * *',   $c$call private.rollup_old_days(31)$c$),
    -- the next minute's calls at 50 s, ahead of the round-minute crowd (SOLAR-711)
    ('reader',               '* * * * *',          $c$call private.reader_call_minute()$c$)
  ) t(name, sched, cmd) loop
    perform cron.schedule(j.name, j.sched, j.cmd);   -- by name: an existing job is updated in place
  end loop;
  -- the names before SOLAR-681 R16: gone, so no job runs twice
  perform cron.unschedule(jobname) from cron.job where jobname in ('sunsynk-poll', 'sunsynk-recover', 'sunsynk-plant-energy');
end $function$;

CREATE OR REPLACE FUNCTION billing.apply_purchase(p_inv billing.invoices, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  m billing.markets;
  sid uuid;
  day int;
  pe timestamptz;
  had bigint[];
  restart boolean;
  old billing.subscriptions;
  tz text;
begin
  select mk.* into m from billing.markets mk join billing.accounts a on a.market = mk.code where a.id = p_inv.account;
  tz := coalesce((select a.time_zone from billing.accounts a where a.id = p_inv.account), m.default_time_zone);
  restart := (billing.account_status(p_inv.account, p_at)).state = 'ended';
  old := billing.live_sub(p_inv.account);
  if old.id is not null then
    if old.cancel_at_period_end and old.period_end <= p_at then
      perform billing.end_sub(old.id, old.period_end, 'cancelled', p_at, 'paystack', false);
    else
      perform billing.end_sub(old.id, coalesce(billing.past_due_cutoff(old.past_due_since, m.retry_days, tz), p_at),
                              'unpaid', p_at, 'paystack', false);
    end if;
  end if;
  day := extract(day from p_at at time zone m.default_time_zone)::int;
  pe := billing.add_period(p_at, p_inv.interval, day, m.default_time_zone);
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor,
                                     extra_places, offer, status, started_at, billing_day, period_start, period_end)
  values (p_inv.account, p_inv.price, p_inv.plan, p_inv.currency, p_inv.interval, p_inv.plan_amount_minor,
          p_inv.extra_place_minor, p_inv.extra_places, p_inv.offer, 'active', p_at, day, p_at, pe)
  returning id into sid;
  update billing.invoices set subscription = sid, period_start = p_at, period_end = pe where id = p_inv.id;
  -- paying in the free week ends the week and starts billing that day
  update billing.accounts set trial_ends_at = least(trial_ends_at, p_at)
   where id = p_inv.account and trial_started_at is not null;
  had := array(select plant from billing.seats where account = p_inv.account and closed_at is null);
  perform billing.lock_plants(p_inv.plants || had);
  perform billing.write_seats(p_inv.account, p_inv.plants, p_at);
  -- a drop booked on a plan that ended unpaid or cancelled is not the new plan's
  update billing.seats set drop_at_period_end = false where account = p_inv.account and closed_at is null and drop_at_period_end;
  perform billing.plan_link_end(p_inv.account, p_at, 'paid');       -- 0346
  if restart then
    perform billing.request_history(p_inv.account, array(select x from unnest(p_inv.plants) x where x = any (had)), p_at, false, 'restart');
  end if;
end $function$;

CREATE OR REPLACE FUNCTION plants.list_seen(p_login uuid, p_plants jsonb, p_at timestamp with time zone DEFAULT now(), p_mode text DEFAULT 'sync'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  l plants.logins;
  listed jsonb;
  ids bigint[];
  old_live bigint[];
  gone bigint[] := '{}';
  back bigint[] := '{}';
  after_min int := coalesce((select c.value::int from public.app_config c where c.key = 'PLANT_GONE_AFTER_MIN'), 50);
  now_s bigint := extract(epoch from p_at)::bigint;
  g record;
  acc uuid;
begin
  if p_mode not in ('sync', 'relink') then raise exception 'list_seen: mode %', p_mode using errcode = '22023'; end if;
  perform pg_advisory_xact_lock_shared(3, 0);   -- waits for a billing run (SOLAR-438)
  perform pg_advisory_xact_lock(1, hashtext(p_login::text));
  select * into l from plants.logins where id = p_login;
  if not found or l.status = 'disabled' then return null; end if;
  if l.account is not null then perform billing.lock_account(l.account); end if;
  if l.kind = 'share' then
    -- only plants already ours (claimed ones have rows): no plant is made for an unclaimed share
    listed := coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'vendor_id', p.vendor_id, 'name', e->>'name'))
                          from jsonb_array_elements(coalesce(p_plants, '[]'::jsonb)) e
                          join plants.plants p on p.brand = l.brand and p.vendor_id = coalesce(e->>'vendor_id', e->>'id')), '[]'::jsonb);
  else
    listed := plants.list_ids(l.brand, p_plants);
  end if;
  ids := array(select (x->>'id')::bigint from jsonb_array_elements(listed) x order by 1);
  old_live := array(select lp.plant from plants.login_plants lp where lp.login = l.id and lp.gone_at is null order by 1);
  -- the share login: every account holding a claim on its plants, in id order, before the plants
  -- (billing.run's order: a released claim must not lock its account after a plant)
  if l.kind = 'share' then
    perform 1 from billing.accounts a
     where a.id in (select c.account from plants.claims c join plants.login_plants lp on lp.plant = c.plant
                     where lp.login = l.id and lp.gone_at is null)
     order by a.id for update;
  end if;
  perform billing.lock_plants(ids || old_live);

  if l.kind = 'login' then
    insert into plants.login_plants as lp (login, plant, plant_name, last_seen_at, linked_at)
    select l.id, (x->>'id')::bigint, x->>'name', p_at, p_at from jsonb_array_elements(listed) x
    on conflict (login, plant) do update set plant_name = coalesce(excluded.plant_name, lp.plant_name),
                                             last_seen_at = excluded.last_seen_at, gone_at = null, missing_since = null;
  else
    -- the share login: only claimed plants have rows (plants.claim makes them)
    update plants.login_plants lp set last_seen_at = p_at, missing_since = null
     where lp.login = l.id and lp.gone_at is null and lp.plant = any (ids);
  end if;
  back := array(select x from unnest(ids) x where x <> all (old_live)
                  and exists (select 1 from plants.login_plants lp where lp.login = l.id and lp.plant = x and lp.gone_at is null));

  if p_mode = 'relink' then
    with x as (update plants.login_plants lp set gone_at = p_at
                where lp.login = l.id and lp.gone_at is null and lp.plant <> all (ids) returning lp.plant)
    select coalesce(array_agg(plant order by plant), '{}') into gone from x;
  else
    with x as (update plants.login_plants lp set gone_at = p_at
                where lp.login = l.id and lp.gone_at is null and lp.plant <> all (ids)
                  and lp.missing_since <= p_at - make_interval(mins => after_min)
               returning lp.plant)
    select coalesce(array_agg(plant order by plant), '{}') into gone from x;
    update plants.login_plants lp set missing_since = p_at
     where lp.login = l.id and lp.gone_at is null and lp.plant <> all (ids) and lp.missing_since is null;
    for g in select lp.plant, lp.plant_name from plants.login_plants lp
              where lp.login = l.id and lp.plant = any (gone) order by lp.plant loop
      if l.kind = 'login' then
        insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
        values (l.user_id, g.plant, 'plant_off_login', 'plant_off_login:' || g.plant || ':' || now_s,
                jsonb_build_object('plants', jsonb_build_array(coalesce(g.plant_name, 'Plant ' || g.plant)), 'login', l.username), 1)
        on conflict do nothing;
      else
        -- a shared plant gone from the share list an hour: released, its owner told once
        for acc in select c.account from plants.claims c where c.plant = g.plant order by c.account loop
          insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
          select a.user_id, g.plant, 'share_removed', 'share_removed:' || g.plant || ':' || now_s,
                 jsonb_build_object('plants', jsonb_build_array(coalesce(g.plant_name, 'Plant ' || g.plant))), 1
            from billing.accounts a where a.id = acc
          on conflict do nothing;
          perform billing.lock_account(acc);
          delete from plants.claims c where c.account = acc and c.plant = g.plant;
          perform billing.plan_link_seen(acc);       -- 0346
          update billing.accounts set version = version + 1 where id = acc;
          perform billing.log_event(acc, p_at, 'share_gone', 'unclaim', null,
                                    jsonb_build_object('plants', jsonb_build_array(g.plant), 'closed', '[]'::jsonb));
        end loop;
      end if;
    end loop;
  end if;

  if cardinality(gone) + cardinality(back) > 0 then
    -- the plants' versions move (in-flight reads stop); the account's does not, so a plant
    -- new or gone on the login never refunds a checkout in progress
    perform plants.bump(gone || back);
    if l.account is not null then
      perform billing.log_event(l.account, p_at, 'poller', 'login_plants_seen',
                                jsonb_build_object('login', l.id, 'plants', to_jsonb(old_live)),
                                jsonb_build_object('gone', to_jsonb(gone), 'new', to_jsonb(back)));
    end if;
  end if;
  if l.account is not null then perform billing.plan_link_seen(l.account); end if;       -- 0346
  return jsonb_build_object('gone', to_jsonb(gone), 'new', to_jsonb(back), 'plants', listed);
end $function$;

CREATE OR REPLACE FUNCTION billing.apply_renewal(p_inv billing.invoices, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare dropped bigint[];
begin
  perform billing.plan_link_end(p_inv.account, p_at, 'paid');       -- 0346: a booked plan's first charge
  update billing.subscriptions
     set status = 'active', past_due_since = null, ended_at = null, price = p_inv.price, plan = p_inv.plan, interval = p_inv.interval,
         amount_minor = p_inv.plan_amount_minor, extra_place_minor = p_inv.extra_place_minor,
         extra_places = p_inv.extra_places, period_start = p_inv.period_start, period_end = p_inv.period_end,
         next_price = null, next_extra_places = null, version = version + 1
   where id = p_inv.subscription;
  -- a booked downgrade: the plants picked to drop go now
  dropped := array(select plant from billing.seats
                    where account = p_inv.account and closed_at is null and drop_at_period_end order by plant);
  if cardinality(dropped) > 0 then
    perform billing.lock_plants(dropped);
    update billing.seats set closed_at = p_at, close_reason = 'dropped', drop_at_period_end = false
     where account = p_inv.account and closed_at is null and drop_at_period_end;
    perform plants.bump(dropped);
  end if;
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
  st := billing.account_status(p_account, p_at);
  reached := array(select plant from plants.login_plants where login = p_login order by 1);
  perform billing.lock_plants(reached);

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

revoke all on function private.admin_actions_keep(), private.admin_note(text, uuid, jsonb), billing.plan_link_token(uuid), billing.plan_link_hash(text), billing.plan_link_seal(uuid, text), billing.plan_link_unseal(text, uuid),
  billing.plan_link_find(text, boolean),
  billing.plan_link_status(billing.plan_links, timestamptz), billing.plan_link_out(billing.plan_links, boolean),
  billing.plan_link_waiting(uuid), billing.plan_link_of(uuid), billing.plan_link_lapse(uuid, timestamptz), billing.plan_link_seen(uuid), billing.plan_link_end(uuid, timestamptz, text), billing.plan_link_over(uuid), billing.plan_link_told(uuid),
  billing.plan_link_make(uuid, text, text, int, int, uuid), billing.ever_paid(uuid), billing.plan_link_start(uuid, timestamptz, boolean),
  billing.plan_link_refusal(uuid, billing.plan_links), billing.plan_link_names_trim(timestamptz), billing.plan_link_forget() from public, anon, authenticated, service_role;
revoke all on function public.api_plan_link(text), public.api_plan_link_seal(text, text), public.api_plan_link_claim(text, uuid), public.api_plan_link_told(), public.admin_links(text, int, timestamptz),
  public.admin_link_make(uuid, text, text, int, int), public.admin_link_again(uuid, uuid, text), public.admin_link_copy(uuid), public.admin_link_cancel(uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.api_plan_link(text), public.api_plan_link_seal(text, text) to anon, authenticated;
grant execute on function public.api_plan_link_claim(text, uuid), public.api_plan_link_told(), public.admin_links(text, int, timestamptz),
  public.admin_link_make(uuid, text, text, int, int), public.admin_link_again(uuid, uuid, text), public.admin_link_copy(uuid), public.admin_link_cancel(uuid) to authenticated;

-- the job: run as postgres, where pg_cron is
do $$ begin
  if current_user = 'postgres' and exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform private.schedule_jobs();
  end if;
end $$;

commit;
