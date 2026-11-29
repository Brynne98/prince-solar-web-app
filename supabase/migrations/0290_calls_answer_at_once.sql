-- SOLAR-690: no cron call holds pg_net's queue. On 29 Nov 01:47 SAST one history call hung on its
-- connection for its 60 s timeout and pg_net held the minute's other requests behind it, both reader
-- groups and the watchdog's re-calls included: the minute was lost for every plant. Every call_fn
-- call now asks the function to answer at once and work on in the background (serve(), errors.ts),
-- and waits at most 5 s.

CREATE OR REPLACE FUNCTION private.call_fn(p_path text, p_body jsonb DEFAULT '{}'::jsonb, p_timeout_ms integer DEFAULT 55000)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare rid bigint;
begin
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

CREATE OR REPLACE FUNCTION public.plant_bootstrap_kick(p_plant bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  acc uuid;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_net') then
    raise notice 'pg_net not enabled here - not kicking bootstrap for plant %', p_plant;
    return;
  end if;
  -- the 60 days and the kWh totals are History's queue now (SOLAR-686 H1): taken within a minute
  select account_id into acc from plants.user_plants where plant_id = p_plant limit 1;
  if acc is not null then
    -- through call_fn like every cron call: answered at once, 5 s at most in pg_net's queue (SOLAR-690)
    perform private.call_fn('poll', jsonb_build_object('account', acc));
  end if;
end $function$;
