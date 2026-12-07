-- SOLAR-541, SOLAR-712: the admin page's functions: who may call them, finding people, free plans, the
-- snapshot and its trim. LOCAL database only, every migration applied. One transaction, rolled back.
-- Run by scripts/admin-test.mjs.

begin;
set client_min_messages = notice;
create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;
create function pg_temp.uid(x text) returns uuid language sql as $$ select id from auth.users where email = x || '@admin712.test' $$;
create function pg_temp.acct(x text) returns uuid language sql as $$ select a.id from billing.accounts a where a.user_id = pg_temp.uid(x) $$;
create function pg_temp.mk(x text) returns void language plpgsql as $$
declare u uuid := gen_random_uuid();
begin
  insert into auth.users (id, email, created_at) values (u, x || '@admin712.test', now());
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', now());
end $$;
create function pg_temp.be(x text) returns void language sql as $$
  select set_config('request.jwt.claims', case when x is null then '{}' else jsonb_build_object('sub', pg_temp.uid(x), 'role', 'authenticated')::text end, true) $$;
-- the sqlstate a call raises, as a role; 'ran' when it raises none
create function pg_temp.try(p_role text, q text) returns text language plpgsql as $$
begin
  execute format('set local role %I', p_role);
  execute q;
  reset role;
  return 'ran';
exception when others then
  reset role;
  return sqlstate;
end $$;

-- before any of this test's rows: what the counts start from
select private.admin_snapshot_take();
create temp table t_base as select data || jsonb_build_object('c', private.admin_counts()) as data from private.admin_snapshot order by at desc limit 1;
select pg_temp.mk('boss'), pg_temp.mk('anna'), pg_temp.mk('ben'), pg_temp.mk('carl'), pg_temp.mk('testy');
insert into private.admins (user_id) values (pg_temp.uid('boss'));
insert into private.test_users (user_id) values (pg_temp.uid('testy'));

select pg_temp.be('boss');
select pg_temp.ok('A0 System opens with no job log (a local stack)', public.admin_system() is not null);
delete from private.admin_snapshot;
-- A: every admin function in public refuses a signed-out caller and one who is not an admin
do $$
declare f record; q text; n int := 0; r text;
begin
  for f in select p.oid, p.proname, p.pronargs, p.pronargdefaults, pg_get_function_identity_arguments(p.oid) ia from pg_proc p
            where p.pronamespace = 'public'::regnamespace and p.proname like 'admin\_%' loop
    n := n + 1;
    q := 'select public.' || f.proname || '(' || (select coalesce(string_agg('null::' || format_type(t, null), ', ' order by o), '')
           from unnest((select proargtypes::oid[] from pg_proc where oid = f.oid)) with ordinality x(t, o)) || ')';
    perform pg_temp.be(null);
    perform pg_temp.ok('A1 ' || f.proname || ': anon may not run it', pg_temp.try('anon', q) = '42501' and not has_function_privilege('anon', f.oid, 'execute'));
    r := pg_temp.try('authenticated', q);
    perform pg_temp.ok('A2 ' || f.proname || ': no user in the token is refused', r = '42501', r);
    perform pg_temp.be('anna');
    r := pg_temp.try('authenticated', q);
    perform pg_temp.ok('A3 ' || f.proname || ': a non-admin is refused', r = '42501', r);
    -- the check is the function's own, not only a grant: as the owner too
    r := pg_temp.try('postgres', q);
    perform pg_temp.ok('A4 ' || f.proname || ': refused by the function itself', r = '42501', r);
    perform pg_temp.be('boss');
    r := pg_temp.try('authenticated', q);
    perform pg_temp.ok('A5 ' || f.proname || ': an admin is let in', r <> '42501', r);
  end loop;
  perform pg_temp.ok('A0 all the admin functions are there', n >= 6, n::text);
  perform pg_temp.ok('A6 no private admin function, nor the snapshot, is open to a browser role',
    not exists (select 1 from pg_proc p, unnest(array['anon', 'authenticated']) ro
                 where (p.pronamespace = 'private'::regnamespace and p.proname like 'admin\_%' or p.proname = 'calls_since')
                   and has_function_privilege(ro, p.oid, 'execute'))
    and not has_table_privilege('anon', 'private.admin_snapshot', 'select') and not has_table_privilege('authenticated', 'private.admin_snapshot', 'select'));
end $$;

-- B: people, by part of an email and by plant ID
select pg_temp.be('boss');
select plants.link_login(pg_temp.acct('anna'), 'mock', 'anna712@mock', '[{"vendor_id": "admin712-A", "name": "Anna home"}]');
select billing.set_chosen_plants(pg_temp.acct('anna'), array[plants.plant_for('mock', 'admin712-A')], now());
select pg_temp.ok('B1 by part of an email, any case', (select x->>'total' = '1' and x->'people'->0->>'email' = 'anna@admin712.test' from public.admin_people('ANNA@admin7') x));
select pg_temp.ok('B2 by plant ID', (select x->>'total' = '1' and x->'people'->0->>'email' = 'anna@admin712.test' from public.admin_people(' admin712-A ') x));
select pg_temp.ok('B3 a pattern sign is only itself', (select x->>'total' = '0' from public.admin_people('%@admin712') x));
select pg_temp.ok('B4 none found', (select x - 'counts' = '{"total": 0, "people": []}' from public.admin_people('no one here') x));
select pg_temp.ok('B5 a test user is marked', (select (x->'people'->0->>'test')::boolean from public.admin_people('testy@admin712') x));
select pg_temp.ok('B6 one person: plan, plant, login', (select x->'plan'->>'state' = 'trialing' and x->'plants'->0->>'name' = 'Anna home'
   and x->'plants'->0->>'plant' = 'admin712-A' and (x->'plants'->0->>'read')::boolean and x->'logins'->0->>'username' = 'anna712@mock' and x->>'done' = '[]'
   from public.admin_person(pg_temp.uid('anna')) x), public.admin_person(pg_temp.uid('anna'))::text);

