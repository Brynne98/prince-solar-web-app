CREATE OR REPLACE PROCEDURE private.holds_refresh_all()
 LANGUAGE plpgsql
AS $procedure$
-- SOLAR-790, hourly: the holds of every plant with readings or brand history samples in the last day
-- (private.holds_refresh). One plant per commit, each behind the history fence, so a history delete
-- never finds its holds written back.
declare
  pl bigint;
  t1 bigint := extract(epoch from now())::bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy changes nothing
  for pl in select x.plant_id from (select distinct i.plant_id from plants.inverter_info i where i.plant_id is not null) x
             where (exists (select 1 from public.readings r where r.plant_id = x.plant_id and r.ts >= t1 - 86400)
                    or exists (select 1 from public.inverter_history h where h.plant_id = x.plant_id and h.ts >= t1 - 86400))
               and not exists (select 1 from private.history_delete_queue q where q.plant_id = x.plant_id)
             order by 1 loop
    perform private.history_fence();
    if private.history_deleting(pl) then commit; continue; end if;
    begin
      perform private.holds_refresh(pl, t1);
    exception when others then
      -- one plant's failure does not stop the rest
      raise warning 'holds_refresh % failed: %', pl, sqlerrm;
    end;
    commit;
  end loop;
end $procedure$;
