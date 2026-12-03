CREATE OR REPLACE FUNCTION private.admin_server()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- the last snapshot's size and connections; growth a day, from the oldest row kept, once a day apart
  select jsonb_build_object('at', l.at, 'bytes', l.db_bytes, 'connections', l.data->'connections', 'connections_max', l.data->'connections_max',
           'growth', (select round((l.db_bytes - f.db_bytes) / (extract(epoch from l.at - f.at) / 86400))
                        from (select * from private.admin_snapshot order by at limit 1) f where f.at <= l.at - interval '1 day'))
    from (select * from private.admin_snapshot order by at desc limit 1) l
$function$;
