CREATE OR REPLACE PROCEDURE plants.blocks_nightly(IN p_scheduled boolean DEFAULT false)
 LANGUAGE plpgsql
AS $procedure$
-- SOLAR-790: once a night, each plant with readings in the last two days rebuilds those two days' blocks (a build that failed inside a poll, or an upload that came late,
-- lands here) and has yesterday checked (plants.day_check). One plant per commit.
-- SOLAR-829: called every minute 03:23-03:59 UTC (pg_cron runs one call of a job at a time); each
-- call claims the plants not yet tried tonight, one by one, starts none after 40 s and (a scheduled
-- call, p_scheduled) none after 03:55, so the last calls flag a plant cut off near the end. A
-- statement cancel (the server's 2-minute limit) ends only its own call; its plant, claimed before
-- its build, is not tried again tonight, and shows as failing until a night finishes it.
declare
  pl bigint;
  t1 bigint := extract(epoch from now())::bigint;
  v_night date := (now() at time zone 'UTC')::date;
  -- the night's one moment: every call that night checks the same local day, whatever its minute
  v_at timestamptz := (v_night + time '03:23') at time zone 'UTC';
  -- a scheduled call starts none after 03:55, however late it began: a plant cut off by its 2 minutes
  -- is then 3 minutes old by 03:59, when the last call flags it (a call by hand has no such end)
  last_at timestamptz := case when p_scheduled then v_at + interval '32 minutes' end;
  stop_at timestamptz := least(clock_timestamp() + interval '40 seconds', last_at);
  started int := 0;
  ok boolean;
  todo bigint[];
begin
  if not private.jobs_on() then return; end if;   -- a restored copy changes nothing
  delete from private.nightly_plants where night < v_night - 7;
  -- a plant whose latest try did not finish (cut off, or its build or check failed) is a failure on
  -- the admin page, so one that fails every night is seen
  perform public.job_check_save(coalesce((select jsonb_agg(jsonb_build_object('name', 'nightly:' || n.plant_id, 'failing', true,
                                                  'detail', jsonb_build_object('night', n.night)))
                                            from (select distinct on (x.plant_id) x.* from private.nightly_plants x
                                                   order by x.plant_id, x.night desc) n
                                           where n.done_at is null and n.tried_at < clock_timestamp() - interval '3 minutes'), '[]'));
  -- not a plant whose history is being deleted
  todo := array(select distinct r.plant_id from public.readings r
                 where r.ts >= t1 - 2 * 86400
                   and not exists (select 1 from private.history_delete_queue q where q.plant_id = r.plant_id)
                   and not exists (select 1 from private.nightly_plants n where n.night = v_night and n.plant_id = r.plant_id)
                 order by 1);
  commit;
  foreach pl in array todo loop
    -- none after the call's 40 s, but the first always starts (a slow scan never starves a call)
    exit when started > 0 and clock_timestamp() > stop_at;
    exit when clock_timestamp() > last_at;
    -- claimed before the build (another call may have it): one that ends the call is not tried again tonight
    -- (the end checked again once the insert holds its lock: a claim never lands after it)
    insert into private.nightly_plants (night, plant_id) select v_night, pl where last_at is null or clock_timestamp() <= last_at
      on conflict do nothing returning plant_id into pl;
    commit;
    continue when pl is null;
    started := started + 1;
    ok := true;
    -- a delete queued since the list was read (or done since: no readings left): the plant is left
    -- to it, unclaimed
    perform private.history_fence();
    if private.history_deleting(pl)
       or not exists (select 1 from public.readings r where r.plant_id = pl and r.ts >= t1 - 2 * 86400) then
      delete from private.nightly_plants where night = v_night and plant_id = pl;
      commit;
      continue;
    end if;
    begin
      -- up to an hour ago: the poll is building the newest blocks
      perform plants.blocks_build(pl, t1 - 2 * 86400, t1 - 3600);
    exception when others then
      -- one plant's failure does not stop the rest
      raise warning 'blocks_nightly % failed: %', pl, sqlerrm;
      ok := false;
    end;
    begin
      -- yesterday, finished, judged against the inverters' own counters; a check that fails keeps
      -- the rebuild
      perform plants.day_check(pl, (v_at at time zone plants.tz(pl))::date - 1);
    exception when others then
      raise warning 'day_check % failed: %', pl, sqlerrm;
      ok := false;
    end;
    if ok then
      update private.nightly_plants set done_at = clock_timestamp() where night = v_night and plant_id = pl;
      -- finished again: its failure clears
      if exists (select 1 from private.job_checks c where c.name = 'nightly:' || pl and c.failing) then
        perform public.job_check_save(jsonb_build_array(jsonb_build_object('name', 'nightly:' || pl, 'failing', false,
                                                                           'detail', jsonb_build_object('night', v_night))));
      end if;
    end if;
    commit;
  end loop;
end $procedure$;
