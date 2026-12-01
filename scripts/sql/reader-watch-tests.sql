-- SOLAR-690 (R22): the reader's watchdog. LOCAL database only, every migration applied. One
-- transaction, rolled back:   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/reader-watch-tests.sql

begin;
set client_min_messages = notice;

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

-- the function calls, kept instead of sent (rolled back with the rest)
create temp table t_calls (path text, body jsonb);
grant insert on t_calls to postgres;
create or replace function private.call_fn(p_path text, p_body jsonb default '{}', p_timeout_ms int default 55000)
returns bigint language sql as $$ insert into t_calls values (p_path, p_body); select 1::bigint $$;

do $$
declare
  u uuid := pg_temp.owner('watch1', array[990080001]);
  m timestamptz := date_trunc('minute', now()) + interval '5 minutes';
  shards int := (select count(*) from private.poll_shards());
  n int;
begin
  perform pg_temp.ok('W0 there is a reader group to watch', shards >= 1, shards::text);
  perform pg_temp.ok('W1 before 8 s past the minute: nothing', private.reader_watch(m + interval '7 seconds') = 0);
  n := private.reader_watch(m + interval '9 seconds');
  perform pg_temp.ok('W2 at 9 s every group not started is called once more', n = shards
    and (select count(*) from t_calls where path = 'poll' and (body->>'delay_ms')::int = 0 and (body->>'recall')::boolean
           and (body->>'ts')::bigint = extract(epoch from m)::bigint) = shards,
    n || ' ' || (select string_agg(body::text, ', ') from t_calls));
  perform pg_temp.ok('W3 never twice in a minute', private.reader_watch(m + interval '14 seconds') = 0
    and (select count(*) from t_calls) = shards);
  perform pg_temp.ok('W4 the re-call is kept', (select count(*) from private.reader_starts where minute = m and recalled_at is not null) = shards);
  -- the next minute: the groups start on time, so nothing is called
  for n in select s.shard from private.poll_shards() s loop
    perform public.poll_run_started(extract(epoch from m + interval '1 minute')::bigint, n, shards);
  end loop;
  perform pg_temp.ok('W5 started groups are left alone', private.reader_watch(m + interval '1 minute 9 seconds') = 0
    and (select count(*) from t_calls) = shards);
  perform pg_temp.ok('W6 after 45 s nothing is called (the next minute is near)', private.reader_watch(m + interval '2 minutes 46 seconds') = 0);
  -- the re-call runs; the late original that comes after it stops (one run writes the minute)
  perform pg_temp.ok('W7 the re-call may run', public.poll_run_started(extract(epoch from m)::bigint, 0, shards, true));
  perform pg_temp.ok('W9 the late original after a re-call stops', not public.poll_run_started(extract(epoch from m)::bigint, 0, shards));
  perform pg_temp.ok('W10 an original on time runs', public.poll_run_started(extract(epoch from m + interval '3 minutes')::bigint, 0, shards));
  perform pg_temp.ok('W8 the server may mark a start; the browser may not',
    has_function_privilege('service_role', 'public.poll_run_started(bigint, integer, integer, boolean)', 'execute')
    and not has_function_privilege('authenticated', 'public.poll_run_started(bigint, integer, integer, boolean)', 'execute'));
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
