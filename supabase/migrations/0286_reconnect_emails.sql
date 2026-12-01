-- SOLAR-701 (step 2, rules R28): the reconnect emails.
-- 1. email_skip_unchosen dropped needs_relink and relinked when the plant is not read
--    (plant_live), which a dead login's only plant never is: no "stopped" email reached
--    495944's owners on 28 Nov. Those two kinds skip that check; the seat check stays, so an
--    unchosen plant still gets none, and every other alert is held back as before. The gate
--    stays: the app's bell (api_notifications, api_alerts) reads email_queue unguarded.
-- 2. email_on_relink's "back" took its "since" from the latest unpaired needs_relink of the
--    plant, which was an older outage's (5 Nov) when this outage's was dropped: "553 hours".
--    It is now the last good reading of this outage's death (the login's or a copy's 'died'
--    event), and only a needs_relink queued by that death pairs.
-- 3. The one "stopped" email per login went on the first linked plant even when the seat gate
--    then dropped it (an unchosen plant): the owner got none. It now goes on the first plant kept.

CREATE OR REPLACE FUNCTION plants.last_death(p_login uuid, OUT died_at timestamp with time zone, OUT last_ok_at timestamp with time zone)
 RETURNS record
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select e.at, e.last_ok_at
    from plants.login_events e
   where e.event = 'died' and e.account_id in (select p_login union select private.login_copies(p_login))
   order by e.at desc limit 1
$function$;
revoke all on function plants.last_death(uuid) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.email_skip_unchosen()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare acc uuid;
begin
  if new.user_id is null then return new; end if;
  select id into acc from billing.accounts where user_id = new.user_id;
  if new.plant_id is not null and not exists (select 1 from billing.seats s where s.account = acc and s.plant = new.plant_id
                                                 and s.closed_at is null) then
    return null;
  end if;
  if new.kind like 'report\_%' and not billing.report_wanted(acc, new.plant_id) then return null; end if;
  -- a dead login's own emails (needs_relink, relinked) go although the plant is not read: they
  -- are why it is not (SOLAR-701 R28); the seat check above still holds them to chosen plants
  if new.plant_id is not null and (private.is_alert(new.kind) or new.kind in ('share_down', 'share_back'))
     and not msg.email_any_plant(new.kind)
     and not private.plant_live(new.user_id, new.plant_id) then
    return null;
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION private.email_on_relink()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  now_s bigint := extract(epoch from now())::bigint;
  since_s bigint := coalesce(extract(epoch from old.last_ok_at)::bigint, extract(epoch from now())::bigint);  -- 0164: last good poll
  names jsonb;
  r record;
  n int := 0;
  kept int;
  got boolean := false;
  died_at timestamptz;
  back_since bigint;
