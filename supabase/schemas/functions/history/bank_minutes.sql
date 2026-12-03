CREATE OR REPLACE FUNCTION history.bank_minutes(p_id bigint, p_claim uuid, p_rows jsonb, p_source text, p_at timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '1s'
 SET statement_timeout TO '10s'
AS $function$
declare pl bigint := history.held('day', p_id, p_claim, p_at); n int;
begin
  perform set_config('billing.guarded', 'on', true);
  n := public.q_insert_recovered(pl, p_rows, p_source);
  perform set_config('billing.guarded', 'off', true);
  -- a build holds the plant's lock for well under a second; the 5 s only spares a slow one a refill's retry
  if n > 0 then
    perform set_config('lock_timeout', '5s', true);
    perform plants.now_banked(pl, p_rows, p_at);
  end if;
  return n;
end $function$;
