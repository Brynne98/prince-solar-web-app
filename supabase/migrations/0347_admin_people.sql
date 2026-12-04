-- SOLAR-541: the admin page finds an account by email or plant ID, and gives, extends and ends a free
-- plan (billing.given_plan, as scripts/given-plan.mjs). What was done is already kept by
-- billing.log_event; actor 'admin:<user id>' says it was done on the page. Each function
-- asks private.require_admin first.
-- Going back: drop the functions and the index.

begin;
set local lock_timeout = '5s';   -- a busy table: fails cleanly and is run again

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
           'period', st.interval, 'period_end', st.period_end, 'ends', coalesce(st.plan_ends_at, (select s.ended_at from billing.subscriptions s where s.id = st.sub)), 'past_due_since', st.past_due_since,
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
  -- what was done, the last 20: free plans given, extended and ended, on the page or by the script, and
  -- (p_user null) what was done to links (0346). A deleted account has no email left.
  select coalesce(jsonb_agg(d.j order by d.at desc, d.src, d.id desc), '[]')
    from (select y.* from (
      (select 1 as src, e.id, e.at, jsonb_build_object('at', e.at, 'kind', e.kind, 'user', u.id, 'email', u.email,
                                                       'places', e.after->'places', 'ends', e.after->'ends') as j
         from billing.account_events e
         left join billing.accounts a on a.id = e.account
         left join auth.users u on u.id = a.user_id
        where e.kind like 'given\_plan\_%'
          and (p_user is not null or e.actor <> 'plan_link')      -- a link's plan is started by its owner
          and (p_user is null or e.account = (select x.id from billing.accounts x where x.user_id = p_user))
        order by e.at desc, e.id desc limit 20)
      union all
      (select 2, n.id, n.at, jsonb_build_object('at', n.at, 'kind', n.action, 'name', l.name,
                                                'plan', (select p.name from billing.plans p where p.code = l.plan), 'months', l.months)
         from private.admin_actions n left join billing.plan_links l on l.id = n.target
        where p_user is null and n.action like 'link\_%'
        order by n.at desc, n.id desc limit 20)) y
     order by y.at desc, y.src, y.id desc limit 20) d
$function$;
revoke all on function private.admin_done(uuid) from public, anon, authenticated;

-- one person's group: worked out once a call, then counted and listed from the same rows
create type private.admin_state as (user_id uuid, account uuid, joined timestamptz, test boolean, grp text, ends_at timestamptz,
                                    plan text, period text, month_minor numeric);

CREATE OR REPLACE FUNCTION private.admin_states(p_tests boolean DEFAULT false)
 RETURNS SETOF private.admin_state
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- everyone, in one of the admin page's groups (free_week, free_plan, paying, refused, ended, none): what
  -- billing.account_status says, asked of it only where a plan is paid for or the plain facts don't settle it.
  -- Test users only when asked. A yearly plan is a twelfth a month.
  select x.id, x.account, x.created_at, x.test,
         case when x.account is null then 'none'
              when st.sub is not null then case st.state when 'past_due' then 'refused' else 'paying' end
              when x.cand then case st.state when 'active' then 'free_plan' when 'trialing' then 'free_week' when 'ended' then 'ended' else 'none' end
              when x.granted then 'free_plan'
              when x.trial then 'free_week'
              when x.before or st.state = 'ended' then 'ended'
              else 'none' end,
         case when st.sub is not null then coalesce(st.plan_ends_at, st.period_end) when x.granted then x.grant_ends when x.trial then x.trial_ends_at end,
         st.plan, st.interval,
         (select (s.amount_minor + s.extra_places * s.extra_place_minor) / case s.interval when 'year' then 12.0 else 1.0 end
            from billing.subscriptions s where s.id = st.sub)
    from (select u.id, u.created_at, a.id as account, a.trial_ends_at, t.user_id is not null as test,
                 exists (select 1 from billing.subscriptions s where s.account = a.id and s.started_at <= now()
                            and (s.status <> 'ended' or s.ended_at > now())) as cand,
                 coalesce(g.n > 0, false) as granted, g.ends as grant_ends,
                 coalesce(a.trial_started_at <= now() and now() < a.trial_ends_at, false) as trial,
                 coalesce(a.trial_started_at <= now(), false)
                   or exists (select 1 from billing.subscriptions s where s.account = a.id and s.started_at <= now())
                   or exists (select 1 from billing.grants h where h.account = a.id and h.starts_at <= now()) as before
            from auth.users u
            left join billing.accounts a on a.user_id = u.id
            left join private.test_users t on t.user_id = u.id
            left join lateral (select count(*) as n, case when bool_or(h.ends_at is null) then null else max(h.ends_at) end as ends
                                 from billing.grants h where h.account = a.id and h.starts_at <= now() and (h.ends_at is null or h.ends_at > now())) g on true
           where p_tests or t.user_id is null) x
    left join lateral (select s.* from billing.account_status(x.account, now()) s
                        where x.cand or not (x.granted or x.trial or x.before)) st on x.account is not null
