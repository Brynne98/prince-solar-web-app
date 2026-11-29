CREATE OR REPLACE FUNCTION billing.outbox_put(p_account uuid, p_key text, p_invoice uuid, p_ref text, p_dedupe text, p_not_before timestamp with time zone, p_expires timestamp with time zone, p_at timestamp with time zone, p_ended timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS void
 LANGUAGE sql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  -- Billing says "send this"; the message queue sends it (SOLAR-682). The row's facts stay in
  -- data, and billing.mail_check decides at send time.
  insert into public.email_queue (user_id, kind, key, data, priority, due_at, created_at)
  select a.user_id, p_key, p_dedupe,
         jsonb_strip_nulls(jsonb_build_object('account', p_account, 'invoice', p_invoice, 'ref', p_ref,
                                              'expires_at', p_expires, 'ended_at', p_ended)),
         0, p_not_before, p_at
    from billing.accounts a where a.id = p_account and a.user_id is not null
  on conflict do nothing
$function$;
