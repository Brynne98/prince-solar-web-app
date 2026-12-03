-- SOLAR-772: "No readings" and one inverter quiet go out after 60 minutes, counted on minutes that
-- finished, not on the sweep's clock (SOLAR-727 sent them at two missed uploads, and a newer reading
-- still being saved could raise one). Only email_sweep changes: no state, no table. A plant already
-- told "No readings" keeps its flag and gets its one "back" as before; one quiet under 60 minutes
-- and not told yet waits for its 60.
-- Going back: the email_sweep body in 0312, else its newest before this.

begin;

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

  -- No readings (SOLAR-772): 60 minutes with nothing new, the same for every upload pace, for the
  -- plant or for one inverter. Both ends are our own minutes: from the one the newest reading
  -- reached us in (new_ts) to the last one finished, never this run's clock, so a newer reading
  -- still being saved can't raise it. Finished: the alert step ran for it (stepped_ts), or a login's
  -- read that saved nothing was marked (last_try_at, written after every save of its run, which may
  -- be in the next minute, so the one before it counts): a plant whose loggers all answer without
  -- an upload time saves no row, so its step stops. Only while the brand answers the login that
  -- reads the plant (poll_jobs_v2's pick; another login on it says nothing), not during an outage of the plant's brand (that has its
  -- own message) nor for 60 minutes after one. A plant started again gets 60 minutes from the
  -- start (0174).
  begin
    for r in
      select s.plant_id, s.last_dev from private.plant_alert_state s
       join (select k.plant, extract(epoch from date_trunc('minute', a.last_try_at))::bigint - 60 as at
               from (select distinct on (x.plant) x.plant, x.lane from billing.reading_routes(now()) x
                      order by x.plant, x.via_share, x.since, x.lane) k
               join plants.login_info a on a.id = k.lane
              where a.status = 'ok' and a.last_try = 'ok' and a.last_try_at > now() - interval '3 minutes') t on t.plant = s.plant_id
       cross join lateral (select greatest(t.at, s.stepped_ts) - 3600 as since) w
       where not s.stale and coalesce(s.new_ts, s.last_dev) <= w.since
         and not coalesce(s.started_at > w.since and s.started_at <= now_s, false)   -- 0174
         -- a newer reading saved, its step not run (or the minute saved again after its step)
         and not exists (select 1 from public.readings x
                          where x.plant_id = s.plant_id and x.ts >= greatest(coalesce(s.stepped_ts, 0), w.since)
                            and case when x.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                                 then extract(epoch from (x.device_time::timestamp at time zone plants.tz(x.plant_id)))::bigint end > s.last_dev)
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
    -- One inverter quiet (the same 60 minutes) while another on the plant still reports (0119), so
    -- the plant's steps go on and stepped_ts alone is the clock. The plant's row is locked too: it
    -- holds that clock. An inverter no longer on the plant is left alone.
    for r in
      select i.plant_id, i.sn, i.last_dev, coalesce(nullif(m.alias, ''), 'Inverter ' || i.sn) as inverter
        from private.inverter_alert_state i
        join private.plant_alert_state s on s.plant_id = i.plant_id
        left join plants.meta_info m on m.sn = i.sn
       where not i.stale and coalesce(i.new_ts, i.last_dev) <= s.stepped_ts - 3600
         and s.stepped_ts > now_s - 180              -- poll not running is ours, not the inverter's
         and not coalesce(s.started_at > s.stepped_ts - 3600 and s.started_at <= now_s, false)   -- 0174
         -- its newer reading saved, as above; another inverter's rows don't hold it up
         and not exists (select 1 from public.readings x
                          where x.plant_id = i.plant_id and x.sn = i.sn and x.ts >= s.stepped_ts
                            and case when x.device_time ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$'
                                 then extract(epoch from (x.device_time::timestamp at time zone plants.tz(x.plant_id)))::bigint end > i.last_dev)
         and not private.readings_said_elsewhere(i.plant_id)
         and not s.stale and coalesce(s.new_ts, s.last_dev) >= s.stepped_ts - 900
         and exists (select 1 from plants.inverter_info v where v.sn = i.sn and v.plant_id = i.plant_id)
         and exists (select 1 from plants.brand_state bs
                      where bs.brand = plants.brand_of(i.plant_id) and not bs.down
                        and (bs.up_at is null or bs.up_at <= to_timestamp(s.stepped_ts - 3600)))
         and exists (select 1 from (select distinct on (x.plant) x.plant, x.lane from billing.reading_routes(now()) x
                                     order by x.plant, x.via_share, x.since, x.lane) k
                       join plants.login_info a on a.id = k.lane
                      where k.plant = i.plant_id and a.status = 'ok' and a.last_try = 'ok'
                        and a.last_try_at > now() - interval '3 minutes')
       for update of s, i skip locked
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

commit;
