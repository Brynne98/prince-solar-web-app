-- SOLAR-869: the three sender jobs call their function only when it has work. Each job's own SQL,
-- read from private.schedule_jobs() as pg_cron gets it, runs here with private.call_fn kept, not sent.
-- LOCAL database only, with every migration applied. One transaction, rolled back.
-- (Each take against its gate: msg-outbox-tests P1-P2, msg-outbox-email-tests and -bulk-tests E1-E2.)

begin;
set client_min_messages = notice;
create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;

-- the calls a job made, kept
create table public.t_gate_calls (path text);
create or replace function private.call_fn(p_path text, p_body jsonb default '{}', p_timeout_ms int default 55000)
returns bigint language sql as $$ insert into public.t_gate_calls values (p_path) returning 1::bigint $$;
-- the reports due, as the test sets them (one function body: email_sweep's plan keeps it)
create table public.t_gate_reports (user_id uuid, plant_id bigint, d date, period text);
create or replace function private.reports_due(p_now timestamptz)
returns table (user_id uuid, plant_id bigint, d date, period text) language sql as $$
  select r.user_id, r.plant_id, r.d, r.period from public.t_gate_reports r
$$;
-- run one job's SQL as pg_cron has it; the functions it called
create function pg_temp.job(p_name text) returns text language plpgsql as $$
declare cmd text; r text;
begin
  cmd := (regexp_match(pg_get_functiondef('private.schedule_jobs'::regproc),
                       '\(''' || p_name || ''',\s*''[^'']+'',\s*\$c\$([^$]*)\$c\$\)'))[1];
  if cmd is null then raise exception 'no job %', p_name; end if;
  delete from public.t_gate_calls;
  execute cmd;
  select string_agg(path, ',') into r from public.t_gate_calls;
  return coalesce(r, '');
end $$;

create function pg_temp.pid(v bigint) returns bigint language sql as $$ select plants.plant_for('sunsynk', v::text) $$;
create function pg_temp.pids(v text) returns bigint[] language sql as $$
  select coalesce(array_agg(plants.plant_for('sunsynk', x) order by o), '{}') from unnest(v::text[]) with ordinality t(x, o)
$$;
-- an owner with chosen plants and a stored login (as msg-outbox-bulk-tests)
create function pg_temp.owner(p_name text, p_plants bigint[], p_at timestamptz default now() - interval '2 days')
returns uuid language plpgsql as $$
declare u uuid := gen_random_uuid(); a uuid; l uuid := gen_random_uuid();
begin
  insert into auth.users (id, email, created_at) values (u, p_name || '@gate.test', p_at);
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', p_at) returning id into a;
  perform plants.link_login(a, 'sunsynk', p_name,
    (select jsonb_agg(jsonb_build_object('id', x, 'name', 'Plant ' || x)) from unnest(p_plants) x), p_at, 'owner', l);
  update plants.logins set last_ok_at = now(), last_try = 'ok', last_try_at = now() where id = l;
  update plants.login_plants set linked_at = p_at where login = l;
  insert into public.plant_config (plant_id) select pg_temp.pid(x) from unnest(p_plants) x on conflict (plant_id) do nothing;
  perform billing.set_chosen_plants(a, pg_temp.pids(p_plants::text), p_at);
  return u;
end $$;

-- a clean start: no email or pop-up waiting, no error email pending or due
delete from msg.push_sends;
delete from msg.outbox where status = 'queued';
delete from private.error_notes;
insert into private.error_mail_state (id) values (true) on conflict do nothing;
update private.error_mail_state set window_start = null, pending = null, pending_key = null, summary = null,
       summary_day = (now() at time zone plants.market_tz())::date;

-- ---------------------------------------------------------------------------
-- notify-email: a report falls due with nothing queued; a 429's retry
do $$
declare u uuid := pg_temp.owner('g1', '{990069001}'); p bigint := pg_temp.pid(990069001); c text; o msg.outbox;
begin
  -- no report due: the sweeps run, nothing to send, no call
  c := pg_temp.job('notify-email');
  perform pg_temp.ok('N1 nothing queued, no report due: notify-email not called', c = '', c);

  -- the week's report falls due: the job's own sweep queues it, and the same run calls notify-email
  insert into public.t_gate_reports values (u, p, current_date, 'week');
  c := pg_temp.job('notify-email');
  select o2.* into o from msg.outbox o2 join public.email_queue q on q.id = o2.event_id
   where q.user_id = u and q.kind = 'report_week';
  perform pg_temp.ok('N2 a report falls due with an empty queue: queued and notify-email called in the same run',
    c = 'notify-email' and o.status = 'queued', format('calls %s, outbox %s', c, o.status));

  -- the call's send meets a 429: the row is given back for Retry-After, no call until then
  update msg.outbox x set not_before = now() where x.id = o.id;
  perform public.msg_email_done(t.claim, jsonb_build_array(jsonb_build_object('id', t.id, 'code', 429, 'retry_s', 30)))
     from public.msg_email_take(10, 'bulk') t where t.id = o.id;
  select * into o from msg.outbox x where x.id = o.id;
  c := pg_temp.job('notify-email');
  perform pg_temp.ok('N3 a 429 held for 30 s: notify-email not called in the meantime',
    c = '' and o.status = 'queued' and o.n429 = 1 and o.not_before > now(), format('calls %s, n429 %s', c, o.n429));
  update msg.outbox x set not_before = now() - interval '1 second' where x.id = o.id;
  c := pg_temp.job('notify-email');
  perform pg_temp.ok('N4 the Retry-After passed: notify-email called again', c = 'notify-email', c);
  -- a send just coming due counts (the call lands a few seconds after the look)
  update msg.outbox x set not_before = now() + interval '3 seconds' where x.id = o.id;
  perform pg_temp.ok('N5 due within 5 s: notify-email called', pg_temp.job('notify-email') = 'notify-email');
end $$;

-- a sweep that fails stops neither the other sweep nor the call
do $$
declare c text; n int;
begin
  create or replace function public.email_sweep() returns jsonb language plpgsql as $f$ begin raise exception 'sweep broke'; end $f$;
  c := pg_temp.job('notify-email');
  select count(*) into n from private.error_notes where fn = 'notify-email' and kind = 'email_sweep_failed';
  perform pg_temp.ok('N6 email_sweep failing: noted, and the job still calls notify-email for the due row',
    c = 'notify-email' and n = 1, format('calls %s, notes %s', c, n));
end $$;

-- a sweep cancelled (statement_timeout, lock wait) stops neither the other sweep nor the call
do $$
declare c text; n int;
begin
  create or replace function public.email_sweep() returns jsonb language plpgsql as $f$
  begin raise exception 'canceling statement due to statement timeout' using errcode = 'query_canceled'; end $f$;
  c := pg_temp.job('notify-email');
  -- SOLAR-870: noted as statement_timeout (the capacity watch), not as a sweep failure (E1)
  select count(*) filter (where kind = 'email_sweep_failed') * 10 + count(*) filter (where kind = 'statement_timeout')
    into n from private.error_notes where fn = 'notify-email';
  perform pg_temp.ok('N7 email_sweep cancelled: noted as statement_timeout, and the job still calls notify-email',
    c = 'notify-email' and n = 11, format('calls %s, sweep notes x10 + timeout notes %s', c, n));
end $$;

-- the failure note is best effort: a note that fails too still leaves the call
do $$
declare c text;
begin
  create or replace function public.error_notes_add(p_notes jsonb) returns void language plpgsql as $f$
  begin raise exception 'lock timeout' using errcode = 'lock_not_available'; end $f$;
  c := pg_temp.job('notify-email');
  perform pg_temp.ok('N9 sweep and its note both fail: notify-email still called', c = 'notify-email', c);
end $$;

-- the look reads the clock: the sweeps ran first in the same transaction and can take seconds
do $$
declare c text; o bigint;
begin
  perform pg_sleep(6);
  select x.id into o from msg.outbox x where x.channel = 'email' and x.status = 'queued' order by x.id limit 1;
  update msg.outbox x set not_before = clock_timestamp() + interval '2 seconds' where x.id = o;
  c := pg_temp.job('notify-email');
  perform pg_temp.ok('N8 due 2 s after the look, 6 s into the run: notify-email called', c = 'notify-email', c);
end $$;

-- a restored or cloned database (private.jobs_on false): no sweep, no error take
do $$
declare c text; m text;
begin
  insert into private.jobs_lease (id, until) values (true, clock_timestamp() - interval '1 hour')
    on conflict (id) do update set until = excluded.until;
  create table public.t_gate_swept (at timestamptz);
  create or replace function public.email_sweep() returns jsonb language plpgsql as $f$
  begin insert into public.t_gate_swept values (now()); return '{}'; end $f$;
  -- (the call itself is refused by private.call_fn when jobs are off; the test's call_fn keeps it)
  c := pg_temp.job('notify-email');
  perform pg_temp.ok('J1 jobs off: no sweep', not exists (select 1 from public.t_gate_swept), c);
  insert into private.error_notes (fn, kind, n, crashed, sample, at) values ('poll', 'jobs off test', 1, true, 'x', now() - interval '11 minutes');
  update private.error_mail_state set window_start = now() - interval '11 minutes';
  m := pg_temp.job('error-mail');
  perform pg_temp.ok('J2 jobs off: error take not run, nothing pending, no call',
    m = '' and (select pending_key is null from private.error_mail_state), m);
  delete from private.jobs_lease;
  delete from private.error_notes where kind = 'jobs off test';
  update private.error_mail_state set window_start = null;
end $$;

-- ---------------------------------------------------------------------------
-- notify-push: no pop-up waiting, no call (each take against the gate: msg-outbox-tests P1-P2)
do $$ begin
  perform pg_temp.ok('Q1 no pop-up waiting: notify-push not called', pg_temp.job('notify-push') = '');
end $$;

-- ---------------------------------------------------------------------------
-- error-mail: the take keeps time in the job; the function only when an email is due
do $$
declare c text; k text;
begin
  perform pg_temp.ok('M1 no error: error-alert not called', pg_temp.job('error-mail') = '');
  insert into private.error_notes (fn, kind, n, crashed, sample) values ('poll', 'gate test', 1, true, 'x');
  c := pg_temp.job('error-mail');
  perform pg_temp.ok('M2 a failure opens the 10-minute window: no call yet, window kept',
    c = '' and (select window_start is not null from private.error_mail_state), c);
  update private.error_mail_state set window_start = now() - interval '11 minutes';
  update private.error_notes set at = now() - interval '11 minutes';
  c := pg_temp.job('error-mail');
  select pending_key into k from private.error_mail_state;
  perform pg_temp.ok('M3 the window ended: error-alert called, the email pending',
    c = 'error-alert' and k like 'err-alert-%', format('calls %s, key %s', c, k));
  perform pg_temp.ok('M4 the function takes the same pending email', public.error_mail_take()->>'key' = k);
  c := pg_temp.job('error-mail');
  perform pg_temp.ok('M5 a failed send: still pending, called again next minute', c = 'error-alert', c);
  perform public.error_mail_done(k);
  perform pg_temp.ok('M6 sent: no call', pg_temp.job('error-mail') = '');
end $$;

-- ---------------------------------------------------------------------------
do $$ begin
  perform pg_temp.ok('S1 the gates closed to the API roles',
    not has_function_privilege('authenticated', 'private.push_due()', 'execute')
    and not has_function_privilege('authenticated', 'private.email_due()', 'execute')
    and not has_function_privilege('anon', 'private.email_sweeps()', 'execute'));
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
