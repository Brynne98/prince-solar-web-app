-- SOLAR-645 step 2 (0257); SOLAR-672 (0296): job_check_push became job_check_inputs' unset_kinds. billing.outbox_done went with SOLAR-682 (one queue). The email_claim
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

-- kind not set up (SOLAR-672, 0296): rows no msg.kinds row routes, read by job_check_inputs
do $$
declare u uuid := gen_random_uuid(); k jsonb;
begin
  insert into auth.users (id, email, created_at) values (u, 'push@notify.test', now() - interval '1 day');
  delete from msg.kinds where kind = 'grid_down' and channel = 'push';   -- an alert with no pop-up row
  insert into public.email_queue (user_id, kind, key, priority, due_at, created_at) values
    (u, 'zz_unset',  'k:due',   1, now() - interval '11 minutes', now() - interval '11 minutes'),  -- counts (email)
    (u, 'zz_unset',  'k:due2',  1, now() - interval '20 hours',   now() - interval '20 hours'),    -- counts, the oldest
    (u, 'zz_unset',  'k:stale', 1, now() - interval '25 hours',   now() - interval '25 hours'),    -- over a day: dropped out
    (u, 'zz_unset',  'k:fresh', 1, now() - interval '2 minutes',  now() - interval '2 minutes'),   -- under 10 min
    (u, 'welcome',   'k:set',   1, now() - interval '11 minutes', now() - interval '11 minutes');  -- routed
  insert into public.email_queue (user_id, kind, key, priority, status, created_at) values
    (u, 'grid_down', 'k:p',     0, 'sent', now() - interval '6 minutes'),   -- counts (push)
    (u, 'grid_down', 'k:p2',    0, 'sent', now() - interval '50 minutes'),  -- counts, the oldest
    (u, 'grid_down', 'k:pnew',  0, 'sent', now() - interval '2 minutes'),   -- under 5 min
    (u, 'grid_down', 'k:pold',  0, 'sent', now() - interval '2 hours'),     -- past the pop-up's hour
    (u, 'grid_back', 'k:pset',  0, 'sent', now() - interval '6 minutes');   -- has its pop-up row
  k := public.job_check_inputs()->'unset_kinds';
  perform pg_temp.ok('K1 job_check_inputs lists only the kinds not set up, each once with its due rows and the oldest',
    (select jsonb_agg(e - 'oldest' order by e->>'channel') from jsonb_array_elements(k) e)
      = '[{"channel": "email", "kind": "zz_unset", "waiting": 2}, {"channel": "push", "kind": "grid_down", "waiting": 2}]'::jsonb
    and (select bool_and((e->>'oldest')::timestamptz = case e->>'channel' when 'email' then now() - interval '20 hours'
                                                                          else now() - interval '50 minutes' end)
           from jsonb_array_elements(k) e),
    k::text);
end $$;

do $$
begin
  perform pg_temp.ok('G2 job_check_push is gone (0296)', to_regprocedure('public.job_check_push()') is null);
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
