CREATE OR REPLACE FUNCTION public.sync_logins_due(p_ts bigint)
 RETURNS TABLE(id uuid, user_id uuid, username text, brand text, access_token text, access_expires_at bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select l.id, l.user_id, l.username, l.brand, tk.access_token, tk.access_expires_at
    from plants.login_info l
    join plants.login_tokens tk on tk.id = l.id
   where l.status = 'ok'
     and ((('x' || lpad(right(replace(l.id::text, '-', ''), 12), 16, '0'))::bit(64)::bigint / 10) % 1440)
         = ((((p_ts / 60) % 1440) + 1440) % 1440)
   order by l.id
$function$;
