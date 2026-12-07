-- SOLAR-701 (step 2, R27-R29): a dead login from the reader's mark to the reconnect, the emails
-- and the refill. LOCAL database only, with every migration applied. One transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/reconnect-journey-tests.sql
-- Exit 0: every check passed. A failed check raises, so psql exits 3.

begin;
set client_min_messages = notice;
-- take's clock is now(), fixed in this transaction: the fleet-wide day gate (SOLAR-843, its own
-- test in scripts/history-day-gate-test.mjs) would hold every next day; off here
insert into public.app_config (key, value) values ('HISTORY_DAY_GAP_S', -1)
on conflict (key) do update set value = excluded.value;

create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;
-- our plant id for a brand's id (SOLAR-681); the ids in the jsonb lists given to link_login are the brand's
create function pg_temp.pid(v bigint) returns bigint language sql as $$ select plants.plant_for('sunsynk', v::text) $$;
create function pg_temp.pids(v text) returns bigint[] language sql as $$
  select coalesce(array_agg(plants.plant_for('sunsynk', x) order by o), '{}') from unnest(v::text[]) with ordinality t(x, o)
$$;
create function pg_temp.link_login(a uuid, b text, n text, s uuid, p jsonb, at timestamptz default now(),
                                   actor text default 'owner', lid uuid default null) returns jsonb language plpgsql as $$
begin perform plants.link_login(a, b, n, p, at, actor, lid); return billing.account_state(a, at); end $$;
create function pg_temp.ep(p timestamptz) returns bigint language sql immutable as $$ select extract(epoch from p)::bigint $$;

-- an owner with chosen plants and a stored login (as msg-outbox-tests)
create function pg_temp.owner(p_name text, p_plants bigint[], p_at timestamptz default now() - interval '2 days')
returns uuid language plpgsql as $$
declare u uuid := gen_random_uuid(); a uuid; l uuid := gen_random_uuid(); i int;
begin
  insert into auth.users (id, email, created_at) values (u, p_name || '@msge.test', p_at);
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', p_at) returning id into a;
  perform plants.link_login(a, 'sunsynk', p_name,
    (select jsonb_agg(jsonb_build_object('id', x, 'name', 'Plant ' || x)) from unnest(p_plants) x), p_at, 'owner', l);
  update plants.logins set last_ok_at = now(), last_try = 'ok', last_try_at = now() where id = l;
  for i in 1 .. cardinality(p_plants) loop
    update plants.login_plants set linked_at = p_at + (i - 1) * interval '1 hour'
     where login = l and plant = pg_temp.pid(p_plants[i]);
  end loop;
  insert into public.plant_config (plant_id) select pg_temp.pid(x) from unnest(p_plants) x on conflict (plant_id) do nothing;
  perform billing.set_chosen_plants(a, pg_temp.pids(p_plants::text), p_at);
  return u;
end $$;
create function pg_temp.acc(p_user uuid) returns uuid language sql as $$ select id from billing.accounts where user_id = p_user $$;
create function pg_temp.ev(p_user uuid, p_plant bigint, p_kind text, p_key text, p_pair text default null,
                           p_at timestamptz default now())
returns bigint language sql as $$
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority, created_at, due_at)
  values (p_user, p_plant, p_kind, p_key, p_pair,
          jsonb_build_object('since', pg_temp.ep(p_at - interval '5 minutes'), 'at', pg_temp.ep(p_at)), 0, p_at, p_at)
  returning id
$$;
create function pg_temp.ob(p_event bigint) returns msg.outbox language sql as $$
  select * from msg.outbox where dedupe_key = p_event || ':email'
$$;

-- each take's rows, kept for the done calls
create temp table t_take as select * from public.msg_email_take(0) limit 0;
create function pg_temp.take(p_limit int default 1000) returns int language plpgsql as $$
declare n int;
begin
  truncate t_take;
  insert into t_take select * from public.msg_email_take(p_limit);
  get diagnostics n = row_count;
  return n;