$function$;
revoke all on function private.admin_states(boolean) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION private.admin_counts(p_states private.admin_state[] DEFAULT NULL::private.admin_state[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- how many are in each group, over everyone, test users left out; and the paid plans by size and period
  with s as materialized (select * from unnest(coalesce(p_states, array(select x from private.admin_states() x))) u where not u.test)
  select jsonb_build_object(
    'all', count(*), 'week', count(*) filter (where s.joined > now() - interval '7 days'),
    'free_week', count(*) filter (where s.grp = 'free_week'), 'free_plan', count(*) filter (where s.grp = 'free_plan'),
    'paying', count(*) filter (where s.grp = 'paying'), 'refused', count(*) filter (where s.grp = 'refused'),
    'ended', count(*) filter (where s.grp = 'ended'),
    'month_minor', coalesce(round(sum(s.month_minor) filter (where s.grp = 'paying')), 0),
    'plans', (select coalesce(jsonb_agg(jsonb_build_object('plan', p.plan, 'period', p.period, 'n', p.n)), '[]')
                from (select z.plan, z.period, count(*) as n from s z where z.grp = 'paying' group by 1, 2) p))
    from s
$function$;
revoke all on function private.admin_counts(private.admin_state[]) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_people(p_search text DEFAULT NULL::text, p_filter text DEFAULT NULL::text, p_plan text DEFAULT NULL::text, p_period text DEFAULT NULL::text, p_offset integer DEFAULT 0)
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
  if p_filter not in ('free_week', 'free_plan', 'paying', 'refused', 'ended') then
    raise exception 'no such list' using errcode = '22023';
  end if;
  -- by part of an email (no pattern signs), or a whole plant ID, the brand's or ours. A test user is
  -- only found by a search, and is in no list. Soonest end first on a free week or plan, else newest first.
  with st as materialized (
    select x from private.admin_states(true) x
  ), hit as (
    select (st.x).*, u.email from st join auth.users u on u.id = (st.x).user_id
     where ((s is not null and p_filter is null) or not (st.x).test)
       and (s is null or strpos(lower(u.email), lower(s)) > 0
            or u.id in (select up.user_id from plants.user_plants up join plants.plant_info p on p.id = up.plant_id
                         where p.vendor_id = s or p.id::text = s))
       and (p_filter is null or (st.x).grp = p_filter) and (p_plan is null or (st.x).plan = p_plan) and (p_period is null or (st.x).period = p_period)
  ), page as (
    select h.*, row_number() over (order by case when p_filter in ('free_week', 'free_plan') then h.ends_at end, h.joined desc, h.user_id) as rn
      from hit h order by rn limit 50 offset greatest(coalesce(p_offset, 0), 0)
  )
  select jsonb_build_object(
           'counts', private.admin_counts(array(select st.x from st)), 'total', (select count(*) from hit),
           'people', coalesce(jsonb_agg(jsonb_build_object(
              'id', p.user_id, 'email', p.email, 'joined', p.joined, 'test', p.test,
              'plan', case when p.account is not null then private.admin_plan(p.account) end) order by p.rn), '[]'))
    into out from page p;
  return out;
end $function$;
revoke all on function public.admin_people(text, text, text, text, integer) from public, anon;
grant execute on function public.admin_people(text, text, text, text, integer) to authenticated;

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
  if p_action <> 'end' and (p_months is null or p_months not in (3, 6, 12)) then
    raise exception '3, 6 or 12 months' using errcode = '22023';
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
