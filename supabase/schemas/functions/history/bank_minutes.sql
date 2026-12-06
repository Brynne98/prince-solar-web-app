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
  if p_source = 'plantfeed' then
    -- the plant feed's minutes (plant sums, + = charging): kept as long as the raw readings (SOLAR-790
    -- plan 3b; private.rollup_old_days drops them), the input of their blocks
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
  else
    perform set_config('billing.guarded', 'on', true);
    n := public.q_insert_recovered(pl, p_rows, p_source);
    perform set_config('billing.guarded', 'off', true);
  end if;
  -- a build holds the plant's locks for well under a second; the 5 s only spares a slow one a refill's retry
  if n > 0 then perform set_config('lock_timeout', '5s', true); end if;
  -- the plant feed's minutes are plant sums: their blocks, where no inverter's own covers them (SOLAR-790)
  if n > 0 and p_source = 'plantfeed' then
    perform plants.minute_blocks(pl, (select min((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r),
                                     (select max((r->>'ts')::bigint) from jsonb_array_elements(p_rows) r) + 1);
  end if;
  if n > 0 then
    perform plants.now_banked(pl, p_rows, p_at);
  end if;
  return n;
end $function$;