select plants.link_login(pg_temp.acct('ben'), 'mock', 'ben712@mock', '[{"vendor_id": "admin712-B", "name": "Ben home"}]');

-- C: free plans: asked first (a dry run writes nothing), then given, extended, ended, each recorded
create function pg_temp.say(q text) returns text language plpgsql as $$ begin execute q; return 'ran'; exception when others then return sqlerrm; end $$;
create temp table t_dry as select public.admin_free_plan(pg_temp.uid('ben'), 'give', 6, 2) x;
select pg_temp.ok('C1 asking first writes nothing', (select (x->>'dry')::boolean and x->'would'->>'ends' is not null from t_dry)
  and not exists (select 1 from billing.grants where account = pg_temp.acct('ben')));
select pg_temp.ok('C2 a date that was not asked about is refused',
  pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 12, 2, %L, false)', pg_temp.uid('ben'), (select x->>'seen' from t_dry))) = 'The plan has changed. Open it again'
  and pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 6, 2, null, false)', pg_temp.uid('ben'))) = 'The plan has changed. Open it again'
  and not exists (select 1 from billing.grants where account = pg_temp.acct('ben')));
select public.admin_free_plan(pg_temp.uid('ben'), 'give', 6, 2, (select x->>'seen' from t_dry), false);
select pg_temp.ok('C3 given: 2 plants to the day asked about', (select g.places = 2 and g.ends_at = (select (x->'would'->>'ends')::timestamptz from t_dry)
  from billing.grants g where g.account = pg_temp.acct('ben')));
select pg_temp.ok('C4 a second press is refused', pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 6, 2, %L, false)', pg_temp.uid('ben'),
  (select x->>'seen' from t_dry))) = 'The plan has changed. Open it again');
select pg_temp.ok('C4b the other plan, same date, is refused', pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 6, 5, %L, false)', pg_temp.uid('anna'),
  (public.admin_free_plan(pg_temp.uid('anna'), 'give', 6, 2))->>'seen')) = 'The plan has changed. Open it again');
update billing.grants set starts_at = now() - interval '1 day' where account = pg_temp.acct('ben');
select pg_temp.ok('C4c asked about one person, pressed for another: refused', pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 6, 2, %L, false)', pg_temp.uid('anna'),
  (public.admin_free_plan(pg_temp.uid('carl'), 'give', 6, 2))->>'seen')) = 'The plan has changed. Open it again');
create temp table t_ext as select public.admin_free_plan(pg_temp.uid('ben'), 'extend', 6) x;
select public.admin_free_plan(pg_temp.uid('ben'), 'extend', 6, null, (select x->>'seen' from t_ext), false);
select pg_temp.ok('C5 extended from its end', (select g.ends_at = (select (x->'would'->>'ends')::timestamptz from t_ext)
  and g.ends_at > now() + interval '11 months' from billing.grants g where g.account = pg_temp.acct('ben')));
select pg_temp.ok('C6 the same extend again is refused', pg_temp.say(format('select public.admin_free_plan(%L, ''extend'', 6, null, %L, false)', pg_temp.uid('ben'),
  (select x->>'seen' from t_ext))) = 'The plan has changed. Open it again');
create temp table t_end as select public.admin_free_plan(pg_temp.uid('ben'), 'end') x;
select pg_temp.ok('C7 an end of another date is refused', pg_temp.say(format('select public.admin_free_plan(%L, ''end'', null, null, %L, false)', pg_temp.uid('ben'),
  (select x->>'seen' from t_dry))) = 'The plan has changed. Open it again');
select public.admin_free_plan(pg_temp.uid('ben'), 'end', null, null, (select x->>'seen' from t_end), false);
select pg_temp.ok('C8 ended now', (select g.ends_at = now() from billing.grants g where g.account = pg_temp.acct('ben')));
select pg_temp.ok('C9 each is recorded, with who did it', (select array_agg(kind order by id) = array['given_plan_give', 'given_plan_extend', 'given_plan_end']
   and bool_and(actor = 'admin:' || pg_temp.uid('boss')) from billing.account_events where account = pg_temp.acct('ben') and kind like 'given%'));
select pg_temp.ok('C10 and shown: on the person and on System', (select jsonb_array_length(x->'done') = 3 and x->'done'->0->>'kind' = 'given_plan_end' from public.admin_person(pg_temp.uid('ben')) x)
   and (select x->'done'->0->>'email' = 'ben@admin712.test' from public.admin_system() x));
