CREATE OR REPLACE FUNCTION private.email_due()
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-869: whether notify-email has an email to send this minute (either lane), so its cron job
  -- calls it only then. The rows public.msg_email_take would take or drop; keep them in step. Due
  -- within 5 s counts: the call reaches the take a few seconds after this look. A 429's retry is
  -- the row's not_before (msg_email_done), so it counts from then
  -- The clock, not now(): the sweeps ran first in the same transaction and can take seconds
  select exists (select 1 from msg.outbox o
                  where o.channel = 'email' and o.status = 'queued' and o.not_before <= clock_timestamp() + interval '5 seconds'
                    and (o.claimed_until is null or o.claimed_until < clock_timestamp() + interval '5 seconds')
                    and msg.email_guard(o) is distinct from 'wait');
$function$;
