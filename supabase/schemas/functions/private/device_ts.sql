CREATE OR REPLACE FUNCTION private.device_ts(p_text text)
 RETURNS timestamp without time zone
 LANGUAGE sql
 STABLE PARALLEL SAFE
 SET search_path TO ''
AS $function$
  -- An inverter's upload time as the brand sends it ('YYYY-MM-DD HH24:MI:SS', the plant's local time),
  -- or null when it is missing or impossible: '2026-02-30 10:00:00' and '0000-00-00 00:00:00' fit
  -- the pattern and threw 22008 in every reader that cast it (SOLAR-785). Every reader of
  -- readings.device_time goes through this one.
  select case when p_text ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$' and pg_input_is_valid(p_text, 'timestamp')
              then p_text::timestamp end
$function$;
