CREATE OR REPLACE FUNCTION private.push_grace()
 RETURNS interval
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-869: how long past its event's expiry a pop-up retry may still go. notify-push runs only
  -- when a look finds work, so a retry planned (msg_push_done) before the expiry but due a few
  -- seconds after a look waits a run: one run, a minute. Retries only: a first send keeps the
  -- expiry itself (msg.push_guard)
  select interval '1 minute'
$function$;
