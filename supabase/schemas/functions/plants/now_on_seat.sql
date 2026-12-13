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
  if exists (select 1 from plants.plants p where p.id = new.plant) then
    begin
      perform plants.now_save_soon(new.plant);
    exception when others then
      raise warning 'plants.now_on_seat %: %', new.plant, sqlerrm;
    end;
  end if;
  return null;
end $function$;
