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