end $$;
create function pg_temp.taken(p_event bigint) returns boolean language sql as $$
  select exists (select 1 from t_take where event_id = p_event)
$$;
create function pg_temp.done(p_event bigint, p_res jsonb) returns void language sql as $$
  select public.msg_email_done(t.claim, jsonb_build_array(jsonb_build_object('id', t.id) || p_res))
    from t_take t where t.event_id = p_event
$$;

-- ---------------------------------------------------------------------------
-- J: one dead login, start to end (SOLAR-701, rules R27-R29). The brand's refusal itself is the
-- deno test (dead_login_test.ts: a refused refresh -> accountFailed -> account_mark); from there
-- on, every step is the database's own.
-- ---------------------------------------------------------------------------
do $$
declare
  u uuid := pg_temp.owner('journey1', array[990070001]);
  p bigint := pg_temp.pid(990070001);
  l uuid := (select id from plants.logins where user_id = u);
  last_good timestamptz := now() - interval '26 hours';
  old_ev bigint; nr record; rl record; n int; steps jsonb; s jsonb; v bigint;
begin
  -- a plant whose first history load is long done: only this outage's gap is queued below
  delete from history.days where plant = p;
  delete from history.imports where plant = p;
  delete from history.totals where plant = p;
  -- an older outage's "stopped" email, never paired: it must not be this outage's
  old_ev := pg_temp.ev(u, p, 'needs_relink', 'needs_relink:' || l || ':' || p || ':1', null, now() - interval '20 days');
  update public.email_queue set data = data || jsonb_build_object('account', l) where id = old_ev;
  update plants.logins set last_ok_at = last_good where id = l;
  insert into public.readings (plant_id, sn, ts, carried) values (p, 'RJ' || p, pg_temp.ep(last_good) / 60 * 60, false);
  perform pg_temp.ok('J0 the plant is read before the login dies', private.plant_live(u, p));

  -- R27: the reader's accountFailed for a refused refresh
  perform public.account_mark(l, 'needs_reconnect', 'account ' || l || ' needs re-link: refresh token rejected (password changed or revoked)');
  perform pg_temp.ok('J1 the login is needs_reconnect', (select status from plants.logins where id = l) = 'needs_reconnect');
  perform pg_temp.ok('J2 the plant is no longer read', not private.plant_live(u, p));

  -- R28: one "stopped" email, to the owner, delivered once
  select * into nr from public.email_queue where user_id = u and kind = 'needs_relink' and id <> old_ev;
  perform pg_temp.ok('J3 one needs_relink queued for the owner (not dropped as "plant not live")', nr.id is not null, nr::text);
  perform pg_temp.ok('J4 its since is the last good reading', (nr.data->>'since')::bigint = pg_temp.ep(last_good), nr.data::text);
  perform pg_temp.ok('J5 it is in the email outbox', (pg_temp.ob(nr.id)).id is not null);
  n := pg_temp.take();
  perform pg_temp.ok('J6 taken once', pg_temp.taken(nr.id), n::text);
  perform pg_temp.done(nr.id, '{"result": "sent"}');
  n := pg_temp.take();
  perform pg_temp.ok('J7 not taken again', not pg_temp.taken(nr.id), n::text);

  -- held back as before: another alert for the plant that is not read
  perform pg_temp.ev(u, p, 'logger_stale', 'journey1:stale');
  perform pg_temp.ok('J8 a logger_stale for the unread plant is still dropped',
    not exists (select 1 from public.email_queue where user_id = u and kind = 'logger_stale'));

  -- reconnect: the "back" pairs with this outage's "stopped" and measures from the last good reading
  -- a save that lands after the mark (tokens_saved, account_access_set) moves last_ok_at on: the
  -- "back" must still pair with this outage and date it from the death
  update plants.logins set last_ok_at = now() - interval '1 minute' where id = l;
  -- as the live link does: a fresh token, so last_ok_at moves to now in the same update
  perform plants.link_login(pg_temp.acc(u), 'sunsynk', 'journey1',
    jsonb_build_array(jsonb_build_object('id', '990070001', 'name', 'Plant 990070001')), now(), 'owner', l,
    'at-journey1', (extract(epoch from now()) * 1000)::bigint + 3600000);
  perform pg_temp.ok('J9 the login is ok again', (select status from plants.logins where id = l) = 'ok');
  -- 1A (SOLAR-682): the "back" goes once the plant reads again (a reader minute, taken away after)
  insert into public.readings (plant_id, sn, ts, carried) values (p, 'RJ' || p, pg_temp.ep(now()) + 60, false);
  perform public.email_sweep();
  delete from public.readings where plant_id = p and ts = pg_temp.ep(now()) + 60;
  select * into rl from public.email_queue where user_id = u and kind = 'relinked';
  perform pg_temp.ok('J10 one relinked, paired with this outage''s stopped', rl.pair_key = nr.key, coalesce(rl::text, 'none'));
  perform pg_temp.ok('J11 its since is the last good reading, not the older outage''s',
    -- 1A (SOLAR-682): a login dead over a day: its death's last good reading (the sweep reads the
    -- last day of raw readings only, SOLAR-790 plan 3b)
    (rl.data->>'since')::bigint = pg_temp.ep(last_good), rl.data::text);

  -- R29: the first save after the reconnect queues the gap, at once. From here every call is the
  -- server's own, as service_role (a refill that worked as postgres and failed as the server is
  -- how 0283's q_missing_minutes stopped every refill, SOLAR-702).
  v := (select version from plants.plants where id = p);
  n := extract(epoch from now())::bigint / 60 * 60;
  set local role service_role;
  perform public.poll_commit_v2(jsonb_build_object(p::text, v), l, n,
    jsonb_build_array(jsonb_build_object('plant_id', p, 'sn', 'RJ' || p, 'ts', n, 'carried', false, 'pv_w', 0, 'load_w', 100)), '[]', '[]', '[]', '[]', null, null);
  reset role;
  n := (select count(*) from history.days d where d.plant = p and d.kind = 'minutes' and d.status = 'queued' and d.due_at <= now());
  perform pg_temp.ok('J12 the gap is queued, due now, one row per local day', n >= 2, n::text);

  -- one day per login a minute: one claim for the login, none more while it is held
  set local role service_role;
  steps := public.history_jobs('take', '{"shard": 0, "shards": 1}');
  s := public.history_jobs('take', '{"shard": 0, "shards": 1}');
  reset role;
  n := (select count(*) from jsonb_array_elements(steps) x where (x->>'plant')::bigint = p);
  perform pg_temp.ok('J13 the first take claims one day of the gap, a minutes step queued as a gap',
    n = 1 and (select bool_and(x->>'kind' = 'minutes' and x->>'why' = 'gap') from jsonb_array_elements(steps) x
                where (x->>'plant')::bigint = p), steps::text);
  perform pg_temp.ok('J14 a second take in the minute claims none for that login',
    (select count(*) from jsonb_array_elements(s) x where (x->>'plant')::bigint = p) = 0, s::text);
  -- each day: its missing minutes asked for and the step done, as the history job does; the next
  -- day is taken, until the gap is closed
  for i in 1 .. 10 loop
    select x into s from jsonb_array_elements(steps) x where (x->>'plant')::bigint = p limit 1;
    exit when s is null;
    set local role service_role;
    perform public.history_jobs('missing', jsonb_build_object('id', s->'id'));
    perform public.history_jobs('done', jsonb_build_object('step', s->'step', 'id', s->'id', 'claim', s->'claim',
                                                           'result', 'ok', 'calls', 12));
    reset role;
    -- the next minute: take's own clock is now(), fixed in this transaction, so the done day frees the lane
    set local role service_role;
    steps := public.history_jobs('take', '{"shard": 0, "shards": 1}');
    reset role;
  end loop;
  perform pg_temp.ok('J15 the gap is closed: every day of it done (none queued, claimed or given up)',
    not exists (select 1 from history.days d where d.plant = p and d.kind = 'minutes' and d.status <> 'done')
    and exists (select 1 from history.days d where d.plant = p and d.kind = 'minutes'),
    (select string_agg(d.day || ' ' || d.status, '; ' order by d.day) from history.days d where d.plant = p and d.kind = 'minutes'));
