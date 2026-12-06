-- SOLAR-425: an admin (private.admins) also sees, read-only, every plant another person can read
-- now, so every kind of setup can be looked at in the app. Decided 8 Nov (Brynne), done without a
-- stored row: no seat, so nothing counts toward the admin's plan or bill, the plant is polled once
-- as before, and it goes by itself when the owner removes it, his plan ends or he deletes the account.
-- Left out: test users (private.test_users), fake plants (brand mock) and plants the admin has
-- linked himself (those stay his own).
-- Only reads widen: public.my_plant(p) lets an admin read such a plant. Writes check
-- my_plant_ids() (api_plant_settings_set) or the caller's own seats and logins, so they are refused
-- as before. The bell, alerts, emails and push read my_plant_ids() or seats: nothing for these plants.
-- api_me and api_plant_states list them after the admin's own, marked view: true.
-- Also: my_plant trusts a missing token only off the API (not for anon or authenticated), and the
-- two readers that were not definers (api_history_earliest, api_trends_by_hour) now are, so an
-- admin's view reads past the tables' row rules after my_plant has let it in.
-- Going back: 0204's my_plant, the live my_plant_ids, 0384's api_me, 0404's api_plant_states, the
-- live api_overview, api_history_earliest and api_trends_by_hour, then drop private.readable_seats
-- and private.admin_view_plants.

begin;
set local lock_timeout = '5s';

-- my_plant_ids' rule, for any one person, apart so the admin view uses the very same rule. A plain
-- SQL table function (no definer, no search_path), so the planner inlines it in my_plant_ids as the
-- query it was. Only the server's own functions may run it.
CREATE OR REPLACE FUNCTION private.readable_seats(p_user uuid)
 RETURNS TABLE(plant bigint, account uuid)
 LANGUAGE sql
 STABLE
AS $function$
  select se.plant, a.id from billing.seats se join billing.accounts a on a.id = se.account
    join plants.plant_info p on p.id = se.plant
   where a.user_id = p_user and se.closed_at is null and (select f.history_purged_at from billing.plant_facts f where f.plant = p.id) is null
     and not private.history_deleting(se.plant)                                -- 0277
     -- a share removed or a plant gone from the login: hidden; its history stays and shows again
     and billing.has_route(a.id, se.plant, false)
     -- not paying (ended, or over its places): its own history only, never a plant another
     -- account keeps, whose seat here never closes (it would see that payer's readings for good)
     and ((select st.state in ('trialing', 'active', 'past_due') and not st.must_choose
             from billing.account_status(a.id, now()) st)
          or not billing.kept_elsewhere(a.id, se.plant, now()))
$function$;
revoke all on function private.readable_seats(uuid) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.my_plant_ids()
 RETURNS SETOF bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select r.plant from private.readable_seats(auth.uid()) r
$function$;

-- The plants an admin sees beside his own, each with the person whose name for it is shown (the
-- first to choose it). Only while that person's plan reads it now (free week, paying, or payment
-- late, and not asked to choose plants): an ended owner keeps his own history, the admin does not.
-- p_plant: is that one plant seen (my_plant asks after its own check, so the admin's own plants
-- are not looked up again). Empty for anyone not in private.admins.
CREATE OR REPLACE FUNCTION private.admin_view_plants(p_plant bigint DEFAULT NULL)
 RETURNS TABLE(plant bigint, user_id uuid)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not exists (select 1 from private.admins ad where ad.user_id = auth.uid()) then return; end if;
  if p_plant is not null then
    return query
      select se.plant, a.user_id
        from billing.seats se
        join billing.accounts a on a.id = se.account
        join auth.users u on u.id = a.user_id
        join plants.plant_info i on i.id = se.plant
       where se.plant = p_plant and se.closed_at is null and a.user_id <> auth.uid() and i.brand <> 'mock'
         and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
         and (select st.state in ('trialing', 'active', 'past_due') and not st.must_choose
                from billing.account_status(a.id, now()) st)
         and exists (select 1 from private.readable_seats(a.user_id) r where r.plant = se.plant and r.account = a.id)
       order by se.chosen_at, a.user_id
       limit 1;
    return;
  end if;
  return query
    select distinct on (se.plant) se.plant, a.user_id
      from billing.seats se
      join billing.accounts a on a.id = se.account
      join auth.users u on u.id = a.user_id
      join plants.plant_info i on i.id = se.plant
     where se.closed_at is null and a.user_id <> auth.uid() and i.brand <> 'mock'
       and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
       and (select st.state in ('trialing', 'active', 'past_due') and not st.must_choose
              from billing.account_status(a.id, now()) st)
       and exists (select 1 from private.readable_seats(a.user_id) r where r.plant = se.plant and r.account = a.id)
       and se.plant not in (select public.my_plant_ids())
     order by se.plant, se.chosen_at, a.user_id;
