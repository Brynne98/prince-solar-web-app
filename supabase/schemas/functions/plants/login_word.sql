CREATE OR REPLACE FUNCTION plants.login_word(p_login uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- R4: ok | needs_reconnect | not_answering (10 min, as the brand-down alert) | couldnt_refresh
  -- (our side) | reconnected (until the first good reading); null for a removed login
  select case
    when l.status = 'disabled' then null
    when l.status = 'needs_reconnect' then 'needs_reconnect'
    when l.last_try = 'vendor' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '10 minutes' then 'not_answering'
    when l.last_try = 'ours' and coalesce(l.last_ok_at, l.linked_at) < p_at - interval '3 minutes' then 'couldnt_refresh'
    when l.reconnected_at is not null
     and not exists (select 1 from plants.login_plants lp join public.agg_minute a
                        on a.plant_id = lp.plant and a.ts >= extract(epoch from l.reconnected_at)::bigint
                       and coalesce(a.source, 'poller') in ('poller', 'poller_partial')
                      where lp.login = l.id)
     -- past the 8 days of minutes: a 5-minute row with a poller minute, wholly after the reconnect
     -- (SOLAR-790 step 4)
     and not exists (select 1 from plants.login_plants lp join public.agg_5m f
                        on f.plant_id = lp.plant and f.ts >= (extract(epoch from l.reconnected_at)::bigint + 299) / 300 * 300
                       and f.n_poller > 0
                      where lp.login = l.id) then 'reconnected'
    else 'ok' end
    from plants.logins l where l.id = p_login
$function$;
