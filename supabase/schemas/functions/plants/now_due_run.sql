CREATE OR REPLACE PROCEDURE plants.now_due_run(IN p_limit integer DEFAULT 2000)
 LANGUAGE plpgsql
AS $procedure$
declare p bigint; k int := 0;
begin
  for p in
    select x.plant from plants.now x where x.due_at <= now()
    union
    select s.plant_id from plants.settings s where not exists (select 1 from plants.now x where x.plant = s.plant_id)
    order by 1 limit p_limit
  loop
    begin
      perform plants.now_save(p, clock_timestamp());
    exception when others then
      raise warning 'plants.now_save %: %', p, sqlerrm;
    end;
    commit;
    k := k + 1;
  end loop;
end $procedure$;
