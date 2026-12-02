-- SOLAR-753: two wrong figures, each proven on a local database.
--   plants.base_version  an older month's correction stamped before the newest month's sync left
--                        year and lifetime as they were until the next day
--   plants.now_save      a save begun before midnight and built after it looked for the day
--                        before yesterday's row, so yesterday was missing until the next build

CREATE OR REPLACE FUNCTION plants.base_version(p_plant bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- what plants.now_base was built from (SOLAR-715): the day rows (the sum of their build times,
  -- so a row rebuilt with an older stamp than the newest still counts; count) and the brand's
  -- month rows (the same of their sync times, SOLAR-753). Any change builds the base again.
  select jsonb_build_array(
    (select sum(extract(epoch from e.built_at)) from plants.day_energy e where e.plant_id = p_plant),
    (select count(*) from plants.day_energy e where e.plant_id = p_plant),
    (select sum(extract(epoch from pe.synced_at)) from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month'),
    (select count(*) from public.plant_energy pe where pe.plant_id = p_plant and pe.bucket = 'month'))
$function$;

CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; n plants.now; d date;
begin
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  select * into o from plants.now where plant = p_plant;
  -- a build stamped later is already saved (a job that took the lock first, though this save
  -- began before it): build again at that moment, never back in time. The lock orders the builds,
  -- and each reads what was saved before it took the lock, so this one sees all that one saw and
  -- this save's own readings too; skipping lost them until the next build (SOLAR-716)
  p_at := greatest(p_at, o.built_at);
  -- the day this build is in, after the line above: a save begun before midnight may be built after it (SOLAR-753)
  d := (p_at at time zone plants.tz(p_plant))::date;
  -- SOLAR-715: the build that turns the day has yesterday's row to count, before the day job
  -- comes round (plants.day_energy_run builds it again as its last minutes land). Never waits on
  -- the day job: the plant's day-row lock, tried (the job takes it before it writes a row). The
  -- job runs at 2-27/5 and 32-57/5 past the hour for at most 40 s, so it never holds it at a
  -- plant's midnight in a zone on the hour or half hour
  if pg_try_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(p_plant::text))
     and not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = d - 1)
     and not exists (select 1 from private.history_delete_queue q where q.plant_id = p_plant)
     and exists (select 1 from public.agg_minute a where a.plant_id = p_plant
                    and a.ts >= public.day_start_epoch_tz(d - 1, plants.tz(p_plant))
                    and a.ts < public.day_start_epoch_tz(d, plants.tz(p_plant))) then
    insert into plants.day_energy select r.* from plants.day_figures(p_plant, d - 1) r on conflict (plant_id, day) do nothing;
  end if;
  n := plants.now_build(p_plant, o, p_at, p_full, p_trends);
  insert into plants.now values (n.*)
  on conflict (plant) do update set
    answer = excluded.answer, due_at = excluded.due_at, built_at = excluded.built_at, first_read = excluded.first_read,
    grid_on_at = excluded.grid_on_at, grid_on_from = excluded.grid_on_from, grid_off_n = excluded.grid_off_n,
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums,
    flows = excluded.flows, base = excluded.base;
  return n.answer;
end $function$;
