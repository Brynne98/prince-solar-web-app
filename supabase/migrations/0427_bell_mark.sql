-- SOLAR-867 (post-0501 item 4): the bell asked api_notifications and api_alerts every minute from
-- every open app (each reads the user's 30 days of alert rows, api_alerts also every user's
-- "back" rows). api_alerts_mark is the short mark of those rows, sent with the minute's
-- api_overview and with api_alerts' own rows: the app asks the lists only when it moved, and on
-- the first load, a plant switch, coming back, the bell's open and every 5th minute.
begin;

CREATE OR REPLACE FUNCTION public.api_alerts_mark()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- SOLAR-867: what the bell's two lists (api_alerts, api_notifications) are made of, in one short
  -- mark, sent with the minute's api_overview and with api_alerts: the app asks the lists only when
  -- it moved. The fingerprint of every field the list draws from, row by row, over the list's own
  -- 30 days: a row added, read, skipped, edited, deleted or aged out, a plant renamed or gone each move it.
  -- A login's stop/back rows group across any age (api_alerts' grp): those kinds are all in, flagged in or
  -- out of the 30 days
  select md5(coalesce(string_agg(jsonb_build_array(q.id, q.read_at is not null, q.status, q.kind, q.key,
                                   q.pair_key, q.created_at, q.data, pu.plant_name,
                                   q.created_at >= now() - interval '30 days')::text, ',' order by q.id), ''))
    from public.email_queue q
    join plants.user_plants pu on pu.user_id = q.user_id and pu.plant_id = q.plant_id
   where q.user_id = auth.uid() and private.is_alert(q.kind)
     and (q.created_at >= now() - interval '30 days' or q.kind in ('needs_relink', 'relinked'))
     and q.plant_id in (select public.my_plant_ids());
$function$;
revoke all on function public.api_alerts_mark() from public, anon;
grant execute on function public.api_alerts_mark() to authenticated, service_role;

-- p_days (SOLAR-867): a new argument, so the old function goes
drop function public.api_alerts(timestamptz, text, boolean, bigint, timestamptz, int);
CREATE OR REPLACE FUNCTION public.api_alerts(p_from timestamp with time zone DEFAULT NULL::timestamp with time zone, p_switch text DEFAULT NULL::text, p_unread boolean DEFAULT false, p_before bigint DEFAULT NULL::bigint, p_before_ts timestamp with time zone DEFAULT NULL::timestamp with time zone, p_limit integer DEFAULT 50, p_days integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with raw as (
    -- every alert the user can still see: plants still linked, and readable (0204)
    select q.id, q.kind, q.key, q.plant_id, pu.plant_name, q.read_at, q.created_at, q.data, q.status,
           -- one login stopping (or coming back) writes a row per plant: one group (0232)
           -- (rows from before 0158 have no since: each stays its own)
           coalesce(case when q.kind in ('needs_relink', 'relinked') and q.data ? 'since'
                         then q.kind || ':' || coalesce(q.data->>'account', '') || ':' || (q.data->>'since') end,
                    q.id::text) grp
      from public.email_queue q
      join plants.user_plants pu on pu.user_id = q.user_id and pu.plant_id = q.plant_id
     where q.user_id = auth.uid() and private.is_alert(q.kind)
       and q.plant_id in (select public.my_plant_ids())),
  a as (
    -- each group shows once, on its emailed row when readable; read when every row is
    select z.* from (
      select r.*, jsonb_agg(r.id) over w ids, bool_and(r.read_at is not null) over w is_read,
             row_number() over (partition by r.grp order by r.status = 'skipped', r.id) rn
        from raw r window w as (partition by r.grp)) z
     where z.rn = 1),
  e as (
    select s.* from a s
     where (p_from is null or s.created_at >= p_from)
       -- p_days: the last days by the server's clock; the bell's 30, as api_alerts_mark (SOLAR-867)
       and (p_days is null or s.created_at >= now() - make_interval(days => p_days))
       and (p_switch is null or private.alert_group(s.kind) = p_switch)
       and (p_before is null or (s.created_at, s.id) < (p_before_ts, p_before))
       and (not p_unread or not s.is_read)
     order by s.created_at desc, s.id desc
     limit greatest(1, least(p_limit, 200)) + 1),
  shown as (select * from e order by created_at desc, id desc limit greatest(1, least(p_limit, 200))),
  -- when each "back" kind was first sent, by anyone; Reconnected exists from 0158 on
  firsts as (select f.kind, min(f.at) at from (
               select q.kind, q.created_at at from public.email_queue q
                where q.kind in (select private.alert_back_kind(k.kind) from shown k)
               union all select 'relinked', timestamptz '2026-11-07 00:00+02') f
              group by f.kind)
  select jsonb_build_object(
    -- the mark of the rows these lists are made of, read in this same query (SOLAR-867)
    'mark', public.api_alerts_mark(),
    'more', (select count(*) from e) > greatest(1, least(p_limit, 200)),
    'unread', (select count(*) from a where not is_read),
    'items', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'ts', s.created_at, 'kind', s.kind, 'plant', s.plant_id, 'plantName', s.plant_name,
        'read', s.is_read,
        'ids', s.ids,
        'open', coalesce(private.is_alert(private.alert_back_kind(s.kind)), false)
                and not exists (select 1 from public.email_queue b where b.user_id = auth.uid() and b.pair_key = s.key)
                and coalesce(s.created_at >= (select f.at from firsts f where f.kind = private.alert_back_kind(s.kind)), false)
                and not exists (select 1 from public.email_queue l where l.user_id = auth.uid() and l.plant_id = s.plant_id
                                  and l.kind = s.kind and l.created_at > s.created_at))
        -- the facts; the app writes the words (text.ts alertLine, 0264). 0265: no old words
        || jsonb_build_object('switch', private.alert_group(s.kind),
             -- SOLAR-835: grid since/from saved when sent; a Grid off with its Grid back's (late Off minutes
             -- move the start, and the Grid off row is never written again, so no row locks there)
             'data', case when s.kind = 'grid_down' then coalesce(
                       (select (s.data - 'from') || jsonb_strip_nulls(jsonb_build_object('since', b.data->'since', 'from', b.data->'from'))
                          from public.email_queue b
                         where b.user_id = auth.uid() and b.pair_key = s.key and b.kind = 'grid_back' and b.data ? 'since'
                         order by b.id limit 1), s.data)
                     else s.data end
                     -- SOLAR-731: the plant's brand, for the words
                     || jsonb_build_object('brandName', plants.brand_name(s.plant_id, s.data->>'account', auth.uid())),
             'created', extract(epoch from s.created_at), 'tz', public.plant_tz(s.plant_id))
        order by s.created_at desc, s.id desc) from shown s),
      '[]'::jsonb));
$function$;
revoke all on function public.api_alerts(timestamptz, text, boolean, bigint, timestamptz, int, int) from public, anon;
grant execute on function public.api_alerts(timestamptz, text, boolean, bigint, timestamptz, int, int) to authenticated;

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
    -- the poller's last minute for this plant: api_health's answer (SOLAR-790 plan 3b)
    'lastTs', (public.api_health(v_plant)->>'lastTs')::bigint,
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
    -- the bell's mark (SOLAR-867): the app asks the alert lists only when it moved
    'alertsMark', public.api_alerts_mark(),
    'state', (select n.answer from plants.now n where n.plant = v_plant));
end $function$;

commit;