-- C10b: what was done to a link, old or new (one transaction, one time: ben's three rows come first), is on System, and on no person
select pg_temp.be('boss');
do $$ declare o uuid := gen_random_uuid(); n uuid := gen_random_uuid(); m uuid := gen_random_uuid(); begin
  perform public.admin_link_make(o, 'Old 712', 'family', 3, 30);
  for i in 1..25 loop perform public.admin_link_make(gen_random_uuid(), 'New 712 ' || i, 'home', 6, 7); end loop;
  perform public.admin_link_copy(o);
  perform public.admin_link_cancel(o);
  perform public.admin_link_again(n, o, null);
end $$;
select pg_temp.ok('C10b a copy, the cancel of an older link and a link made again are shown, newest first', (select (select array_agg(e->>'kind' order by i) from jsonb_array_elements(x->'done') with ordinality t(e, i) where i between 4 and 6) = array['link_again', 'link_cancel', 'link_copy']
   and x->'done'->4->>'name' = 'Old 712' and x->'done'->4->>'plan' = 'Family' and x->'done'->4->>'months' = '3' and jsonb_array_length(x->'done') = 20 from public.admin_system() x), (public.admin_system()->'done')::text);
select pg_temp.ok('C10c and on no person', not exists (select 1 from jsonb_array_elements(public.admin_person(pg_temp.uid('ben'))->'done') e where e->>'kind' like 'link%'));
select pg_temp.ok('C11 3, 6 or 12 months only', pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 7, 2)', pg_temp.uid('ben'))) = '3, 6 or 12 months');
select pg_temp.ok('C12 a person with no account', pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 6, 2)', gen_random_uuid())) = 'They open the app once first');
-- a plan with no end date: ended too
insert into billing.grants (account, places, reason, starts_at) values (pg_temp.acct('testy'), 2, 'x', now() - interval '1 day');
select public.admin_free_plan(pg_temp.uid('testy'), 'end', null, null, (public.admin_free_plan(pg_temp.uid('testy'), 'end'))->>'seen', false);
select pg_temp.ok('C14 one with no end date is ended', (select ends_at = now() from billing.grants where account = pg_temp.acct('testy')));
-- a protected login's id on a made-up account: given_plan's own refusal reaches the page
do $$ declare u uuid := 'd0adadfe-0000-4000-8000-000000000712'; begin
  insert into auth.users (id, email, created_at) values (u, 'kept@admin712.test', now());
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', now());
end $$;
select pg_temp.ok('C13 a protected account is refused', pg_temp.say(format('select public.admin_free_plan(%L, ''give'', 6, 2)', pg_temp.uid('kept'))) = 'a protected account is never changed');

-- D: the snapshot. anna reads (free week) but has no reading; ben's plan ended; testy is left out
insert into billing.grants (account, places, reason, starts_at, ends_at)
values (pg_temp.acct('ben'), 5, 'x', now(), now() + interval '5 days'), (pg_temp.acct('testy'), 5, 'x', now(), now() + interval '5 days');
update billing.accounts set trial_started_at = now() - interval '8 days', trial_ends_at = now() - interval '1 day' where id = pg_temp.acct('ben');
insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end, past_due_since)
select pg_temp.acct('anna'), 'home', 'ZAR', 'year', 49000, 'past_due', now() - interval '1 hour', 1, now() - interval '1 hour', now() + interval '1 year', now() - interval '10 minutes';
insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end)
select pg_temp.acct(v), 'home', 'ZAR', i, m, 'active', now() - interval '1 hour', 1, now() - interval '1 hour', now() + interval '1 year' from (values ('testy', 'month', 9900), ('carl', 'year', 49000)) x(v, i, m);
-- ben's plant, chosen two hours ago, has never sent; testy and anna have one between them, anna's is read
set session_replication_role = replica;
insert into billing.seats (account, plant, chosen_at) values (pg_temp.acct('ben'), plants.plant_for('mock', 'admin712-B'), now() - interval '2 hours');
insert into public.readings (plant_id, sn, ts, pv_w) values (plants.plant_for('mock', 'admin712-A'), 'admin712-A1', extract(epoch from now())::bigint - 3660, 1);
-- sending reads the plant's answer (plants.now lastTs, SOLAR-794), as the poll's build leaves it
insert into plants.now (plant, answer, due_at, built_at)
values (plants.plant_for('mock', 'admin712-A'), jsonb_build_object('lastTs', extract(epoch from now())::bigint - 3660), now(), now())
on conflict (plant) do update set answer = excluded.answer;
insert into plants.brand_calls (day, kind, result, calls, ms_total, ms_max, plants, last_at, brand)
select (now() at time zone plants.market_tz())::date - d, k, r, n, n * 100, 900, 0, now(), b
  from (values (0, 'a712', 'ok', 7, 'mock'), (1, 'a712', 'ok', 5, 'mock'), (1, 'share:a712', '5xx', 3, 'mock'), (1, 'poll_run', 's9', 99, ''), (8, 'a712', 'ok', 50, 'mock')) v(d, k, r, n, b);
insert into msg.outbox (event_id, channel, lane, kind, dedupe_key, not_before, expires_at, status, done_at)
select 0, c, 'urgent', 'grid_down', 'admin712-' || c || s || o, now(), now(), s, now() - o
  from (values ('email', 'sent', interval '0'), ('push', 'sent', interval '0'), ('email', 'failed', interval '0'), ('email', 'sent', interval '25 hours')) v(c, s, o);
set session_replication_role = origin;
insert into private.mail_blocked (email, reason) values ('x@admin712.test', 'bounced'), ('y@admin712.test', 'complained'), ('testy@admin712.test', 'bounced');
insert into private.error_notes (at, fn, kind, n, sample) values
  (now() - interval '3 days', 'f712', 'k712', 4, 'old'), (now() - interval '2 hours', 'f712', 'k712', 2, 'mid'), (now() - interval '1 hour', 'f712', 'k712', 1, 'new'),
  (now() - interval '2 days', 'g712', 'k712', 9, 'x');
