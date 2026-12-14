CREATE OR REPLACE FUNCTION plants.share_retry_at(p_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select a.id from plants.logins a
   where a.kind = 'share' and a.status = 'needs_reconnect'
     and coalesce((select max(e.at) from plants.login_events e
                    where e.account_id = a.id and e.event = 'died'), '-infinity') < p_at - interval '55 minutes'
$function$;
