-- SOLAR-645 step 2 (0257): job_check_push. billing.outbox_done went with SOLAR-682 (one queue). The email_claim
-- lanes and push_claim checks went with the old path (0265).
-- LOCAL database only, with every migration applied. One transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/notify-lanes-tests.sql
-- Exit 0: every check passed. A failed check raises, so psql exits 3.

begin;
set client_min_messages = notice;

create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;

-- pop-ups waiting: alert rows with no pop-up handled, 5 min to 1 h old
do $$
declare u uuid := gen_random_uuid(); before int; after int;
begin
  insert into auth.users (id, email, created_at) values (u, 'push@notify.test', now() - interval '1 day');
  before := (public.job_check_push()->>'waiting')::int;
  insert into public.email_queue (user_id, kind, key, priority, status, created_at) values
    (u, 'grid_down', 'p:due',   0, 'sent', now() - interval '6 minutes'),   -- counts
    (u, 'grid_down', 'p:fresh', 0, 'sent', now() - interval '2 minutes'),   -- under 5 min
    (u, 'grid_down', 'p:old',   0, 'sent', now() - interval '2 hours'),     -- past the pop-up's hour
    (u, 'welcome',   'p:mail',  1, 'sent', now() - interval '6 minutes');   -- not an alert
  insert into public.email_queue (user_id, kind, key, priority, status, created_at, pushed_at)
  values (u, 'grid_back', 'p:done', 0, 'sent', now() - interval '6 minutes', now());   -- handled
  -- the insert trigger hands every alert's pop-up to the outbox; unhandled is a row it missed
  update public.email_queue set pushed_at = null, push_skip = null where user_id = u and key in ('p:due', 'p:fresh', 'p:old');
  after := (public.job_check_push()->>'waiting')::int;
  perform pg_temp.ok('P1 job_check_push counts only the due, unhandled alert', after - before = 1, format('%s -> %s', before, after));
end $$;

do $$
begin
  perform pg_temp.ok('G2 job_check_push: service role only',
    has_function_privilege('service_role', 'public.job_check_push()', 'execute')
    and not has_function_privilege('anon', 'public.job_check_push()', 'execute')
    and not has_function_privilege('authenticated', 'public.job_check_push()', 'execute'));
  perform pg_temp.ok('G3 email_claim is gone (0265)',
    to_regprocedure('public.email_claim(int, boolean)') is null
    and to_regprocedure('public.email_claim(int, boolean, text)') is null);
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