insert into private.job_checks (name, failing, since, detail) values ('cron:x712', true, now(), '{}'), ('cron:y712', false, now(), '{}');
insert into private.feedback (user_id, message, has_image) values (pg_temp.uid('anna'), 'hello 712', false);

-- pg_cron's tables, as the hosted database has them (a local stack has none)
do $$ begin
  if to_regclass('cron.job') is null then
    create schema if not exists cron;
    create table cron.job (jobid bigint, schedule text, command text, active boolean, jobname text);
    create table cron.job_run_details (jobid bigint, runid bigint, status text, start_time timestamptz, end_time timestamptz, return_message text);
  else
    delete from cron.job_run_details; delete from cron.job;
  end if;
end $$;
insert into cron.job (jobid, schedule, command, active, jobname) values
  (1, '* * * * *', 'select private.alerts_minute()', true, 'alerts'),
  (2, '20 3 * * *', $c$select private.call_fn('history', '{"task":"trim"}', 150000)$c$, true, 'history-trim'),
  (3, '40 4 * * *', 'select 1', true, 'agg-minute-rollup');
insert into cron.job_run_details (jobid, runid, status, start_time, end_time) values
  (3, 1, 'succeeded', now() - interval '9 hours', now() - interval '9 hours' + interval '41 seconds'),
  (1, 2, 'succeeded', now() - interval '2 minutes', now() - interval '2 minutes' + interval '2 seconds'),
  (1, 3, 'failed', now() - interval '1 minute', now() - interval '1 minute' + interval '1.5 seconds'),
  (2, 4, 'succeeded', now() - interval '1 hour', now() - interval '1 hour' + interval '0.1 seconds'),
  (1, 5, 'running', now(), null), (3, 6, 'starting', null, null);
insert into cron.job (jobid, schedule, command, active, jobname) values (9, '* * * * *', 'select 1', true, null);
insert into private.fn_calls (id, fn, shard, at, timeout_ms, outcome) values (-712, 'history:trim', null, now() - interval '1 hour', 5000, 'timeout');
select private.admin_snapshot_take();
select pg_temp.ok('D2 a plant with no minute for 60 minutes is not sending', (select (data->'plants'->>'n')::int - (select (data->'plants'->>'n')::int from t_base) = 2
  and (data->'plants'->>'sending') = (select data->'plants'->>'sending' from t_base) and data->'quiet'->'rows' @> '[{"name": "Anna home", "plant": "admin712-A"}, {"name": "Ben home", "plant": "admin712-B", "since": null}]' from private.admin_snapshot),
  (select (data->'quiet')::text from private.admin_snapshot));
-- the groups and the counts, over everyone; test users in none
create function pg_temp.up(k text) returns int language sql as $$ select (private.admin_counts()->>k)::int - (select (data->'c'->>k)::int from t_base) $$;
select pg_temp.ok('D1 accounts and this week, test user left out', pg_temp.up('all') = 5 and pg_temp.up('week') = 5, pg_temp.up('all')::text);
select pg_temp.ok('D3 paying, a yearly plan a twelfth; a refused payment is apart; a test user pays nothing',
  pg_temp.up('paying') = 1 and pg_temp.up('refused') = 1 and pg_temp.up('month_minor') = 4083 and private.admin_counts()->'plans' @> '[{"plan": "home", "period": "year", "n": 1}]', private.admin_counts()::text);
select pg_temp.ok('D4 free plans and ended', pg_temp.up('free_plan') = 1 and pg_temp.up('ended') = 0 and pg_temp.up('free_week') = 0, private.admin_counts()::text);
select pg_temp.mk('w1'), pg_temp.mk('w2'), pg_temp.mk('over'), pg_temp.mk('lapsed');
update billing.accounts a set trial_started_at = now() - interval '7 days' + v.l, trial_ends_at = now() + v.l
  from (values ('w1', interval '5 days'), ('w2', interval '2 days'), ('over', interval '-1 hour')) v(x, l) where a.id = pg_temp.acct(v.x);
-- ended later: still running until then
select pg_temp.mk('later');
insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end, ended_at)
select pg_temp.acct('later'), 'family', 'ZAR', 'month', 19900, 'ended', now() - interval '2 days', 1, now() - interval '2 days', now() + interval '28 days', now() + interval '1 day';
-- refused past its last day: the plan is over though its row says past_due
insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end, past_due_since)
select pg_temp.acct('lapsed'), 'home', 'ZAR', 'month', 9900, 'past_due', now() - interval '60 days', 1, now() - interval '30 days', now() + interval '1 day', now() - interval '29 days';
select pg_temp.ok('D4b free weeks: two, soonest end first', pg_temp.up('free_week') = 2 and (select x->>'total' = '2'
  and x->'people'->0->>'email' = 'w2@admin712.test' and x->'people'->1->>'email' = 'w1@admin712.test' from public.admin_people('@admin712', 'free_week') x), public.admin_people('@admin712', 'free_week')::text);
