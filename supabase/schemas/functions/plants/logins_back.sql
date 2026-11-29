CREATE OR REPLACE FUNCTION plants.logins_back(p_since timestamp with time zone)
 RETURNS TABLE(login uuid, user_id uuid, username text, reconnected_at timestamp with time zone, died_at timestamp with time zone, last_ok_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- 1A (SOLAR-682): owner logins accepted again since p_since, with their newest death (R28)
  select l.id, l.user_id, l.username, l.reconnected_at, d.died_at, d.last_ok_at
    from plants.logins l cross join lateral plants.last_death(l.id) d
   where l.kind = 'login' and l.status = 'ok' and l.reconnected_at > p_since
$function$;
