CREATE OR REPLACE PROCEDURE plants.blocks_nightly()
 LANGUAGE plpgsql
AS $procedure$
-- SOLAR-790: once a night, each plant with readings in the last two days learns its inverters' caps,
-- rebuilds those two days' blocks (a build that failed inside a poll, or an upload that came late,
-- lands here) and has yesterday checked (plants.day_check). One plant per commit.
declare
  pl bigint;
  t1 bigint := extract(epoch from now())::bigint;
begin
  if not private.jobs_on() then return; end if;   -- a restored copy changes nothing
  -- not a plant whose history is being deleted
  for pl in select distinct r.plant_id from public.readings r
             where r.ts >= t1 - 2 * 86400
               and not exists (select 1 from private.history_delete_queue q where q.plant_id = r.plant_id)
             order by 1 loop
    perform plants.inverter_facts_learn(pl);
    -- up to an hour ago: the poll is building the newest blocks
    perform plants.blocks_build(pl, t1 - 2 * 86400, t1 - 3600);
    -- yesterday, finished, judged against the inverters' own counters
    perform plants.day_check(pl, (now() at time zone plants.tz(pl))::date - 1);
    commit;
  end loop;
end $procedure$;
