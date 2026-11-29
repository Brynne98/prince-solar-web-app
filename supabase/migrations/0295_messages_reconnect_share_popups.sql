-- SOLAR-682, rework step 4: Brynne's answers of 29 Nov (reports/rework-step-4-messages.md).
--   1A  "reconnected" goes once the first plant on the login reads again, naming the login and
--       that plant; a login with no plant sends it at once. Queued by email_sweep, no longer by
--       the login's status trigger (email_on_relink keeps the "stopped" and the share login).
--   2A  no quiet hours: nothing here.
--   3A  shared plant stopped / back: a pop-up too, on the "Reconnect your login" switch (none),
--       and a line in the app's alert list like every other alert.
-- Function bodies are the files in supabase/schemas/functions.

begin;

CREATE OR REPLACE FUNCTION private.is_alert(p_kind text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select p_kind in ('grid_down', 'grid_back', 'batt_hot', 'batt_hot_back', 'bank_drift', 'bank_drift_back',
                    'string_dead', 'string_back', 'logger_stale', 'logger_back', 'sunsynk_down', 'sunsynk_back',
                    'needs_relink', 'relinked', 'share_down', 'share_back')
$function$;

CREATE OR REPLACE FUNCTION private.alert_back_kind(p_kind text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select case p_kind
    when 'grid_down' then 'grid_back' when 'logger_stale' then 'logger_back'
    when 'sunsynk_down' then 'sunsynk_back' when 'batt_hot' then 'batt_hot_back'
    when 'bank_drift' then 'bank_drift_back' when 'string_dead' then 'string_back'
    when 'needs_relink' then 'relinked' when 'share_down' then 'share_back' end
$function$;

CREATE OR REPLACE FUNCTION private.alert_group(p_kind text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select coalesce(private.email_switch(p_kind), case when p_kind in ('needs_relink', 'relinked', 'share_down', 'share_back') then 'sunsynk' end)
$function$;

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
  if new.plant_id is not null and private.is_alert(new.kind)
     and not msg.email_any_plant(new.kind)
     and not private.plant_live(new.user_id, new.plant_id) then
    return null;
  end if;
  return new;
end $function$;

-- 3A: the pop-up rows (the email rows exist)
insert into msg.kinds (kind, channel) values ('share_down', 'push'), ('share_back', 'push')
on conflict (kind, channel) do nothing;
-- share rows from before this had no pop-up: not a pop-up backlog for job_check_push
update public.email_queue set pushed_at = created_at, push_skip = 'before 0295'
 where kind in ('share_down', 'share_back') and pushed_at is null;

-- the alert list's index names every alert kind (api_alerts reads through private.is_alert)
drop index public.email_queue_alerts_idx;
create index email_queue_alerts_idx on public.email_queue (user_id, created_at desc)
 where kind = any (array['grid_down', 'grid_back', 'batt_hot', 'batt_hot_back', 'bank_drift', 'bank_drift_back',
                         'string_dead', 'string_back', 'logger_stale', 'logger_back', 'sunsynk_down', 'sunsynk_back',
                         'needs_relink', 'relinked', 'share_down', 'share_back']);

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

  -- the login's "reconnected" goes from email_sweep once a plant on it reads again (1A)
  end if;
  return null;
end $function$;

-- plants.logins_back: the plants part reads its own logins for the sweep (owners.json)
CREATE OR REPLACE FUNCTION plants.logins_back(p_since timestamp with time zone)
 RETURNS TABLE(login uuid, user_id uuid, username text, reconnected_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- 1A (SOLAR-682): owner logins accepted again since p_since
  select l.id, l.user_id, l.username, l.reconnected_at
    from plants.logins l
   where l.kind = 'login' and l.status = 'ok' and l.reconnected_at > p_since
$function$;

-- the death that queued a given "stopped" (1A), not only the newest
drop function plants.last_death(uuid);
CREATE OR REPLACE FUNCTION plants.last_death(p_login uuid, p_before timestamp with time zone DEFAULT 'infinity'::timestamp with time zone, OUT died_at timestamp with time zone, OUT last_ok_at timestamp with time zone)
 RETURNS record
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the newest death of the login or a copy of it, at or before p_before (1A: the one that
  -- queued a "stopped")
  select e.at, e.last_ok_at
    from plants.login_events e
   where e.event = 'died' and e.account_id in (select p_login union select private.login_copies(p_login))
     and e.at <= p_before
   order by e.at desc limit 1
$function$;

CREATE OR REPLACE FUNCTION public.email_sweep()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  now_s bigint := extract(epoch from now())::bigint;
  b plants.brand_state;
  tried int;
  failing int;
  t_all int := 0;
  f_all int := 0;
  down boolean;
  r record;
  n_stale int := 0;
  n_rep int := 0;
begin
  -- Each brand's cloud on its own (R17): one brand's outage never mutes another's alerts. A
  -- login counts when poll tried it in the last 10 minutes; it is failing when its last try
  -- was the brand's fault and nothing good came for 10 min. Down: over half failing, and at
  -- least 3 of them, or all of them when fewer than 3 were tried (0119). Back once not down
  -- for 15 min (0151). Outage ids come from one sequence, so mail keys never meet across brands.
  for b in select * from plants.brand_state order by brand for update loop
    select count(*) filter (where a.last_try_at > now() - interval '10 minutes'),
           count(*) filter (where a.last_try_at > now() - interval '3 minutes' and a.last_try = 'vendor'
                              and coalesce(a.last_ok_at, a.linked_at) < now() - interval '10 minutes')
      into tried, failing
      from plants.login_info a where a.status = 'ok' and a.brand = b.brand;
    t_all := t_all + tried; f_all := f_all + failing;
    down := failing >= least(3, tried) and failing > 0 and failing * 2 > tried;

    if down and not b.down then
      b.down := true; b.outage_id := nextval('plants.outage_id_seq'); b.clear_since := null;
      b.down_since := (select extract(epoch from min(coalesce(a.last_ok_at, a.linked_at)))::bigint
                         from plants.login_info a
                        where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor'
                          and a.last_try_at > now() - interval '3 minutes'
                          and coalesce(a.last_ok_at, a.linked_at) < now() - interval '10 minutes');
    elsif down then
      b.clear_since := null;
    elsif b.down then
      b.clear_since := coalesce(b.clear_since, now());
      if b.clear_since <= now() - interval '15 minutes' then
        -- Back: everyone told it was down hears it is back.
        insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
        select q.user_id, q.plant_id, 'sunsynk_back', 'sunsynk_back:' || b.outage_id, q.key,
               jsonb_build_object('since', b.down_since, 'at', extract(epoch from b.clear_since)::bigint, 'brand', b.brand), 0
          from public.email_queue q
         where q.key = 'sunsynk_down:' || b.outage_id
        on conflict do nothing;
        b.down := false; b.up_at := now(); b.clear_since := null;
      end if;
    end if;
    if b.down then
      -- Users on a failing login; one email each, about their first plant on it.
      -- Run every minute of the outage, so a login that fails later is told too.
      insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
      select distinct on (pu.user_id) pu.user_id, pu.plant_id, 'sunsynk_down', 'sunsynk_down:' || b.outage_id,
             jsonb_build_object('since', b.down_since, 'brand', b.brand), 0
        from plants.login_info a join plants.user_plants pu on pu.account_id = a.id
       where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor' and a.last_try_at > now() - interval '3 minutes'
         and coalesce(a.last_ok_at, a.linked_at) < now() - interval '10 minutes'
         and private.plant_live(pu.user_id, pu.plant_id)                          -- 0256
       order by pu.user_id, pu.linked_at
      on conflict do nothing;
    end if;
    update plants.brand_state set down = b.down, outage_id = b.outage_id, down_since = b.down_since,
           up_at = b.up_at, clear_since = b.clear_since
     where brand = b.brand;
  end loop;

  -- 1A (SOLAR-682): "reconnected" once the first plant on the login reads again: its first
  -- reader minute at or after the reconnect, when the app's "Reconnected" ends (plants.login_word).
  -- It names the login and that plant; a login with no plant sends it at once. Everyone told
  -- "stopped" hears it once: it pairs with each plant's newest "stopped" not yet answered, however
  -- many deaths came between (a quick fail again, a copy's own death), and is one per login as that
  -- was ('one email per login'). "since": the login's last reader minute before the reconnect, else
  -- that "stopped"'s death's last good reading (R28).
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority, status, last_error)
  select l.user_id, d.plant_id, 'relinked',
         'relinked:' || l.login || ':' || coalesce(d.plant_id::text, '-') || ':' || extract(epoch from l.reconnected_at)::bigint, d.key,
         jsonb_build_object('account', l.login, 'login', l.username, 'plant', rd.name,
                            'since', coalesce(lr.ts, extract(epoch from (plants.last_death(l.login, d.created_at)).last_ok_at)::bigint,
                                              (d.data->>'since')::bigint),
                            'at', coalesce(rd.ts, extract(epoch from l.reconnected_at)::bigint), 'plants', d.data->'plants'), 0,
         case when d.status = 'skipped' then 'skipped' else 'queued' end,
         case when d.status = 'skipped' then 'one email per login' end
    from plants.logins_back(now() - interval '7 days') l
    cross join lateral (
      select z.* from (
        select distinct on (q.plant_id) q.* from public.email_queue q
         where q.user_id = l.user_id and q.kind = 'needs_relink' and q.data->>'account' = l.login::text
           -- a plant still on the login; the no-plant "stopped" only while the login has none
           and case when q.plant_id is null
                    then not exists (select 1 from plants.user_plants pu where pu.user_id = l.user_id and pu.account_id = l.login)
                    else exists (select 1 from plants.user_plants pu
                                  where pu.user_id = l.user_id and pu.plant_id = q.plant_id and pu.account_id = l.login) end
           -- one the owner got or still may get: never one dropped at send
           and not exists (select 1 from msg.outbox o where o.event_id = q.id and o.channel = 'email' and o.status in ('dropped', 'failed'))
         order by q.plant_id, q.id desc) z
       where not exists (select 1 from public.email_queue x where x.user_id = l.user_id and x.pair_key = z.key)) d
    left join lateral (select a.ts, coalesce(pu.plant_name, 'Plant ' || pu.plant_id) name
                         from plants.user_plants pu
                         join public.agg_minute a on a.plant_id = pu.plant_id and a.ts >= extract(epoch from l.reconnected_at)::bigint
                                                 and coalesce(a.source, 'poller') in ('poller', 'poller_partial')
                        where pu.account_id = l.login and pu.user_id = l.user_id
                        order by a.ts limit 1) rd on true
    left join lateral (select max(m.ts) ts
                         from plants.user_plants pu
                         cross join lateral (select a.ts from public.agg_minute a
                                              where a.plant_id = pu.plant_id and a.ts < extract(epoch from l.reconnected_at)::bigint
                                                and coalesce(a.source, 'poller') in ('poller', 'poller_partial')
                                              order by a.ts desc limit 1) m
                        where pu.account_id = l.login and pu.user_id = l.user_id) lr on true
   where (rd.ts is not null or d.plant_id is null)
  on conflict do nothing;

  -- No readings: 30 min since the brand's newest reading for the plant, while poll
  -- still tries a login on it (ours not running is not the inverter going quiet),
  -- and not during an outage of the plant's brand (that has its own email) nor in the
  -- 15 min after one, while readings that the outage held up come back. A plant started
  -- again gets 30 min from the start, as a new link does (0174).
  begin
    for r in
      select s.plant_id, s.last_dev from private.plant_alert_state s
       where not s.stale and s.last_dev < now_s - 1800 and not coalesce(s.started_at between now_s - 1800 and now_s, false)   -- 0174
         -- A6 (SOLAR-682): the stored reason has its own message, or the fault is ours
         and not private.readings_said_elsewhere(s.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(s.plant_id) and not bs.down and (bs.up_at is null or bs.up_at < now() - interval '15 minutes'))
         and exists (select 1 from plants.user_plants pu join plants.login_info a on a.id = pu.account_id
                      where pu.plant_id = s.plant_id and a.status = 'ok' and a.last_try in ('ok', 'vendor')
                        and a.last_try_at > now() - interval '3 minutes')
       for update of s skip locked
    loop
      update private.plant_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.last_dev,
             stale_clear_at = null
       where plant_id = r.plant_id;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev));
      n_stale := n_stale + 1;
    end loop;
    -- One inverter quiet for 30 min while another on the plant still reports (0119).
    -- An inverter no longer on the plant is left alone.
    for r in
      select i.plant_id, i.sn, i.last_dev, coalesce(nullif(m.alias, ''), 'Inverter ' || i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        left join plants.meta_info m on m.sn = i.sn
       where not i.stale and i.last_dev < now_s - 1800 and not coalesce(s.started_at between now_s - 1800 and now_s, false)   -- 0174
         and not private.readings_said_elsewhere(i.plant_id)
         and not s.stale and s.last_dev >= now_s - 900
         and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(i.plant_id) and not bs.down and (bs.up_at is null or bs.up_at < now() - interval '15 minutes'))
         and exists (select 1 from plants.user_plants pu join plants.login_info a on a.id = pu.account_id
                      where pu.plant_id = i.plant_id and a.status = 'ok' and a.last_try in ('ok', 'vendor')
                        and a.last_try_at > now() - interval '3 minutes')
       for update of i skip locked
    loop
      update private.inverter_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
             clear_at = null
       where plant_id = r.plant_id and sn = r.sn;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev, 'inverter', r.inverter));
      n_stale := n_stale + 1;
    end loop;
  end;

  -- No once-a-day repeat while battery hot, uneven charge or panels stopped last: each
  -- has its "back" note now (0151).

  -- Reports from 07:00 local: weekly on Monday, monthly on the 1st, yearly on 1 January,
  -- for plants linked by the first day of the period they cover (private.reports_due).
  with ins as (
    insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
    select user_id, plant_id, 'report_' || period, 'report_' || period || ':' || plant_id || ':' || d,
           jsonb_build_object('today', d), 2
      from private.reports_due(now())
    on conflict do nothing
    returning 1
  )
  select count(*) into n_rep from ins;

  return jsonb_build_object('down', (select coalesce(jsonb_agg(x.brand order by x.brand), '[]') from plants.brand_state x where x.down),
                            'tried', t_all, 'failing', f_all,
                            'stale', n_stale, 'reports', n_rep);
end $function$;

revoke all on function plants.logins_back(timestamptz) from public, anon, authenticated;
revoke all on function plants.last_death(uuid, timestamptz) from public, anon, authenticated;

commit;
