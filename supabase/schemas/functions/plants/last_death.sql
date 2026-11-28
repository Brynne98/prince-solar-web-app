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
