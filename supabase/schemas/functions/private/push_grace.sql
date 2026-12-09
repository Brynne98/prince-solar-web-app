CREATE OR REPLACE FUNCTION private.push_grace(p_last_code integer)
 RETURNS interval
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- SOLAR-869: how long past its event's expiry a pop-up send may still go. notify-push runs only
  -- when a look finds work, so a retry planned (msg_push_done) before the expiry but due a few
  -- seconds after a look waits a run: one run, a minute. Only a send with an answer on record
  -- (last_code) is a retry; a first send, or one whose lease ran out unanswered, keeps the expiry
  select case when p_last_code is null then interval '0' else interval '1 minute' end
$function$;
