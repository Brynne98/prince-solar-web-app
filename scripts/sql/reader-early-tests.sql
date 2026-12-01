-- SOLAR-711: the reader's call 10 s ahead of its minute, the claim rule and the watch's looks. LOCAL
-- database only, every migration applied. One transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/reader-early-tests.sql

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
  u uuid := pg_temp.owner('early1', array[990080101]);
  m timestamptz := date_trunc('minute', now()) + interval '10 minutes';
  shards int := (select count(*) from private.poll_shards());
  g int;
  n int;
begin
  perform pg_temp.ok('R0 there is a reader group', shards >= 1, shards::text);

  -- R1: the reader's calls name their minute and keep each group's planned delay
  n := private.reader_call(m);
  perform pg_temp.ok('R1 one call per group, for the named minute, with its delay',
    n = shards
    and (select count(*) from t_calls c join private.poll_shards() s on s.shard = (c.body->>'shard')::int
          where c.path = 'poll' and (c.body->>'ts')::bigint = pg_temp.ep(m) and c.body->>'recall' is null
            and (c.body->>'delay_ms')::int = s.delay_ms) = shards,
    (select string_agg(body::text, ', ') from t_calls));
  delete from t_calls;

  -- R2: arrived calls are left alone at 56 s
  for g in select s.shard from private.poll_shards() s loop
    perform public.poll_run_arrived(pg_temp.ep(m), g, shards);
  end loop;
  perform pg_temp.ok('R2 at 56 s, groups whose call arrived are left alone',
    private.reader_watch(m - interval '4 seconds') = 0 and not exists (select 1 from t_calls));

  -- R3: a dropped call is sent again at 56 s, before the minute, with its delay; once
  n := private.reader_watch(m + interval '1 minute' - interval '4 seconds');
  perform pg_temp.ok('R3 at 56 s a group whose call did not arrive is called again, early, with its delay', n = shards
    and (select count(*) from t_calls c join private.poll_shards() s on s.shard = (c.body->>'shard')::int
          where (c.body->>'ts')::bigint = pg_temp.ep(m + interval '1 minute') and c.body->>'recall' = 'early'
            and (c.body->>'delay_ms')::int = s.delay_ms) = shards,
    n || ' ' || (select string_agg(body::text, ', ') from t_calls));
  perform pg_temp.ok('R4 not twice before the minute', private.reader_watch(m + interval '1 minute' - interval '2 seconds') = 0
    and (select count(*) from t_calls) = shards);
  delete from t_calls;
  perform pg_temp.ok('R5 the early re-call claims the minute', public.poll_run_started(pg_temp.ep(m + interval '1 minute'), 0, shards, true));
  perform pg_temp.ok('R6 the original that came late after it stops',
    not public.poll_run_started(pg_temp.ep(m + interval '1 minute'), 0, shards));

  -- R7, R8: one run per group and minute: the arrived originals of minute m claim it once
  perform pg_temp.ok('R7 the original claims its minute', public.poll_run_started(pg_temp.ep(m), 0, shards));
  perform pg_temp.ok('R8 a second copy of the same call stops', not public.poll_run_started(pg_temp.ep(m), 0, shards));
  perform pg_temp.ok('R9 a re-call after the original stops', not public.poll_run_started(pg_temp.ep(m), 0, shards, true));

  -- R10: arrived but never started (the run died while waiting): called again at 8 s, delay 0
  perform public.poll_run_arrived(pg_temp.ep(m + interval '2 minutes'), 0, shards);
  for g in select s.shard from private.poll_shards() s where s.shard > 0 loop
    perform public.poll_run_started(pg_temp.ep(m + interval '2 minutes'), g, shards);
  end loop;
  n := private.reader_watch(m + interval '2 minutes 9 seconds');
  perform pg_temp.ok('R10 an arrived group not started by 8 s is called again, now', n = 1
    and (select count(*) from t_calls where (body->>'shard')::int = 0 and (body->>'delay_ms')::int = 0
           and (body->>'recall')::boolean and (body->>'ts')::bigint = pg_temp.ep(m + interval '2 minutes')) = 1,
    n || ' ' || (select string_agg(body::text, ', ') from t_calls));
  perform pg_temp.ok('R11 not twice in a minute', private.reader_watch(m + interval '2 minutes 14 seconds') = 0);
  delete from t_calls;

  -- R12: an early re-call that also died: called once more at 8 s, then not again
  perform private.reader_watch(m + interval '3 minutes' - interval '3 seconds');
  for g in select s.shard from private.poll_shards() s where s.shard > 0 loop
    perform public.poll_run_started(pg_temp.ep(m + interval '3 minutes'), g, shards, true);
  end loop;
  delete from t_calls;
  n := private.reader_watch(m + interval '3 minutes 9 seconds');
  perform pg_temp.ok('R12 an early re-call not started by 8 s: one more call, not again within 10 s',
    n = 1 and private.reader_watch(m + interval '3 minutes 14 seconds') = 0, n::text);
  delete from t_calls;

  -- R13: between 45 s and 56 s nothing is called
  perform pg_temp.ok('R13 between 45 s and 56 s nothing', private.reader_watch(m + interval '5 minutes 50 seconds') = 0
    and not exists (select 1 from t_calls));

  -- R16: a re-call that is lost: the late original still reads the minute
  perform private.reader_watch(m + interval '6 minutes 9 seconds');
  perform pg_temp.ok('R16 a late original reads the minute when its re-call has not started',
    public.poll_run_started(pg_temp.ep(m + interval '6 minutes'), 0, shards)
    and not public.poll_run_started(pg_temp.ep(m + interval '6 minutes'), 0, shards, true));
  -- R17: not started 10 s after a re-call: called again, until 45 s
  delete from t_calls;
  perform private.reader_watch(m + interval '7 minutes 9 seconds');
  g := private.reader_watch(m + interval '7 minutes 14 seconds');
  n := private.reader_watch(m + interval '7 minutes 19 seconds');
  perform pg_temp.ok('R17 still not started 10 s after a re-call: called again',
    g = 0 and n = shards and (select count(*) from t_calls) = 2 * shards, g || ' ' || n);
  delete from t_calls;
  -- R18: a run planned with another group count than the minute's first started run stops
  perform pg_temp.ok('R18 a run with another group count than the minute''s started runs stops',
    public.poll_run_started(pg_temp.ep(m + interval '8 minutes'), 0, 2)
    and not public.poll_run_started(pg_temp.ep(m + interval '8 minutes'), 0, 1)
    and not public.poll_run_started(pg_temp.ep(m + interval '8 minutes'), 1, 3));

  -- R19: the watch re-calls with the started runs' plan, not a later arrival's
  perform public.poll_run_started(pg_temp.ep(m + interval '9 minutes'), 0, 2);
  perform public.poll_run_arrived(pg_temp.ep(m + interval '9 minutes'), 2, 3);
  delete from t_calls;
  perform private.reader_watch(m + interval '9 minutes 9 seconds');
  perform pg_temp.ok('R19 a re-call uses the plan of the minute''s started run',
    (select bool_and((body->>'shards')::int = 2) and count(*) = 1 from t_calls where (body->>'ts')::bigint = pg_temp.ep(m + interval '9 minutes')),
    (select string_agg(body::text, ', ') from t_calls));
  delete from t_calls;

  perform pg_temp.ok('R14 the server may mark an arrival; the browser may not',
    has_function_privilege('service_role', 'public.poll_run_arrived(bigint, integer, integer)', 'execute')
    and not has_function_privilege('authenticated', 'public.poll_run_arrived(bigint, integer, integer)', 'execute')
    and not has_function_privilege('authenticated', 'private.reader_call(timestamp with time zone)', 'execute'));
  perform pg_temp.ok('R15 the reader job calls ahead of its minute',
    pg_get_functiondef('private.schedule_jobs'::regproc) ~ $r$\('reader', +'\* \* \* \* \*', +\$c\$call private\.reader_call_minute\(\)\$c\$\)$r$);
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