begin
  -- 0177: the share login. Each owner of a claimed shared plant gets one email when it
  -- stops and one when it is back. No sign-in wording: owners can't act on it. The
  -- company user, who owns the login, gets nothing.
  if new.kind = 'share' then
    if new.status = 'needs_reconnect' and old.status is distinct from 'needs_reconnect' then
      insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
      select o.user_id, o.plant_id, 'share_down', 'share_down:' || new.id || ':' || o.user_id || ':' || now_s,
             jsonb_build_object('account', new.id, 'since', since_s, 'plants', o.names), 0
        from (select pu.user_id, (array_agg(pu.plant_id order by pu.linked_at))[1] plant_id,
                     jsonb_agg(coalesce(pu.plant_name, 'Plant ' || pu.plant_id) order by pu.linked_at) names
                from plants.user_plants pu
               where pu.account_id = new.id and pu.via_share and pu.share_gone_at is null and exists (select 1 from billing.seats se join billing.accounts ba on ba.id = se.account
                    where ba.user_id = pu.user_id and se.plant = pu.plant_id and se.closed_at is null)
               group by pu.user_id) o
      on conflict do nothing;
    elsif old.status = 'needs_reconnect' and new.status = 'ok' then
      -- each owner's latest "stopped" with no "back" yet; paired so email_claim drops a
      -- "back" whose "stopped" never went
      insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
      select d.user_id, d.plant_id, 'share_back', 'share_back:' || new.id || ':' || d.user_id || ':' || now_s, d.key,
             jsonb_build_object('account', new.id, 'since', coalesce((d.data->>'since')::bigint, extract(epoch from d.created_at)::bigint),
                                'at', now_s, 'plants', d.data->'plants'), 0
        from (select distinct on (q.user_id) q.* from public.email_queue q
               where q.kind = 'share_down' and q.data->>'account' = new.id::text
               order by q.user_id, q.id desc) d
       where not exists (select 1 from public.email_queue b where b.user_id = d.user_id and b.pair_key = d.key)
      on conflict do nothing;
    end if;
    return null;
  end if;

  -- every plant this user has on the login, oldest link first; the email lists them all
  select coalesce(jsonb_agg(coalesce(pu.plant_name, 'Plant ' || pu.plant_id) order by pu.linked_at), '[]'::jsonb)
    into names
    from plants.user_plants pu where pu.account_id = new.id and pu.user_id = new.user_id;

  if new.status = 'needs_reconnect' and old.status is distinct from 'needs_reconnect' then
    for r in select pu.plant_id from plants.user_plants pu
              where pu.account_id = new.id and pu.user_id = new.user_id order by pu.linked_at loop  -- 0232
      n := n + 1;
      -- the one email goes on the first plant the seat gate keeps (an unchosen plant's row is
      -- dropped there and must not use up the login's email, SOLAR-701)
      insert into public.email_queue (user_id, plant_id, kind, key, data, priority, status, last_error)
      values (new.user_id, r.plant_id, 'needs_relink', 'needs_relink:' || new.id || ':' || r.plant_id || ':' || now_s,
              jsonb_build_object('account', new.id, 'since', since_s, 'plants', names), 0,
              case when got then 'skipped' else 'queued' end, case when got then 'one email per login' end)
      on conflict do nothing;
      get diagnostics kept = row_count;
      if kept > 0 then got := true; end if;
    end loop;
    -- a login with no plant still gets its email, as before
    if n = 0 then
      insert into public.email_queue (user_id, kind, key, data, priority)
      values (new.user_id, 'needs_relink', 'needs_relink:' || new.id || ':' || now_s,
              jsonb_build_object('account', new.id, 'since', since_s, 'plants', names), 0)
      on conflict do nothing;
    end if;

  elsif old.status = 'needs_reconnect' and new.status = 'ok' then
    -- This outage: the newest death of this login or a copy of it (account_mark writes the event
    -- for the login the reader held; a copy dies with it and has none of its own). The "back" runs
    -- from that death's last good reading and pairs only with a "stopped" queued by that death,
    -- never an older outage's (a "since" of 5 Nov for a 27 Nov outage, SOLAR-701 R28).
    select d.died_at, extract(epoch from d.last_ok_at)::bigint into died_at, back_since from plants.last_death(new.id) d;
    back_since := coalesce(back_since, since_s);
    for r in
      select d.plant_id, d.key, d.status, back_since since
        from plants.user_plants pu
        cross join lateral (select q.* from public.email_queue q
                             where q.user_id = new.user_id and q.plant_id = pu.plant_id and q.kind = 'needs_relink'
                               and q.data->>'account' = new.id::text
                               and q.created_at >= coalesce(died_at, old.last_ok_at, '-infinity')
                             order by q.id desc limit 1) d
       where pu.account_id = new.id and pu.user_id = new.user_id
         and not exists (select 1 from public.email_queue b where b.user_id = new.user_id and b.pair_key = d.key)
       order by pu.linked_at
    loop
      -- the email goes on the plant whose "down" emailed, so email_claim pairs them
      insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority, status, last_error)
      values (new.user_id, r.plant_id, 'relinked', 'relinked:' || new.id || ':' || r.plant_id || ':' || now_s, r.key,
              jsonb_build_object('account', new.id, 'since', r.since, 'at', now_s, 'plants', names), 0,
              case when r.status <> 'skipped' then 'queued' else 'skipped' end,
              case when r.status = 'skipped' then 'one email per login' end)
      on conflict do nothing;
    end loop;
  end if;
  return null;
end $function$;