end $$;

-- an unchosen plant still gets no "stopped" email (the seat check stays)
do $$
declare
  u uuid := pg_temp.owner('journey2', array[990070011, 990070012]);
  l uuid := (select id from plants.logins where user_id = u);
begin
  perform billing.set_chosen_plants(pg_temp.acc(u), pg_temp.pids(array[990070011]::text), now());
  perform public.account_mark(l, 'needs_reconnect', 'refused');
  perform pg_temp.ok('J16 the chosen plant gets the stopped email',
    exists (select 1 from public.email_queue where user_id = u and kind = 'needs_relink' and plant_id = pg_temp.pid(990070011)));
  perform pg_temp.ok('J17 the unchosen plant gets none',
    not exists (select 1 from public.email_queue where user_id = u and kind = 'needs_relink' and plant_id = pg_temp.pid(990070012)));
end $$;


-- the login's one "stopped" email is not used up by an unchosen plant linked first
do $$
declare
  u uuid := pg_temp.owner('journey3', array[990070021, 990070022]);
  l uuid := (select id from plants.logins where user_id = u);
begin
  perform billing.set_chosen_plants(pg_temp.acc(u), pg_temp.pids(array[990070022]::text), now());
  perform public.account_mark(l, 'needs_reconnect', 'refused');
  perform pg_temp.ok('J18 the first linked plant unchosen: the email goes on the chosen one, queued',
    exists (select 1 from public.email_queue where user_id = u and kind = 'needs_relink'
             and plant_id = pg_temp.pid(990070022) and status <> 'skipped'));
