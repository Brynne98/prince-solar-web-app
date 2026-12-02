CREATE OR REPLACE FUNCTION plants.now_save(p_plant bigint, p_at timestamp with time zone DEFAULT now(), p_full boolean DEFAULT false, p_trends boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o plants.now; n plants.now; d date; s jsonb;
begin
  -- the trends' past days, the long part of the job's 5-minute work, are read before the lock, so a
  -- poll's save of the plant waits for the short part only; now_build reads them again unless the
  -- moment and the finished days are still these (SOLAR-746)
  if p_trends then
    s := (select jsonb_build_object('at', x.at, 'tr', x.tr, 's', plants.trend_slices(p_plant, p_at, x.tr, x.lo))
            from (select extract(epoch from p_at)::bigint as at, n2.base->'tr' as tr, (n2.answer->>'dayStart')::bigint as lo
                    from plants.now n2 where n2.plant = p_plant and n2.trends_at < p_at - interval '290 seconds'
                                         and (n2.answer->>'nextMidnight')::bigint > extract(epoch from p_at)) x);
  end if;
  -- one build at a time per plant: the G3 counters count each minute once
  perform pg_advisory_xact_lock(hashtext('plants.now'), hashtext(p_plant::text));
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
  n := plants.now_build(p_plant, o, p_at, p_full, p_trends, d, s);
  insert into plants.now values (n.*)
  on conflict (plant) do update set
    answer = excluded.answer, due_at = excluded.due_at, built_at = excluded.built_at, first_read = excluded.first_read,
    grid_on_at = excluded.grid_on_at, grid_on_from = excluded.grid_on_from, grid_off_n = excluded.grid_off_n,
    grid_seen_ts = excluded.grid_seen_ts, trends = excluded.trends, trends_at = excluded.trends_at, sums = excluded.sums,
    flows = excluded.flows, base = excluded.base;
  return n.answer;
end $function$;
