CREATE OR REPLACE FUNCTION plants.now_banked(p_plant bigint, p_rows jsonb, p_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- SOLAR-735: today's kept sums only grow forward. Minutes banked behind them (p_rows), whatever
  -- queued the refill and however its step ends, sum today again at once. The build's lock first, so
  -- no build moves the kept sums past these minutes between this look and the commit. Tried, never
  -- waited for while the bank holds the plant (SOLAR-935): another build holding it, the plant is due
  -- now, and that next build sums today again, as a block behind its kept sums was built since
  if not pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text)) then
    perform plants.now_save_soon(p_plant, greatest(p_at, clock_timestamp()), true);
    return;
  end if;
  if exists (select 1 from plants.now o, jsonb_array_elements(p_rows) r
              where o.plant = p_plant and (r->>'ts')::bigint < (o.sums->>'upto')::bigint
                and (r->>'ts')::bigint >= public.day_start_epoch_tz((o.sums->>'day')::date, plants.tz(p_plant))) then
    perform plants.now_save(p_plant, greatest(p_at, clock_timestamp()), true);
  end if;
end $function$;
