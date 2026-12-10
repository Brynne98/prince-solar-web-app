CREATE OR REPLACE FUNCTION plants.login_word(p_login uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- R4: ok | needs_reconnect | not_answering (10 min, as the brand-down alert) | couldnt_refresh
  -- (our side) | reconnected (until the first good reading); null for a removed login. Both clocks
  -- start again at a reconnect (SOLAR-899): the last good call is from before the sign-in stopped
  select case
    when l.status = 'disabled' then null
    when l.status = 'needs_reconnect' then 'needs_reconnect'
    when l.last_try = 'vendor' and greatest(l.last_ok_at, l.reconnected_at, l.linked_at) < p_at - interval '10 minutes' then 'not_answering'
    when l.last_try = 'ours' and greatest(l.last_ok_at, l.reconnected_at, l.linked_at) < p_at - interval '3 minutes' then 'couldnt_refresh'
    when l.reconnected_at is not null
     -- a minute read since (the raw readings of their 8 days, SOLAR-790 plan 3b)
     and not exists (select 1 from plants.login_plants lp join public.readings r
                        on r.plant_id = lp.plant and r.ts >= extract(epoch from l.reconnected_at)::bigint
                       and r.ts >= extract(epoch from p_at)::bigint - 8 * 86400
                      where lp.login = l.id)
     -- past the raw readings' 8 days: an inverter's block read live, ending after the reconnect
     and not exists (select 1 from plants.login_plants lp join plants.inverter_5m k
                        on k.plant_id = lp.plant and k.ts + 300 > extract(epoch from l.reconnected_at)::bigint
                       and k.sn <> '' and k.live_s > 0
                      where lp.login = l.id) then 'reconnected'
    else 'ok' end
    from plants.logins l where l.id = p_login
$function$;
