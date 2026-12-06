-- SOLAR-771: a reader's save (poll_commit_v2) built each plant's answer (plants.now_save) and
-- waited for any other build of it. The job's build with trends (plants.now_due_run) took 12-22 s at
-- times (5 Dec 09:33, 6 Dec 10:38 UTC): every save of that minute hit its statement timeout and its
-- readings were lost. Now the save never waits: when another build holds the plant, it marks the
-- plant due now and the job's next minute builds it from all saved readings. now_save keeps that
-- mark when the build running at the time writes its own due time.
-- Going back: poll_commit_v2 as 0320 left it, now_save as 0328 did.

begin;
set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.poll_commit_v2(p_versions jsonb, p_account uuid, p_ts bigint, p_readings jsonb, p_strings jsonb, p_agg jsonb, p_meta jsonb, p_inverters jsonb, p_access text, p_expires bigint, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_temp'
AS $function$
declare
  ok bigint[];
  out jsonb;
  pl record;
begin
  if not billing.is_live() then
    return public.poll_commit(p_account, p_ts, p_readings, p_strings, p_agg, p_meta, p_inverters, p_access, p_expires);
  end if;
  -- SOLAR-688: every save names the login it read through
  if p_account is null then raise exception 'poll_commit_v2: no login' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(1, hashtext(p_account::text));
  for pl in select bp.id, (select f.history_purged_at from billing.plant_facts f where f.plant = bp.id) is not null as purged from plants.plant_info bp
             where bp.id in (select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k)
             order by bp.id loop
    if pl.purged then
      perform 1 from plants.plant_info where id = pl.id for no key update;
    else
      perform 1 from plants.plant_info where id = pl.id for share;
    end if;
  end loop;
  -- R20: the database's clock, after the locks; SOLAR-688: and this login still a route to each plant
  ok := billing.write_allowed(p_versions, greatest(p_at, clock_timestamp()), p_account);
  -- the token is saved whatever happens to the readings: the fetch may have refreshed it
  perform set_config('billing.guarded', 'on', true);
  out := public.poll_commit(p_account, p_ts, billing.only_plants(p_readings, ok), billing.only_plants(p_strings, ok),
                            billing.only_plants(p_agg, ok), billing.only_plants(p_meta, ok),
                            -- a refused plant's inverters keep their login (SOLAR-688)
                            (select coalesce(jsonb_agg(e), '[]'::jsonb) from jsonb_array_elements(coalesce(p_inverters, '[]'::jsonb)) e
                              where nullif(e->>'plant_id', '') is null or not (coalesce(p_versions, '{}') ? (e->>'plant_id'))
                                 or (e->>'plant_id')::bigint = any (ok)),
                            p_access, p_expires);
  perform set_config('billing.guarded', 'off', true);
  -- new readings on a deleted plant: it has history again, so the delete date and "History
  -- deleted" go
  update billing.plant_facts set history_purged_at = null
   where history_purged_at is not null and plant = any (ok)
     and plant in (select (e->>'plant_id')::bigint from jsonb_array_elements(coalesce(p_readings, '[]'::jsonb)) e
                union select (e->>'plant_id')::bigint from jsonb_array_elements(coalesce(p_agg, '[]'::jsonb)) e);
  -- each plant's answer, built from what was just saved (SOLAR-705), the trends left to the job.
  -- SOLAR-771: never waits for another build of it (the job's with trends took 12-22 s at times):
  -- the save timed out and the minute's readings were lost. Busy, the plant is due now instead: the
  -- job's next minute builds it from all saved readings (plants.now_save keeps this due time)
  for pl in select distinct (e->>'plant_id')::bigint as id
              from jsonb_array_elements(coalesce(billing.only_plants(p_agg, ok), '[]'::jsonb)) e order by 1 loop
    if pg_try_advisory_xact_lock(hashtext('plants.now'), hashtext(pl.id::text)) then
      perform plants.now_save(pl.id, now(), false, false);
    else
      -- the mark never waits either: a row held by a build's last write is skipped (that build
      -- commits at once; the next minute's save builds it again)
      update plants.now set due_at = least(due_at, now())
       where plant = (select x.plant from plants.now x where x.plant = pl.id for update skip locked);
    end if;
  end loop;
  return out || jsonb_build_object('refused', to_jsonb(array(
    select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k where k::bigint <> all (ok) order by 1)));
end $function$;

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

commit;