select pg_temp.ok('D4i a plan that ends later shows that end', (select (x->'people'->0->'plan'->>'ends')::timestamptz = now() + interval '1 day' from public.admin_people('later@admin712', 'paying') x));
select pg_temp.ok('D4c ended: a week over, and a refused plan past its last day', pg_temp.up('ended') = 2 and pg_temp.up('refused') = 1 and pg_temp.up('paying') = 2);
select pg_temp.ok('D4d the groups are what account_status says, for everyone', not exists (
  select 1 from private.admin_states(true) s left join lateral billing.account_status(s.account, now()) st on s.account is not null
   where s.grp is distinct from case when st.sub is not null and st.state = 'past_due' then 'refused' when st.sub is not null then 'paying'
                                     when st.state = 'active' then 'free_plan' when st.state = 'trialing' then 'free_week' when st.state = 'ended' then 'ended' else 'none' end));
select pg_temp.ok('D4e a list is its count, by plan and period too', (select bool_and((public.admin_people(null, f)->>'total') = (private.admin_counts()->>f))
   from unnest(array['free_week', 'free_plan', 'paying', 'refused', 'ended']) f)
  and (public.admin_people()->>'total') = (private.admin_counts()->>'all')
  and public.admin_people('@admin712', 'paying', 'home', 'year')->>'total' = '1' and public.admin_people('@admin712', 'paying', 'home', 'month')->>'total' = '0'
  and public.admin_people('@admin712', 'paying', 'family')->>'total' = '1');
select pg_temp.ok('D4f a test user is found by a search, and is in no list', public.admin_people('testy@admin712')->>'total' = '1'
  and public.admin_people('testy@admin712', 'paying')->>'total' = '0' and not (public.admin_people()->'people') @> '[{"email": "testy@admin712.test"}]');
insert into auth.users (id, email, created_at) select gen_random_uuid(), 'many' || g || '@admin712.test', now() - interval '1 year' from generate_series(1, 60) g;
select pg_temp.ok('D4g fifty at a time, each once, all of them', (select count(distinct e->>'id') = 60 and count(*) = 60 and min(x.t) = '60'
  from (select x->>'total' t, jsonb_array_elements(x->'people') e from unnest(array[0, 50, 100]) o, lateral public.admin_people('many', null, null, null, o) x
         where jsonb_array_length(x->'people') <= 50) x));
select pg_temp.ok('D4h the plants list: one row a plant, sending or not', (select x->'plants' @> '[{"name": "Anna home", "plant": "admin712-A", "email": "anna@admin712.test", "read": true}]'
   and (x->>'total')::int = (select (data->'plants'->>'n')::int from private.admin_snapshot order by at desc limit 1) from public.admin_plants() x), public.admin_plants()::text);
-- SOLAR-809: the last reading is the plant's answer's (plants.now lastTs), not the newest raw minute
set session_replication_role = replica;
insert into public.readings (plant_id, sn, ts, pv_w) values (plants.plant_for('mock', 'admin712-A'), 'admin712-A1', extract(epoch from now())::bigint - 60, 1);
set session_replication_role = origin;
select pg_temp.ok('D7b last reading from the plant''s answer, on Plants and on the person',
  (select (e->>'last')::timestamptz from public.admin_plants() x, jsonb_array_elements(x->'plants') e
    where (e->>'id')::bigint = plants.plant_for('mock', 'admin712-A'))
    = to_timestamp((select (n.answer->>'lastTs')::bigint from plants.now n where n.plant = plants.plant_for('mock', 'admin712-A')))
  and (select bool_and((e->>'last')::timestamptz = to_timestamp((select (n.answer->>'lastTs')::bigint from plants.now n where n.plant = plants.plant_for('mock', 'admin712-A'))))
         from jsonb_array_elements(public.admin_person(pg_temp.uid('anna'))->'plants') e where e->>'plant' = 'admin712-A'),
  public.admin_plants()::text);
select pg_temp.ok('D5 sign-up to paying', (select (data->'funnel'->>'signed_up')::int - (select (data->'funnel'->>'signed_up')::int from t_base) = 5
  and (data->'funnel'->>'linked')::int - (select (data->'funnel'->>'linked')::int from t_base) = 2
  and (data->'funnel'->>'on_plan')::int - (select (data->'funnel'->>'on_plan')::int from t_base) = 3
  and (data->'funnel'->>'paid')::int = (select (data->'funnel'->>'paid')::int from t_base) from private.admin_snapshot), (select (data->'funnel')::text from private.admin_snapshot));
select pg_temp.ok('D6 messages today', (select (data->'messages'->>'email')::int - (select (data->'messages'->>'email')::int from t_base) = 1
  and (data->'messages'->>'push')::int - (select (data->'messages'->>'push')::int from t_base) = 1
  and (data->'messages'->>'bounced')::int - (select (data->'messages'->>'bounced')::int from t_base) = 1 from private.admin_snapshot));
select pg_temp.ok('D7 errors: 24 hours counted, first of the days kept, no words', (select e->>'n' = '3' and (e->>'first')::timestamptz = now() - interval '3 days'
  from private.admin_snapshot, jsonb_array_elements(data->'errors') e where e->>'fn' = 'f712' and e->>'sample' is null)
  and not exists (select 1 from private.admin_snapshot, jsonb_array_elements(data->'errors') e where e->>'fn' = 'g712'));
