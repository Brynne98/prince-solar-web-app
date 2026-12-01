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
  -- SOLAR-735: today's kept sums only grow forward. Minutes banked behind them, whatever queued
  -- the refill and however its step ends, sum today again at once. The build's lock first, so
  -- no build moves the kept sums past these minutes between this look and the commit; a build
  -- holds it for well under a second, the 5 s only spares a slow one a refill's retry
  if n > 0 then
    perform set_config('lock_timeout', '5s', true);
    perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(pl::text));
  end if;
  if n > 0 and exists (
       select 1 from plants.now o, jsonb_array_elements(p_rows) r
        where o.plant = pl and (r->>'ts')::bigint < (o.sums->>'upto')::bigint
          and (r->>'ts')::bigint >= public.day_start_epoch_tz((o.sums->>'day')::date, plants.tz(pl))) then
    perform plants.now_save(pl, greatest(p_at, clock_timestamp()), true);
  end if;
  return n;
end $function$;
