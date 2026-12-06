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
  -- SOLAR-790 plan 3b: only the plant feed's minutes are banked (the inverters' own history goes to
  -- their blocks, history.bank_extras and build_day); public.agg_minute is no longer written. A day
  -- step of the edge function from before (deployed after the database) still sends its spine as
  -- 'invhistory': taken as nothing, so its step goes on
  if p_source = 'invhistory' then return 0; end if;
  if p_source is distinct from 'plantfeed' then
    raise exception 'history.bank_minutes: unknown source %', p_source;
  end if;
  -- the plant feed's minutes (plant sums, + = charging): kept as long as the raw readings
  -- (private.rollup_old_days drops them), the input of their blocks
  with ins as (
    insert into plants.feed_minute as f (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc)
    select pl, (r->>'ts')::bigint,
           nullif(r->>'pv_w','')::integer,   nullif(r->>'load_w','')::integer,
           nullif(r->>'batt_w','')::integer, nullif(r->>'grid_w','')::integer,
           nullif(r->>'soc','')::integer
      from jsonb_array_elements(p_rows) r
    on conflict (plant_id, ts) do update
      set pv_w = excluded.pv_w, load_w = excluded.load_w, batt_w = excluded.batt_w,
          grid_w = excluded.grid_w, soc = excluded.soc
    returning 1)
  select count(*) into n from ins;
  if n > 0 then
    -- a build holds the plant's locks for well under a second; the 5 s only spares a slow one a refill's retry
    perform set_config('lock_timeout', '5s', true);
    -- the plant feed's minutes are plant sums: their blocks, where no inverter's own covers them (SOLAR-790)
    perform plants.minute_blocks(pl, (select min((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r),
                                     (select max((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r) + 1);
    perform plants.now_banked(pl, p_rows, p_at);
  end if;
  return n;
end $function$;