end $$;

-- a copy of the login (the same brand user on another account) dies and comes back with it: its
-- "back" runs from the death's last good reading, not the copy's own stale one
do $$
declare
  ua uuid := pg_temp.owner('journey4a', array[990070031]);
  ub uuid := pg_temp.owner('journey4b', array[990070032]);
  la uuid := (select id from plants.logins where user_id = ua);
  lb uuid := (select id from plants.logins where user_id = ub);
  good timestamptz := now() - interval '5 hours';
  rl record;
begin
  update plants.logins set username = 'journey4a' where id = lb;   -- the same brand user
  perform private.refresh_store(la, 'rt-journey4');
  perform private.refresh_store(lb, 'rt-journey4');
  update plants.logins set last_ok_at = good where id = la;
  update plants.logins set last_ok_at = now() - interval '30 days' where id = lb;
  perform public.account_mark(la, 'needs_reconnect', 'refused');
  perform pg_temp.ok('J19 the copy dies with the login', (select status from plants.logins where id = lb) = 'needs_reconnect');
  perform public.account_access_set(la, 'at-new', (extract(epoch from now()) * 1000)::bigint + 3600000);
  insert into public.readings (plant_id, sn, ts, carried) values (pg_temp.pid(990070032), 'RJ32', pg_temp.ep(now()) + 60, false);
  perform public.email_sweep();
  select * into rl from public.email_queue where user_id = ub and kind = 'relinked';
  perform pg_temp.ok('J20 the copy''s "back" runs from the death''s last good reading',
    (rl.data->>'since')::bigint = pg_temp.ep(good), coalesce(rl.data::text, 'none'));
end $$;

-- ---------------------------------------------------------------------------
do $$
declare r record; bad int := 0;
begin
  for r in select * from t_results order by n loop
    if r.pass then raise notice 'ok    %', r.label;
    else raise notice 'FAIL  %  (%)', r.label, r.detail; bad := bad + 1; end if;
  end loop;
  if bad > 0 then raise exception '% of % checks failed', bad, (select count(*) from t_results); end if;
  raise notice 'all % checks passed', (select count(*) from t_results);
end $$;
rollback;
