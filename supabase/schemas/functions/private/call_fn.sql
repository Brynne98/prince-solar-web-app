CREATE OR REPLACE FUNCTION private.call_fn(p_path text, p_body jsonb DEFAULT '{}'::jsonb, p_timeout_ms integer DEFAULT 55000)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare rid bigint;
begin
  -- a restored or cloned database calls nothing until our functions answer it (private.jobs_on, 0336);
  -- job-check still goes out: the functions' answer to it is what turns the jobs on
  if p_path <> 'job-check' and not private.jobs_on() then return null; end if;
  -- The function answers at once (x-run-background, serve() in errors.ts) and works on in the
  -- background, and no call waits more than 5 s: pg_net held a minute's other requests behind one
  -- that hung for its 60 s timeout, and the reader's groups with them (29 Nov 01:47 SAST, SOLAR-690).
  p_timeout_ms := least(p_timeout_ms, 5000);
  rid := net.http_post(
    url := private.functions_url() || '/' || p_path,
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || (select decrypted_secret from vault.decrypted_secrets where name = 'service_role_key'),
      'Content-Type', 'application/json',
      'x-run-background', '1'),
    body := p_body,
    timeout_milliseconds := p_timeout_ms);
  insert into private.fn_calls (id, fn, shard, timeout_ms)
  values (rid, split_part(split_part(p_path, '?', 1), '/', 1) || coalesce(':' || (p_body ->> 'task'), ''), (p_body ->> 'shard')::int, p_timeout_ms)
  on conflict (id) do nothing;
  return rid;
end $function$;
