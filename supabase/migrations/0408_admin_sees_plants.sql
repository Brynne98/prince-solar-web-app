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
-- Going back: 0204's my_plant, 0283's my_plant_ids, 0397's api_me and api_plant_states bodies as live
-- before this, then drop private.readable_seats and private.admin_view_plants.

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

-- The plants an admin sees beside his own (p_plant: only that one), each with the person whose name
-- for it is shown (the first to choose it). Only while that person's plan reads it now (free week,
-- paying, or payment late, and not asked to choose plants): an ended owner keeps his own history,
-- the admin does not. Empty for anyone not in private.admins.
CREATE OR REPLACE FUNCTION private.admin_view_plants(p_plant bigint DEFAULT NULL)
 RETURNS TABLE(plant bigint, user_id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select distinct on (se.plant) se.plant, a.user_id
    from billing.seats se
    join billing.accounts a on a.id = se.account
    join auth.users u on u.id = a.user_id
    join plants.plant_info i on i.id = se.plant
   where exists (select 1 from private.admins ad where ad.user_id = auth.uid())
     and (p_plant is null or se.plant = p_plant)
     and se.closed_at is null
     and a.user_id <> auth.uid()
     and i.brand <> 'mock'
     and not exists (select 1 from private.test_users t where t.user_id = a.user_id)
     and (select st.state in ('trialing', 'active', 'past_due') and not st.must_choose
            from billing.account_status(a.id, now()) st)
     and exists (select 1 from private.readable_seats(a.user_id) r where r.plant = se.plant and r.account = a.id)
     and se.plant not in (select public.my_plant_ids())
   order by se.plant, se.chosen_at, a.user_id
$function$;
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
  if p_plant is not null and coalesce(auth.role(), 'service_role') = 'service_role' then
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

commit;
