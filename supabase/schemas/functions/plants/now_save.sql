CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; ox xid; n plants.now; d date;
begin
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
  -- the row's version, read before the row: a reader's due mark after this changes it, even when
  -- due_at stays. A mark landing between the two reads counts as after (kept, never lost)
  select x.xmin into ox from plants.now x where x.plant = p_plant;
  select * into o from plants.now where plant = p_plant;
  -- a build stamped later is already saved (a job that took the lock first, though this save
  -- began before it): build again at that moment, never back in time. The lock orders the builds,
  -- and each reads what was saved before it took the lock, so this one sees all that one saw and
  -- this save's own readings too; skipping lost them until the next build (SOLAR-716)
  p_at := greatest(p_at, o.built_at);
  -- the plant's day, worked out here and nowhere else in a build: after the lock and the line above,
  -- as a save begun before midnight may be built after it (SOLAR-753)
  d := (p_at at time zone plants.tz(p_plant))::date;
  -- SOLAR-715: the build that turns the day has yesterday's row to count, before the day job
  -- comes round (plants.day_energy_run builds it again as its last minutes land). Never waits on
  -- the day job: the plant's day-row lock, tried (the job takes it before it writes a row). The
  -- job runs at 2-27/5 and 32-57/5 past the hour for at most 40 s, so it never holds it at a
  -- plant's midnight in a zone on the hour or half hour
  if not exists (select 1 from plants.day_energy e where e.plant_id = p_plant and e.day = d - 1)
     and (select x.due and x.minutes from plants.past_days(p_plant, d - 1, p_at) x)
     and pg_try_advisory_xact_lock(hashtext('plants.day_energy'), hashtext(p_plant::text)) then
    insert into plants.day_energy select r.* from plants.day_figures(p_plant, d - 1) r on conflict (plant_id, day) do nothing;
  end if;
  n := plants.now_build(p_plant, o, p_at, p_full, p_trends, d);
  insert into plants.now as cur values (n.*)
  on conflict (plant) do update set
    -- a reader's save that found this build running marked the plant due (SOLAR-771): kept, as this
    -- build may not have seen that save's readings
    answer = excluded.answer,
    due_at = case when ox is null or not (cur.xmin = ox) then least(cur.due_at, excluded.due_at) else excluded.due_at end, built_at = excluded.built_at, first_read = excluded.first_read,
    grid_on_at = excluded.grid_on_at, grid_on_from = excluded.grid_on_from, grid_off_n = excluded.grid_off_n,
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums,
    flows = excluded.flows, base = excluded.base;
  return n.answer;
end $function$;
