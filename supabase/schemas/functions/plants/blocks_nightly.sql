CREATE OR REPLACE PROCEDURE plants.blocks_nightly()
 LANGUAGE plpgsql
AS $procedure$
-- SOLAR-790: once a night, each plant with readings in the last two days learns its inverters' caps
-- and rebuilds those two days' blocks: a build that failed inside a poll, or an upload that came
-- late, lands here. One plant per commit.
declare
  pl bigint;
  t1 bigint := extract(epoch from now())::bigint;
begin
  for pl in select distinct r.plant_id from public.readings r where r.ts >= t1 - 2 * 86400 order by 1 loop
    perform plants.inverter_facts_learn(pl);
    perform plants.blocks_build(pl, t1 - 2 * 86400, t1);
    commit;
  end loop;
end $procedure$;
