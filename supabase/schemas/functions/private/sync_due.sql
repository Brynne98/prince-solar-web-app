CREATE OR REPLACE FUNCTION private.sync_due(p_at timestamp with time zone DEFAULT now())
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-1008: whether plant-sync has any login due this minute or a share login ready to retry,
  -- matching runSync() in _shared/sidejobs.ts (sync_logins_due + share_retry_due).
  select exists (
    select 1 from public.sync_logins_due(extract(epoch from date_trunc('minute', p_at))::bigint)
  )
  -- A retry may cross 55 minutes between cron and the side-job window. The
  -- worker calls share_retry_due() again at execution, never retrying early.
  or plants.share_retry_at(date_trunc('minute', p_at) + interval '40 seconds') is not null;
$function$;
