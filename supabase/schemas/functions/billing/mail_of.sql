CREATE OR REPLACE FUNCTION billing.mail_of(q email_queue)
 RETURNS billing.mail
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'billing', 'pg_temp'
AS $function$
  select row((q.data->>'account')::uuid, q.kind, (q.data->>'invoice')::uuid, q.data->>'ref', q.key, q.due_at,
             (q.data->>'expires_at')::timestamptz, (q.data->>'ended_at')::timestamptz, q.created_at)::billing.mail
$function$;