end $function$;
revoke all on function private.admin_view_plants(bigint) from public, anon, authenticated;

-- now a definer, to ask private.admin_view_plants (closed to browser roles); it reads only the
-- caller's token (auth.role, auth.uid) and the plant asked for, as before
CREATE OR REPLACE FUNCTION public.my_plant(p_plant bigint DEFAULT NULL::bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v bigint;
begin
  -- The server (service_role, or no API request at all) has already decided
  -- which plant it is working on: trust it. auth.role() is null only off the API.
  -- SOLAR-425 review: a call through the API with no token runs as anon or authenticated and has
  -- no auth.role(): only a session that is neither is the server's
  if p_plant is not null and (auth.role() = 'service_role'
       or auth.role() is null and coalesce(nullif(current_setting('role', true), 'none'), '') not in ('anon', 'authenticated')) then
    return p_plant;
  end if;
  if p_plant is null then
    select min(x) into v from public.my_plant_ids() x;
    if v is null then
      raise exception 'no plant linked to this user' using errcode = 'P0002';
    end if;
    return v;
  end if;
  if p_plant in (select public.my_plant_ids()) then
    return p_plant;
  end if;
  -- an admin reads another person's plant (SOLAR-425); every caller of my_plant only reads
  if exists (select 1 from private.admin_view_plants(p_plant)) then
    return p_plant;
  end if;
  raise exception 'plant % is not linked to this user', p_plant using errcode = '42501';
end $function$;

CREATE OR REPLACE FUNCTION public.api_me()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with mine as (
    select pu.plant_id, pu.plant_name, pu.linked_at, false as view, 0 as k
      from plants.user_plants pu
     where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
    union all
    -- an admin's view of other people's plants (SOLAR-425), by their owner's name for it
    select v.plant, pu.plant_name, pu.linked_at, true, 1
      from private.admin_view_plants() v
      join plants.user_plants pu on pu.plant_id = v.plant and pu.user_id = v.user_id
  )
  select jsonb_build_object(
    'user', jsonb_build_object('id', auth.uid()),
    'prefs', coalesce((select prefs from public.profiles where user_id = auth.uid()), '{}'::jsonb),
    'plants', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', m.plant_id, 'name', m.plant_name, 'linkedAt', m.linked_at,
               'config', (to_jsonb(c) - 'plant_id' - 'updated_by') || jsonb_build_object('timezone', plants.tz(m.plant_id),
                 -- "Uses the grid" as set (unset: yes) and the Exported tile, the server's (SOLAR-804); before the first answer: yes, no export
                 'usesGrid', coalesce((select (n.answer->'grid'->>'usesGrid')::boolean from plants.now n where n.plant = m.plant_id), true),
                 'exports', coalesce((select (n.answer->'grid'->>'exports')::boolean from plants.now n where n.plant = m.plant_id), false)))
               || case when m.view then jsonb_build_object('view', true) else '{}'::jsonb end
             order by m.k, case when m.view then lower(m.plant_name) end, m.linked_at, m.plant_id)
        from mine m
        left join plants.settings c on c.plant_id = m.plant_id), '[]'::jsonb))
$function$;

