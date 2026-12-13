CREATE OR REPLACE FUNCTION plants.now_on_seat()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p bigint := coalesce(to_jsonb(new)->>'plant', to_jsonb(new)->>'plant_id')::bigint;
        lt text := current_setting('lock_timeout');
begin
  -- SOLAR-968: a plant chosen or let go (billing.seats), or its readings started again
  -- (private.plant_alert_state.started_at: a plan back), reads Setting up or Paused at once, not at
  -- its next due build. Run at commit (deferred), so the build sees all the transaction wrote.
  -- Once per plant per transaction: every row has changed by then, so the first build sees them all.
  if position(',' || p || ',' in coalesce(current_setting('plants.seat_built', true), '')) > 0 then
    return null;
  end if;
  perform set_config('plants.seat_built', coalesce(nullif(current_setting('plants.seat_built', true), ''), ',') || p || ',', true);
  if exists (select 1 from plants.plants x where x.id = p) then
    -- A failed build never fails the transaction: it is left for the job's next minute
    begin
      -- the status only, the trends left to the job (as poll_commit_v2: a build with them took
      -- 12-22 s at times); never waits for another build (SOLAR-934). An account's own choice is built
      -- here: up to 10 plants, as a Family plan swapping all 5 closes 5 seats and opens 5; past that (a
      -- batch job's many seats) each is only marked due
      if array_length(string_to_array(trim(both ',' from current_setting('plants.seat_built')), ','), 1) <= 10
         and pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(p::text)) then
        -- a row another transaction holds (its plant locked first) is waited for 500 ms at most,
        -- under the 1 s deadlock check, so this side gives up first in any cycle; then marked due
        perform set_config('lock_timeout', '500ms', true);
        perform plants.now_save(p, now(), false, false);
        perform set_config('lock_timeout', lt, true);
      else
        perform plants.now_due(p);
      end if;
    exception when others then
      raise warning 'plants.now_on_seat %: %', p, sqlerrm;
      perform plants.now_due(p);
    end;
  end if;
  return null;
end $function$;