select pg_temp.ok('D8 a job: its last finished run, result and time', (select j->>'status' = 'failed' and j->>'seconds' = '1.5' from (select data->'cron'->'jobs'->'alerts' j from private.admin_snapshot) x));
select pg_temp.ok('D9 a job that only sends a call: no time, and its answer', (select j->>'seconds' is null and j->>'call' = 'failed' from (select data->'cron'->'jobs'->'history-trim' j from private.admin_snapshot) x));
-- the running one ends, a thousand runs later: it is not lost, and the daily job keeps its last run
update private.admin_snapshot set at = at - interval '5 minutes';
update cron.job_run_details set status = 'succeeded', end_time = start_time + interval '7 seconds' where runid = 5;
update cron.job_run_details set status = 'failed', start_time = now(), end_time = now() + interval '3 seconds' where runid = 6;
insert into cron.job_run_details (jobid, runid, status, start_time, end_time)
select 2, 1000 + g, 'succeeded', now(), now() + interval '1 second' from generate_series(1, 10) g;
select private.admin_snapshot_take();
select pg_temp.ok('D10 a run still going, or not started, last time is read when it ends',
  (select j->'alerts'->>'seconds' = '7.0' and j->'agg-minute-rollup'->>'seconds' = '3.0' from (select data->'cron'->'jobs' j from private.admin_snapshot order by at desc limit 1) x));
select pg_temp.ok('D10a a job with no new run keeps its last', (select x->'jobs'->'agg-minute-rollup'->>'seconds' = '3.0'
  from private.admin_jobs((select jsonb_set(data->'cron', '{top}', '1010') from private.admin_snapshot order by at desc limit 1)) x));
delete from cron.job_run_details where runid > 4;
select pg_temp.ok('D10b a restored copy numbers its runs again: nothing old is kept',
  (select x->'jobs'->'alerts'->>'seconds' = '1.5' and not x->'jobs' ? 'gone712' from private.admin_jobs('{"top": 900000, "jobs": {"alerts": {"seconds": 99}}}') x));
-- the reader: a minute with a group not logged is not its last run
delete from private.poll_runs where minute > now() - interval '15 minutes';
insert into private.poll_runs (minute, shard, shards, scheduled_at, started_at, finished_at, plants, inverters) values
  (date_trunc('minute', now()) - interval '1 minute', 0, 2, now(), now(), now() + interval '30 seconds', 1, 1),
  (date_trunc('minute', now()) - interval '1 minute', 1, 2, now(), now(), now() + interval '40 seconds', 1, 1),
  (date_trunc('minute', now()), 0, 2, now(), now(), now() + interval '3 seconds', 1, 1);
select pg_temp.ok('D13 the reader: the last minute with all its groups', (select x->'reader'->>'seconds' = '40.0' from private.admin_jobs(null) x), private.admin_jobs(null)->>'reader');
select pg_temp.ok('D11 Overview', (select (x->'requests'->'days'->6->>'calls')::int >= 8 and (x->'requests'->'days'->7->>'calls')::int >= 7 and jsonb_array_length(x->'requests'->'days') = 8
   and x->'requests'->'kinds' @> '[{"kind": "a712", "calls": 8, "ms": 100}]' and not x->'requests'->'kinds' @> '[{"kind": "poll_run"}]'
   and x->'refused' @> jsonb_build_array(jsonb_build_object('email', 'anna@admin712.test'))
   and x->'ending' @> jsonb_build_array(jsonb_build_object('email', 'ben@admin712.test')) and not x->'ending' @> jsonb_build_array(jsonb_build_object('email', 'testy@admin712.test'))
   and x->'links'->>'open' is not null and x->'counts' = private.admin_counts() and (x->'next'->>'free_week')::timestamptz <= now() + interval '2 days' and x->'snapshot'->'cron' is null and x->'server'->>'growth' is null from public.admin_home() x), public.admin_home()::text);
select pg_temp.ok('D12 System', (select x->'alarms' @> '[{"name": "cron:x712"}]' and not x->'alarms' @> '[{"name": "cron:y712"}]' and x->'feedback'->0->>'message' = 'hello 712'
   and x->'snapshot'->'cron'->'jobs' ? 'alerts' from public.admin_system() x));

-- E: growth a day, and the trim: an hour's rows, and the first of each of 8 days
delete from private.admin_snapshot;
insert into private.admin_snapshot (at, db_bytes, data)
select g, pg_database_size(current_database()) - 8 * 10000000000, '{}' from generate_series(now() - interval '10 days', now() - interval '5 minutes', interval '5 minutes') g;
select private.admin_snapshot_take();
select pg_temp.ok('E1 kept: the last hour, and a row a day for 8 days', (select count(*) between 19 and 23 and min(at) >= now() - interval '8 days' from private.admin_snapshot),
  (select count(*)::text || ' from ' || min(at) from private.admin_snapshot));
select pg_temp.ok('E2 growth a day is known (the oldest kept row is 7 to 8 days old)', (select (private.admin_server()->>'growth')::bigint between 9900000000 and 11500000000), private.admin_server()->>'growth');
-- a restored copy keeps the snapshots it came with (0339)
insert into private.jobs_lease (until) select now() where not exists (select 1 from private.jobs_lease);
update private.jobs_lease set until = now() - interval '1 hour';
create temp table t_shots as select * from private.admin_snapshot;
delete from private.admin_snapshot;
select private.admin_snapshot_take();
select pg_temp.ok('E2b none taken while the jobs are off', not exists (select 1 from private.admin_snapshot));
update private.jobs_lease set until = now() + interval '1 hour';
select private.admin_snapshot_take();
select pg_temp.ok('E2c taken again', exists (select 1 from private.admin_snapshot));
select pg_temp.ok('E3 the job is on the list pg_cron is given', pg_get_functiondef('private.schedule_jobs'::regproc) ~ $r$\('admin-snapshot', +'3-58/5 \* \* \* \*', +\$c\$select private.admin_snapshot_take\(\)\$c\$\)$r$);

