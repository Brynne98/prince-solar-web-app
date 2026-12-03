-- SOLAR-541: the admin page finds an account by email or plant ID, and gives, extends and ends a free
-- plan (billing.given_plan, as scripts/given-plan.mjs). What was done is already kept by
-- billing.log_event; actor 'admin:<user id>' says it was done on the page. Each function
-- asks private.require_admin first.
-- Going back: drop the five functions and the index.

begin;

-- what was done, newest first, without reading every event
create index account_events_given on billing.account_events (at desc) where kind like 'given\_plan\_%';

CREATE OR REPLACE FUNCTION private.admin_plan(p_account uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- one account's plan for the admin page: state, plan, dates, the free plan running now
  select jsonb_build_object(
           'state', st.state, 'plan', st.plan, 'places', st.places, 'chosen', st.chosen, 'linked', st.linked,
           'period_end', st.period_end, 'cancel_at', st.cancel_at, 'past_due_since', st.past_due_since,
           'trial_ends_at', st.trial_ends_at, 'access_ended_at', st.access_ended_at,
           'given', (select jsonb_build_object('places', g.places, 'ends', g.ends_at)
                       from billing.grants g
                      where g.account = p_account and g.starts_at <= now() and (g.ends_at is null or g.ends_at > now())
                      order by g.ends_at desc nulls first limit 1))
    from billing.account_status(p_account, now()) st
$function$;
revoke all on function private.admin_plan(uuid) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.admin_done(p_user uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- free plans given, extended and ended, on the page or by the script; the last 20. A deleted account has no email left.
  select coalesce(jsonb_agg(jsonb_build_object('at', x.at, 'kind', x.kind, 'user', u.id, 'email', u.email,
                                               'places', x.after->'places', 'ends', x.after->'ends') order by x.at desc, x.id desc), '[]')
    from (select e.id, e.at, e.kind, e.account, e.after from billing.account_events e
           where e.kind like 'given\_plan\_%'
             and (p_user is null or e.account = (select a.id from billing.accounts a where a.user_id = p_user))
           order by e.at desc, e.id desc limit 20) x
    left join billing.accounts a on a.id = x.account
    left join auth.users u on u.id = a.user_id
$function$;
revoke all on function private.admin_done(uuid) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_people(p_search text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s text := nullif(btrim(p_search), '');
  out jsonb;
begin
  perform private.require_admin();
  -- by part of an email (no pattern signs), or a whole plant ID, the brand's or ours; newest first
  with hit as (
    select u.id, u.email, u.created_at from auth.users u
     where s is null or strpos(lower(u.email), lower(s)) > 0
        or u.id in (select up.user_id from plants.user_plants up join plants.plant_info p on p.id = up.plant_id
                     where p.vendor_id = s or p.id::text = s)
  ), page as (select * from hit order by created_at desc, id limit 50)
  select jsonb_build_object(
           'total', (select count(*) from hit),
           'people', coalesce(jsonb_agg(jsonb_build_object(
              'id', p.id, 'email', p.email, 'joined', p.created_at,
              'test', exists (select 1 from private.test_users t where t.user_id = p.id),
              'plan', case when a.id is not null then private.admin_plan(a.id) end)
              order by p.created_at desc, p.id), '[]'))
    into out from page p left join billing.accounts a on a.user_id = p.id;
  return out;
end $function$;
revoke all on function public.admin_people(text) from public, anon;
grant execute on function public.admin_people(text) to authenticated;

CREATE OR REPLACE FUNCTION public.admin_person(p_user uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  u record;
  acc uuid;
begin
  perform private.require_admin();
  select x.id, x.email, x.created_at into u from auth.users x where x.id = p_user;
  if not found then raise exception 'no such person' using errcode = 'P0002'; end if;
  acc := (select a.id from billing.accounts a where a.user_id = p_user);
  return jsonb_build_object(
    'id', u.id, 'email', u.email, 'joined', u.created_at,
    'test', exists (select 1 from private.test_users t where t.user_id = p_user),
    'plan', case when acc is not null then private.admin_plan(acc) end,
    'plants', (select coalesce(jsonb_agg(jsonb_build_object(
                 'name', up.plant_name, 'plant', p.vendor_id,
                 'inverters', (select count(*) from plants.meta_info m where m.plant_id = p.id),
                 'read', coalesce(billing.reads_plant(acc, p.id, now()), false),
                 'last', (select to_timestamp(m.ts) from public.agg_minute m where m.plant_id = p.id order by m.ts desc limit 1))
                 order by up.linked_at, p.id), '[]')
                 from plants.user_plants up join plants.plant_info p on p.id = up.plant_id
                where up.user_id = p_user and up.share_gone_at is null),
    'logins', (select coalesce(jsonb_agg(jsonb_build_object('username', l.username, 'status', l.status, 'ok', l.last_ok_at)
                 order by l.linked_at, l.id), '[]')
                 from plants.login_info l where l.user_id = p_user and l.kind = 'login'),
    'done', private.admin_done(p_user));
end $function$;
revoke all on function public.admin_person(uuid) from public, anon;
grant execute on function public.admin_person(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.admin_free_plan(p_user uuid, p_action text, p_months integer DEFAULT NULL::integer, p_places integer DEFAULT NULL::integer, p_seen text DEFAULT NULL::text, p_dry boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  acc uuid;
  ver bigint;
  g billing.grants;
  ends timestamptz;
  seen text;
  dry boolean := coalesce(p_dry, true);
begin
  perform private.require_admin();
  acc := (select a.id from billing.accounts a where a.user_id = p_user);
  if acc is null then raise exception 'They open the app once first' using errcode = 'P0002'; end if;
  if p_action is null or p_action not in ('give', 'extend', 'end') then
    raise exception 'give, extend or end' using errcode = '22023';
  end if;
  if p_action <> 'end' and (p_months is null or p_months not in (6, 12)) then
    raise exception '6 or 12 months' using errcode = '22023';
  end if;
  -- the account first, as every billing command, so what is read here is what is changed
  if not dry then perform billing.lock_account(acc); end if;
  ver := (select a.version from billing.accounts a where a.id = acc);
  if p_action <> 'give' then
    select * into g from billing.grants x
     where x.account = acc and x.starts_at <= now() and (x.ends_at is null or x.ends_at > now())
     order by x.ends_at desc nulls first limit 1;
  end if;
  ends := case p_action when 'give' then billing.given_end(acc, p_months)
                        when 'extend' then billing.given_end(acc, p_months, g.ends_at) end;
  -- what was asked about is what is written: a second press, other choices or any change since is refused
  seen := concat_ws('|', acc, ver, p_action, coalesce(p_months, 0), coalesce(p_places, 0), g.id, g.ends_at, ends);
  if not dry and p_seen is distinct from seen then
    raise exception 'The plan has changed. Open it again' using errcode = '22023';
  end if;
  return billing.given_plan(acc, p_action, ends, coalesce(p_places, 5), 'launch tester', dry, now(), 'admin:' || auth.uid())
         || jsonb_build_object('seen', seen);
end $function$;
revoke all on function public.admin_free_plan(uuid, text, integer, integer, text, boolean) from public, anon;
grant execute on function public.admin_free_plan(uuid, text, integer, integer, text, boolean) to authenticated;

commit;
