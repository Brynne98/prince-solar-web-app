-- ============================================================================
-- 0320 — the reader's save checks this login is still a route to each plant (SOLAR-688).
--
-- poll_commit_v2 asked billing.write_allowed whether each plant is read now, not whether the
-- login the minute was read through is still one of its routes. A minute read through a login
-- whose route had ended (the plant left its list, the login stopped, its account's seat closed)
-- was saved while another route to the plant was live.
-- write_allowed takes the login (p_lane, optional: guard_write's callers pass none) and checks
-- it against the routes as billing.reading_routes has them, after the save's locks.
-- The new argument changes the signature: dropped and made again, execute for postgres only,
-- as before.
-- ============================================================================

drop function billing.write_allowed(jsonb, timestamp with time zone);

CREATE OR REPLACE FUNCTION billing.write_allowed(p_versions jsonb, p_at timestamp with time zone, p_lane uuid DEFAULT NULL::uuid)
 RETURNS bigint[]
 LANGUAGE plpgsql
 SET search_path TO 'billing', 'pg_temp'
AS $function$
declare
  ok bigint[] := '{}';
  p record;
begin
  for p in select bp.id, bp.version from plants.plant_info bp
            where bp.id in (select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k)
            order by bp.id for share
  loop
    if p.version = (p_versions->>(p.id::text))::bigint
       and (billing.plant_state(p.id, p_at)->>'read_now')::boolean
       -- SOLAR-688: read through p_lane, that login must still be one of the plant's routes, as
       -- billing.reading_routes has them: an open seat of a live account that lists the plant on
       -- this login, or claimed it while this is the brand's share login
       and (p_lane is null or exists (
             select 1 from billing.seats s cross join lateral billing.account_status(s.account, p_at) st
              where s.plant = p.id and s.chosen_at <= p_at and (s.closed_at is null or s.closed_at > p_at)
                and st.state in ('trialing', 'active', 'past_due') and not st.must_choose
                and (exists (select 1 from plants.login_info l join plants.list_info lp on lp.login = l.id
                              where l.id = p_lane and l.account = s.account and l.status = 'ok'
                                and lp.plant = p.id and lp.gone_at is null)
                     or (exists (select 1 from plants.claim_info c where c.plant = p.id and c.account = s.account)
                         and exists (select 1 from plants.login_info sa where sa.id = p_lane and sa.kind = 'share'
                                        and sa.status = 'ok' and sa.brand = plants.brand_of(p.id)))))) then
      ok := ok || p.id;
    end if;
  end loop;
  return ok;
end $function$;

revoke all on function billing.write_allowed(jsonb, timestamp with time zone, uuid) from public, anon, authenticated, service_role;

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
  -- each plant's answer, built from what was just saved (SOLAR-705), the trends left to the job
  perform plants.now_save(x.plant, now(), false, false)
     from (select distinct (e->>'plant_id')::bigint as plant
             from jsonb_array_elements(coalesce(billing.only_plants(p_agg, ok), '[]'::jsonb)) e) x order by x.plant;
  return out || jsonb_build_object('refused', to_jsonb(array(
    select k::bigint from jsonb_object_keys(coalesce(p_versions, '{}')) k where k::bigint <> all (ok) order by 1)));
end $function$;
