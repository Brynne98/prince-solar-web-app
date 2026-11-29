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