-- F (SOLAR-425): an admin sees every other person's plant read-only, with no seat; nobody else does
reset role;
select pg_temp.mk('ada'), pg_temp.mk('owen'), pg_temp.mk('olga'), pg_temp.mk('tess');
insert into private.admins (user_id) values (pg_temp.uid('ada'));
insert into private.test_users (user_id) values (pg_temp.uid('tess'));
select plants.link_login(pg_temp.acct('owen'), 'sunsynk', 'owen425@x', '[{"vendor_id": "v425-A", "name": "Owen home"}]');
select billing.set_chosen_plants(pg_temp.acct('owen'), array[plants.plant_for('sunsynk', 'v425-A')], now());
select plants.link_login(pg_temp.acct('olga'), 'sunsynk', 'olga425@x', '[{"vendor_id": "v425-B", "name": "Olga flat"}]');
select billing.set_chosen_plants(pg_temp.acct('olga'), array[plants.plant_for('sunsynk', 'v425-B')], now());
select plants.link_login(pg_temp.acct('tess'), 'sunsynk', 'tess425@x', '[{"vendor_id": "v425-T", "name": "Test plant"}]');
select billing.set_chosen_plants(pg_temp.acct('tess'), array[plants.plant_for('sunsynk', 'v425-T')], now());
-- the admin's own plant (one another person also reads can't be shown here: a second free week
-- on a plant ends; my_plant_ids leaves it out of the admin's view)
select plants.link_login(pg_temp.acct('ada'), 'sunsynk', 'ada425@x', '[{"vendor_id": "v425-D", "name": "Ada home"}]');
select billing.set_chosen_plants(pg_temp.acct('ada'), array[plants.plant_for('sunsynk', 'v425-D')], now());
create temp table t425 as select plants.plant_for('sunsynk', 'v425-A') a, plants.plant_for('sunsynk', 'v425-B') o, plants.plant_for('sunsynk', 'v425-D') b,
  plants.plant_for('sunsynk', 'v425-T') t, plants.plant_for('mock', 'admin712-A') m,
  (select l.id from plants.logins l where l.username = 'owen425@x') owen_login;
