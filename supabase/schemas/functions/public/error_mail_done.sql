CREATE OR REPLACE FUNCTION public.error_mail_done(p_key text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- a check counts as mailed once its email went, so one that can't go shows as waiting (SOLAR-758)
  insert into private.error_mailed (fn, kind, mailed_at)
  select 'check', i->>'kind', now()
    from private.error_mail_state s cross join jsonb_array_elements(s.pending->'items') i
   where s.id and s.pending_key = p_key and i->>'fn' = 'check'
  on conflict (fn, kind) do update set mailed_at = excluded.mailed_at;
  update private.error_mail_state set pending = null, pending_key = null where id and pending_key = p_key
$function$;