CREATE OR REPLACE FUNCTION public.api_plant_states()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  with mine as (
    select pu.plant_id, pu.plant_name, pu.linked_at, false as view, 0 as k from plants.user_plants pu
     where pu.user_id = auth.uid() and pu.plant_id in (select public.my_plant_ids())
    union all
    -- an admin's view of other people's plants (SOLAR-425), as api_me lists them
    select v.plant, pu.plant_name, pu.linked_at, true, 1
      from private.admin_view_plants() v
      join plants.user_plants pu on pu.plant_id = v.plant and pu.user_id = v.user_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', m.plant_id,
           -- the plant menu's status word only (plantStatus, StatusPill; Settings' zone and brand), not
           -- every plant's figures (SOLAR-794)
           'state', (select jsonb_object_agg(e.k, e.v) from jsonb_each(n.answer) e(k, v)
                      where e.k in ('at', 'day', 'tz', 'status', 'reason', 'login', 'brand', 'lastTs', 'inverters', 'total', 'late', 'notReporting', 'detail', 'faded')),
           'sync', history.progress(m.plant_id))                               -- SOLAR-686 H16
           || case when m.view then jsonb_build_object('view', true) else '{}'::jsonb end
         order by m.k, case when m.view then lower(m.plant_name) end, m.linked_at, m.plant_id), '[]'::jsonb)
    from mine m
    left join plants.now n on n.plant = m.plant_id
$function$;

-- the two readers that ran as the caller: definers, so a plant my_plant lets in (an admin's view)
-- is read past the tables' row rules, as every other reader does
CREATE OR REPLACE FUNCTION public.api_history_earliest(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object('earliest', (
    select to_char(min(period), 'YYYY-MM-DD') from public.plant_energy
     where plant_id = public.my_plant(p_plant)
       and bucket = 'day'
       and (coalesce(pv_kwh,0) > 0 or coalesce(load_kwh,0) > 0
            or coalesce(imp_kwh,0) > 0 or coalesce(exp_kwh,0) > 0
            or coalesce(chg_kwh,0) > 0 or coalesce(dischg_kwh,0) > 0)))
$function$;

CREATE OR REPLACE FUNCTION public.api_trends_by_hour(p_days integer DEFAULT 14, p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object('days', least(p_days, 7),   -- what q_by_hour reads (SOLAR-790 step 4)
    'hours', coalesce((select jsonb_agg(to_jsonb(h) order by h.hour)
                         from public.q_by_hour(public.my_plant(p_plant), p_days) h), '[]'::jsonb))
$function$;

CREATE OR REPLACE FUNCTION public.api_overview(p_plant bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_plant bigint := public.my_plant(p_plant);
  c record;
  pu record;
begin
  select * into c from public.plant_cfg(v_plant);
  select u.plant_id as id, u.plant_name as name into pu from plants.user_plants u
   where u.plant_id = v_plant and u.user_id = auth.uid() limit 1;
  -- an admin's view of another person's plant: that person's name for it (SOLAR-425)
  if pu.id is null then
    select u.plant_id as id, u.plant_name as name into pu from plants.user_plants u
      join private.admin_view_plants(v_plant) v on v.plant = u.plant_id and v.user_id = u.user_id limit 1;
  end if;
  -- live watts, charge and every state word are the plant's answer (plants.now: SOLAR-705, the
  -- live sample SOLAR-716); the inverter list is Equipment's own (api_inverters)
  return jsonb_build_object(
    'generatedAt', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    -- the poller's last minute for this plant, as api_health answers it
    -- (past the 8 days of minutes, the newest 5-minute row's: SOLAR-790 step 4)
    'lastTs', greatest((select max(ts) from public.agg_minute where plant_id = v_plant),
                       (select max(ts) from public.agg_5m where plant_id = v_plant)),
    'plant', jsonb_build_object('id', pu.id, 'name', coalesce(pu.name, 'My plant')),
    'config', jsonb_build_object(
      'battCapacity', c.battery_kwh, 'reserve', c.battery_reserve_pct,
      'currency', c.currency, 'timezone', plants.tz(v_plant), 'tariffImport', c.tariff_import, 'tariffExport', c.tariff_export,
      'systemKwp', c.system_kwp, 'panelTilt', c.panel_tilt, 'panelAzimuth', c.panel_azimuth,
      'geometrySource', c.geometry_source,
      'batteryBanks', c.battery_banks, 'hasBattery', c.has_battery, 'hasGrid', c.has_grid, 'featuresSource', c.features_source,
      'battPositiveMeans', c.batt_positive_means, 'battSignSource', c.batt_sign_source,
      'forecastAvailable', v_plant = public.calibration_plant()),
    -- History's progress (SOLAR-686 H16)
    'sync', history.progress(v_plant),
    'state', (select n.answer from plants.now n where n.plant = v_plant));
end $function$;

commit;