grant select on t425 to authenticated, anon;
create function pg_temp.ids(x text, q text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform pg_temp.be(x);
  set local role authenticated;
  execute q into r;
  reset role;
  return r;
exception when others then
  reset role;
  return to_jsonb(sqlstate);
end $$;
create function pg_temp.me_ids(x text) returns jsonb language sql as $$
  select pg_temp.ids(x, $q$select coalesce(jsonb_agg(jsonb_build_array(p->'id', coalesce(p->'view', 'false'))), '[]') from jsonb_array_elements(public.api_me()->'plants') p$q$) $$;

select pg_temp.ok('F1 the admin sees his own plant, then the others'', by name, marked view',
  pg_temp.me_ids('ada') = (select jsonb_build_array(jsonb_build_array(b, false), jsonb_build_array(o, true), jsonb_build_array(a, true)) from t425), pg_temp.me_ids('ada')::text);
select pg_temp.ok('F2 the plant menu lists the same plants, in the same order, marked view',
  pg_temp.ids('ada', $q$select jsonb_agg(jsonb_build_array(s->'id', coalesce(s->'view', 'false'))) from jsonb_array_elements(public.api_plant_states()) s$q$) = pg_temp.me_ids('ada'),
  pg_temp.ids('ada', $q$select jsonb_agg(jsonb_build_array(s->'id', coalesce(s->'view', 'false'))) from jsonb_array_elements(public.api_plant_states()) s$q$)::text);
select pg_temp.ok('F3 the admin reads the owner''s plant (my_plant), with no seat of his',
  pg_temp.ids('ada', $q$select to_jsonb(public.my_plant((select a from t425)))$q$) = (select to_jsonb(a) from t425)
  and not exists (select 1 from billing.seats se, t425 where se.account = pg_temp.acct('ada') and se.plant = t425.a),
  pg_temp.ids('ada', $q$select to_jsonb(public.my_plant((select a from t425)))$q$)::text);
select pg_temp.ok('F4 his own ids (alerts, bell, settings) do not grow',
  pg_temp.ids('ada', $q$select jsonb_agg(x) from public.my_plant_ids() x$q$) = (select jsonb_build_array(b) from t425));
select pg_temp.ok('F5 a setting on the owner''s plant is refused for the admin',
  pg_temp.ids('ada', $q$select public.api_plant_settings_set((select a from t425), '{"system_kwp": 9}')$q$) = '"42501"',
  pg_temp.ids('ada', $q$select public.api_plant_settings_set((select a from t425), '{"system_kwp": 9}')$q$)::text);
-- an alert on the owner's plant: in his bell, not the admin's
insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
select pg_temp.uid('owen'), a, 'grid_down', 'grid_down:v425', '{}', 1 from t425;
select pg_temp.ok('F6 an alert on the owner''s plant shows in his bell only',
  pg_temp.ids('owen', $q$select jsonb_array_length(public.api_alerts()->'items')$q$) = '1'
  and pg_temp.ids('ada', $q$select jsonb_array_length(public.api_alerts()->'items')$q$) = '0',
  concat_ws(' | ', pg_temp.ids('owen', $q$select public.api_alerts()$q$), pg_temp.ids('ada', $q$select public.api_alerts()$q$)));
select pg_temp.ok('F7 a test user''s plant and a fake plant are not shown',
  not pg_temp.me_ids('ada') @> (select jsonb_build_array(jsonb_build_array(t, true)) from t425)
  and not pg_temp.me_ids('ada') @> (select jsonb_build_array(jsonb_build_array(m, true)) from t425)
  and pg_temp.ids('ada', $q$select to_jsonb(public.my_plant((select t from t425)))$q$) = '"42501"'
  and pg_temp.ids('ada', $q$select to_jsonb(public.my_plant((select m from t425)))$q$) = '"42501"');
select pg_temp.ok('F8 a person who is no admin sees nothing new',
  pg_temp.me_ids('carl') = '[]' and pg_temp.ids('carl', $q$select to_jsonb(public.my_plant((select a from t425)))$q$) = '"42501"'
  and pg_temp.ids('carl', $q$select public.api_plant_states()$q$) = '[]',
  concat_ws(' | ', pg_temp.me_ids('carl'), pg_temp.ids('carl', $q$select to_jsonb(public.my_plant((select a from t425)))$q$), pg_temp.ids('carl', $q$select public.api_plant_states()$q$)));
select pg_temp.ok('F8b no token through the API (anon, or authenticated with no claims) is not the server',
  pg_temp.ids(null, $q$select to_jsonb(public.my_plant((select a from t425)))$q$) = '"42501"'
  and pg_temp.try('anon', 'select public.api_health((select a from t425))') in ('42501', '42883'),
  concat_ws(' | ', pg_temp.ids(null, $q$select to_jsonb(public.my_plant((select a from t425)))$q$), pg_temp.try('anon', 'select public.api_health((select a from t425))')));
insert into public.plant_energy (plant_id, bucket, period, pv_kwh, synced_at) select a, 'day', '2026-01-02', 12, now() from t425;
select pg_temp.ok('F8c the admin''s readers show the owner''s plant: earliest day, name',
  pg_temp.ids('ada', $q$select public.api_history_earliest((select a from t425))$q$) = '{"earliest": "2026-01-02"}'
  and pg_temp.ids('ada', $q$select public.api_overview((select a from t425))->'plant'->'name'$q$) = '"Owen home"',
  concat_ws(' | ', pg_temp.ids('ada', $q$select public.api_history_earliest((select a from t425))$q$), pg_temp.ids('ada', $q$select public.api_overview((select a from t425))->'plant'$q$)));
select pg_temp.ok('F9 the owner still sees only his own',
  pg_temp.me_ids('owen') = (select jsonb_build_array(jsonb_build_array(a, false)) from t425));
-- the owner removes the plant: it goes for the admin at once
select pg_temp.ids('owen', $q$select to_jsonb(public.api_link_remove((select owen_login from t425)))$q$);
select pg_temp.ok('F10 gone for the admin once the owner removes it',
  pg_temp.me_ids('ada') = (select jsonb_build_array(jsonb_build_array(b, false), jsonb_build_array(o, true)) from t425)
  and pg_temp.ids('ada', $q$select to_jsonb(public.my_plant((select a from t425)))$q$) = '"42501"', pg_temp.me_ids('ada')::text);
-- an owner whose plan ended keeps his own history; the admin no longer sees it
update billing.accounts set trial_started_at = now() - interval '8 days', trial_ends_at = now() - interval '1 day' where id = pg_temp.acct('olga');
select pg_temp.ok('F10b an ended owner still reads his plant; the admin does not',
  pg_temp.ids('olga', $q$select to_jsonb(public.my_plant((select o from t425)))$q$) = (select to_jsonb(o) from t425)
  and pg_temp.me_ids('ada') = (select jsonb_build_array(jsonb_build_array(b, false)) from t425)
  and pg_temp.ids('ada', $q$select to_jsonb(public.my_plant((select o from t425)))$q$) = '"42501"',
  concat_ws(' | ', pg_temp.ids('olga', $q$select to_jsonb(public.my_plant((select o from t425)))$q$), pg_temp.me_ids('ada')));
-- the owner deletes the account: gone too
select plants.link_login(pg_temp.acct('owen'), 'sunsynk', 'owen425b@x', '[{"vendor_id": "v425-C", "name": "Owen cottage"}]');
select billing.set_chosen_plants(pg_temp.acct('owen'), array[plants.plant_for('sunsynk', 'v425-C')], now());
select pg_temp.ok('F11 a new plant shows for the admin', pg_temp.me_ids('ada') @> jsonb_build_array(jsonb_build_array(plants.plant_for('sunsynk', 'v425-C'), true)));
select pg_temp.ids('owen', $q$select public.api_account_delete()$q$);
select pg_temp.ok('F12 gone for the admin once the owner deletes the account',
  not pg_temp.me_ids('ada') @> jsonb_build_array(jsonb_build_array(plants.plant_for('sunsynk', 'v425-C'), true)), pg_temp.me_ids('ada')::text);

do $$
declare r record; bad int := 0; n int := 0;
begin
  for r in select * from t_results order by t_results.n loop
    n := n + 1;
    if r.pass then raise notice 'ok   %', r.label; else bad := bad + 1; raise warning 'FAIL %: %', r.label, r.detail; end if;
  end loop;
  if bad > 0 then raise exception '% of % checks failed', bad, n; end if;
  raise notice 'all % checks passed', n;
end $$;
rollback;
