CREATE OR REPLACE FUNCTION plants.now_due(p_limit integer DEFAULT 2000)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p bigint; k int := 0; failed int := 0;
begin
  for p in
    select x.plant from plants.now x where x.due_at <= now()
    union
    select s.plant_id from plants.settings s where not exists (select 1 from plants.now x where x.plant = s.plant_id)
    order by 1 limit p_limit
  loop
    begin
      perform plants.now_save(p, clock_timestamp());   -- this plant's moment, not the job's start
      k := k + 1;
    exception when others then
      failed := failed + 1;
      raise warning 'plants.now_save %: %', p, sqlerrm;
    end;
  end loop;
  return jsonb_build_object('built', k, 'failed', failed);
end $function$;
