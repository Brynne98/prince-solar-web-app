-- SOLAR-902: a refused login sends only its own alerts. On 10 Dec (538820) the login came back at
-- 16:11 UTC, the master inverter read at 16:12, and at 16:13 email_sweep raised "Inverter quiet" for
-- the slave (it uploads every 5 min; last upload 10:55, from before the refusal), then "Inverter back"
-- 3 s later. The plant's "reconnected" reason (private.readings_said_elsewhere) ends at the first
-- reading. Now email_sweep's no-readings check (plant and inverter) leaves out a plant for 60 min
-- (plants.quiet's window) after the login that reads it (own or share) came back; plants.login_info
-- (the owner's view of plants.logins) gains reconnected_at for that. A gap that starts after the
-- reconnect can't reach 60 min inside that window, so only the refused time is muted; an inverter still
-- quiet then alerts at reconnect + 60 min. No stale set, so no "back" either. Only the reading login
-- counts: another login on the plant coming back mutes nothing. Send-time guards are unchanged.
-- Going back: email_sweep as 0415 left it (the view's extra column can stay).

begin;
set local lock_timeout = '5s';

create or replace view plants.login_info as
  select id, account, user_id, brand, kind, username, status, linked_at, last_ok_at, last_error, last_try_at, last_try,
         vendor_n, reconnected_at
    from plants.logins;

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
  rd_plant bigint[]; rd_at bigint[];
begin
  -- Each brand's cloud on its own (R17): one brand's outage never mutes another's alerts. A
  -- login counts when poll tried it in the last 10 minutes; it is failing when its last try
  -- was the brand's fault two rounds in a row (vendor_n; SOLAR-727, was nothing good for 10 min).
  -- Down: over half failing, and at least 3 of them, or all of them when fewer than 3 were
  -- tried (0119). Back on the first run it is not down (SOLAR-727, was 15 min). Outage ids come from one sequence, so mail keys never meet across brands.
  for b in select * from plants.brand_state order by brand for update loop
    select count(*) filter (where a.last_try_at > now() - interval '10 minutes'),
           count(*) filter (where a.last_try_at > now() - interval '3 minutes' and a.last_try = 'vendor'
                              and a.vendor_n >= 2)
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
                          and a.vendor_n >= 2);
    elsif down then
      b.clear_since := null;
    elsif b.down then
      b.clear_since := coalesce(b.clear_since, now());
      if b.clear_since <= now() then                -- SOLAR-727: back at once (was 15 min)
        -- Back: everyone told it was down hears it is back.
        insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
        select q.user_id, q.plant_id, 'brand_back', 'brand_back:' || b.outage_id, q.key,
               jsonb_build_object('since', b.down_since, 'at', extract(epoch from b.clear_since)::bigint, 'brand', b.brand), 0
          from public.email_queue q
         where q.key = 'brand_down:' || b.outage_id
        on conflict do nothing;
        b.down := false; b.up_at := now(); b.clear_since := null;
      end if;
    end if;
    if b.down then
      -- Users on a failing login; one email each, about their first plant on it.
      -- Run every minute of the outage, so a login that fails later is told too.
      insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
      select distinct on (pu.user_id) pu.user_id, pu.plant_id, 'brand_down', 'brand_down:' || b.outage_id,
             jsonb_build_object('since', b.down_since, 'brand', b.brand), 0
        from plants.login_info a join plants.user_plants pu on pu.account_id = a.id
       where a.status = 'ok' and a.brand = b.brand and a.last_try = 'vendor' and a.last_try_at > now() - interval '3 minutes'
         and a.vendor_n >= 2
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
  -- that "stopped"'s death's last good reading (R28). Run only when a login came back: plpgsql plans
  -- a statement on its first run, so a sweep with none plans (and locks) no readings part.
  if exists (select 1 from plants.logins_back(now() - interval '7 days')) then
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
    -- the first minute read after the reconnect, and the last before it: the raw readings (SOLAR-790
    -- plan 3b) of the last day only, so a sweep never plans over (and locks) older day tables
    -- (SOLAR-774). The sweep runs every minute: a reconnect's first reading is found the minute it
    -- lands; a login dead over a day takes its death's last good reading as "since"
    left join lateral (select x.ts, coalesce(pu.plant_name, 'Plant ' || pu.plant_id) name
                         from plants.user_plants pu
                         join public.readings x on x.plant_id = pu.plant_id and x.ts >= extract(epoch from l.reconnected_at)::bigint
                                                 and x.ts > now_s - 86400
                        where pu.account_id = l.login and pu.user_id = l.user_id
                        order by x.ts limit 1) rd on true
    left join lateral (select max(m.ts) ts
                         from plants.user_plants pu
                         cross join lateral (select x.ts from public.readings x
                                              where x.plant_id = pu.plant_id and x.ts < extract(epoch from l.reconnected_at)::bigint
                                                and x.ts > now_s - 86400
                                              order by x.ts desc limit 1) m
                        where pu.account_id = l.login and pu.user_id = l.user_id) lr on true
   where (rd.ts is not null or d.plant_id is null)
  on conflict do nothing;
  end if;

  -- No readings (SOLAR-772): 60 minutes with no newer upload saved (plants.quiet, SOLAR-806), for the plant or one inverter,
  -- the same for every upload pace. The 60 end at the last finished minute, never this run's clock:
  -- the plant's last alert step (stepped_ts), or the last good try of the login that reads it, one
  -- minute back as the mark can land in the next (a plant whose loggers answer without an upload
  -- time saves no row, so its step stops). The saved readings themselves are asked, so one whose step
  -- has not run counts. Only while the brand answers that login (poll_jobs_v2's pick), not during
  -- an outage of the brand (that has its own message), nor for 60 minutes after one or after the
  -- plant started again (0174).
  begin
    -- The reading logins are looked up only when a plant or inverter quiet 59 minutes by the clock
    -- (a step can be a minute ahead of it) could be told: an open seat and a login that may read it, answering now (SOLAR-774)
    if exists (
      select 1 from (
        select x.plant_id from private.plant_alert_state x
         where not x.stale and plants.quiet(coalesce(x.new_ts, x.last_dev), now_s + 60) = 'offline'
        union
        select i.plant_id from private.inverter_alert_state i join private.plant_alert_state x on x.plant_id = i.plant_id
         where not i.stale and plants.quiet(coalesce(i.new_ts, i.last_dev), now_s + 60) = 'offline'
           and not x.stale and x.stepped_ts > now_s - 180
           and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)) q
       where exists (select 1 from billing.seats se
                      where se.plant = q.plant_id and se.chosen_at <= now() and (se.closed_at is null or se.closed_at > now()))
         and exists (select 1 from plants.login_info a
                      where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes'
                        and (exists (select 1 from plants.list_info l where l.login = a.id and l.plant = q.plant_id and l.gone_at is null)
                             or a.kind = 'share' and exists (select 1 from plants.claim_info c where c.plant = q.plant_id)))) then
      select array_agg(k.plant), array_agg(extract(epoch from date_trunc('minute', a.last_try_at))::bigint - 60) into rd_plant, rd_at
        from (select distinct on (x.plant) x.plant, x.lane from billing.reading_routes_set(now()) x
               order by x.plant, x.via_share, x.since, x.lane) k
        join plants.login_info a on a.id = k.lane
       where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes'
         -- SOLAR-902: nor for 60 min (plants.quiet's window) after the login that reads it (own or
         -- share) came back. The plant's "reconnected" ends at the first reading, but a slave inverter
         -- uploads every 5 min, so its gap from the refused time read as quiet. A gap that starts
         -- after the reconnect can't reach 60 min inside this window. While refused, the login isn't
         -- 'ok' here.
         and not coalesce(a.reconnected_at > now() - interval '60 minutes', false);
    end if;
    -- planned only then: the checks read the day parts of readings, and planning them costs (SOLAR-774).
    -- w.since is never over 3,900 s back: the fixed bound only keeps the older days out of the plan
    if rd_plant is not null then
    for r in
      select s.plant_id, s.last_dev from private.plant_alert_state s
        join unnest(rd_plant, rd_at) as t(plant, at) on t.plant = s.plant_id
       cross join lateral (select greatest(t.at, s.stepped_ts) - 3600 as since) w   -- plants.quiet's 60 min
       where not s.stale and plants.quiet(coalesce(s.new_ts, s.last_dev), w.since + 3600) = 'offline'
         and not coalesce((select extract(epoch from max(private.device_ts(x.device_time)) at time zone plants.tz(s.plant_id)) > s.last_dev
                             from public.readings x where x.plant_id = s.plant_id and x.ts > w.since and x.ts > now_s - 4000
                              and private.device_ts(x.device_time) is not null), false)
         and not coalesce(s.started_at > w.since and s.started_at <= now_s, false)   -- 0174
         -- A6 (SOLAR-682): the stored reason has its own message, or the fault is ours
         and not private.readings_said_elsewhere(s.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(s.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at <= to_timestamp(w.since)))
       for update of s skip locked
    loop
      update private.plant_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.last_dev,
             stale_clear_at = null
       where plant_id = r.plant_id;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev));
      n_stale := n_stale + 1;
    end loop;
    -- One inverter quiet while another on the plant still reports (0119), so the plant's steps go on
    -- and stepped_ts is the clock. An inverter no longer on the plant is left alone.
    for r in
      select i.plant_id, i.sn, i.last_dev, coalesce(nullif(m.alias, ''), 'Inverter ' || i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        join unnest(rd_plant) as t(plant) on t.plant = i.plant_id
        left join plants.meta_info m on m.sn = i.sn
       cross join lateral (select s.stepped_ts - 3600 as since) w   -- plants.quiet's 60 min
       where not i.stale and plants.quiet(coalesce(i.new_ts, i.last_dev), s.stepped_ts) = 'offline'
         and s.stepped_ts > now_s - 180              -- poll not running is ours, not the inverter's
         and not coalesce((select extract(epoch from max(private.device_ts(x.device_time)) at time zone plants.tz(i.plant_id)) > i.last_dev
                             from public.readings x where x.sn = i.sn and x.plant_id = i.plant_id and x.ts > w.since and x.ts > now_s - 4000
                              and private.device_ts(x.device_time) is not null), false)
         and not coalesce(s.started_at > w.since and s.started_at <= now_s, false)   -- 0174
         and not private.readings_said_elsewhere(i.plant_id)
         and not s.stale and coalesce(s.new_ts, s.last_dev) is not null and plants.quiet(coalesce(s.new_ts, s.last_dev), s.stepped_ts) is null
         and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(i.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at <= to_timestamp(w.since)))
       for update of i skip locked
    loop
      update private.inverter_alert_state set stale = true, stale_key = 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
             clear_at = null
       where plant_id = r.plant_id and sn = r.sn;
      perform private.email_enqueue_plant(r.plant_id, 'logger_stale', 'logger_stale:' || r.plant_id || ':' || r.sn || ':' || r.last_dev,
        jsonb_build_object('since', r.last_dev, 'inverter', r.inverter));
      n_stale := n_stale + 1;
    end loop;
    end if;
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

commit;
