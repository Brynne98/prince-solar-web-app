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
  or public.share_retry_due() is not null;
$function$;
