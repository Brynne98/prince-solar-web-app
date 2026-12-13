CREATE OR REPLACE FUNCTION plants.now_on_seat()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- SOLAR-968: a plant chosen or let go reads Setting up or Paused at once, not at its next due build.
  -- Run at commit (deferred), so the build sees the history import the same transaction opened.
  -- A failed build never fails the choice: it is left for the job's next minute.
  -- Once per plant per transaction: every row has changed by then, so the first build sees them all.
  if position(',' || new.plant || ',' in coalesce(current_setting('plants.seat_built', true), '')) > 0 then
    return null;
  end if;
  perform set_config('plants.seat_built', coalesce(nullif(current_setting('plants.seat_built', true), ''), ',') || new.plant || ',', true);
  if exists (select 1 from plants.plants p where p.id = new.plant) then
    begin
      perform plants.now_save_soon(new.plant);
    exception when others then
      raise warning 'plants.now_on_seat %: %', new.plant, sqlerrm;
    end;
  end if;
  return null;
end $function$;
