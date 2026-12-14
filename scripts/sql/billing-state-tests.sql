-- SOLAR-641 state test: every walk-through in reports/billing-redesign-2026-11-22.md,
-- run against billing.account_state / plant_state with a moved clock (each call takes `at`).
-- Run by scripts/billing-state-test.mjs inside one transaction that is rolled back, on a
-- database at the newest migration (switched over: 0252 marks a new database live).
-- S1-S13 write subscription rows directly (pg_temp.pay) to walk the states; the P
-- blocks after them go through the real payment commands and the daily job.

set client_min_messages = notice;

create temp table t_results (n serial, label text, pass boolean, detail text);

-- the walks here move the clock by seconds with several day steps out at once: the fleet-wide
-- day gate (SOLAR-843, scripts/history-day-gate-test.mjs) is off for them
insert into public.app_config (key, value) values ('HISTORY_DAY_GAP_S', -1)
on conflict (key) do update set value = excluded.value;

create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;
create function pg_temp.eq(p_label text, p_got text, p_want text)
returns void language sql as $$
  insert into t_results (label, pass, detail)
  values (p_label, p_got is not distinct from p_want, format('got %s, want %s', coalesce(p_got, 'null'), coalesce(p_want, 'null')))
$$;
create function pg_temp.eqt(p_label text, p_got text, p_want timestamptz)
returns void language sql as $$
  insert into t_results (label, pass, detail)
  values (p_label, p_got::timestamptz is not distinct from p_want, format('got %s, want %s', coalesce(p_got, 'null'), coalesce(p_want::text, 'null')))
$$;
create function pg_temp.fails(p_label text, p_sql text, p_like text)
returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    insert into t_results (label, pass, detail) values (p_label, sqlerrm ilike '%' || p_like || '%', sqlerrm);
    return;
  end;
  insert into t_results (label, pass, detail) values (p_label, false, 'no error');
end $$;

-- SOLAR-659 (0277): a removed plant's rows go in a background run (private.history_delete_run),
-- which commits, so it can't run inside this transaction. Here it finishes at once, as the
-- delete did before; the H block turns this off to test the wait.
create function private.t659_rows(p bigint) returns void language plpgsql as $$
declare t text;
begin
  foreach t in array array['public.readings', 'public.strings', 'plants.inverter_5m', 'public.inverter_history', 'public.plant_energy',
                           'private.gaps', 'plants.day_energy'] loop
    execute format('delete from %s where plant_id = $1', t) using p;
  end loop;
end $$;
create function private.t659_drain() returns trigger language plpgsql as $$
begin
  perform private.t659_rows(new.plant_id);
  delete from private.history_delete_queue where plant_id = new.plant_id;
  return null;
end $$;
create trigger t659_drain after insert on private.history_delete_queue
  for each row execute function private.t659_drain();

-- the clock: day 0 is 1 Dec of pg_temp.y(), 10:00 in Johannesburg. y is at least two years
-- ahead, so the moved clock stays after now() (the delete and send paths read the real clock),
-- and is 2 more than a leap year, as 2026 was, so the month ends fall the same way.
create function pg_temp.y() returns int language sql stable as $$
  select y + (6 - y % 4) % 4 from (select extract(year from now())::int + 2 as y) s
$$;
create function pg_temp.t(p_days numeric) returns timestamptz language sql stable as $$
  select make_timestamptz(pg_temp.y(), 12, 1, 10, 0, 0, '+02') + p_days * interval '1 day'
$$;
-- the moved clock's raw readings (no day table reaches that far ahead): one table for the test,
-- rolled back with it (SOLAR-790 plan 3b: a plant's history is its readings and blocks)
do $$ begin
  execute format('create table public.readings_billing_test partition of public.readings for values from (%s) to (%s)',
                 extract(epoch from pg_temp.t(-400))::bigint, extract(epoch from pg_temp.t(800))::bigint);
end $$;
-- an unpaid plan's end (0248): the last millisecond of the local day p_days days after p
create function pg_temp.cut(p timestamptz, p_days int default 15) returns timestamptz language sql immutable as $$
  select (((p at time zone 'Africa/Johannesburg')::date + p_days + 1)::timestamp at time zone 'Africa/Johannesburg') - interval '1 millisecond'
$$;
create function pg_temp.acct(p_name text) returns uuid language plpgsql as $$
declare u uuid := gen_random_uuid(); a uuid;
begin
  insert into auth.users (id, email, created_at) values (u, p_name || '@state.test', pg_temp.t(0));
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', pg_temp.t(0)) returning id into a;
  return a;
end $$;
-- Our plant id for a brand's id (SOLAR-681): plants.plant_for makes the plant the first time, so
-- every plant here has the id a real plant gets; the ids inside the jsonb lists given to
-- link_login / list_seen are the brand's.
create function pg_temp.pid(v bigint) returns bigint language sql as $$ select plants.plant_for('sunsynk', v::text) $$;
create function pg_temp.pids(v text) returns bigint[] language sql as $$
  select coalesce(array_agg(plants.plant_for('sunsynk', x) order by o), '{}') from unnest(v::text[]) with ordinality t(x, o)
$$;
-- billing.link_login's old shape: the brand's ids in, the account's state out
create function pg_temp.link_login(a uuid, b text, n text, s uuid, p jsonb, at timestamptz default now(),
                                   actor text default 'owner', lid uuid default null) returns jsonb language plpgsql as $$
begin perform plants.link_login(a, b, n, p, at, actor, lid); return billing.account_state(a, at); end $$;
-- billing.plant_facts: no row means no trial used and no purge
create function pg_temp.purged(p bigint) returns timestamptz language sql as $$
  select history_purged_at from billing.plant_facts where plant = p $$;
create function pg_temp.trial_at(p bigint) returns timestamptz language sql as $$
  select trial_used_at from billing.plant_facts where plant = p $$;
-- the old public.share_claim_live / share_sync shapes (brand's id in)
create function pg_temp.share_claim_live(u uuid, sh uuid, v bigint, n text) returns text language sql as $$
  select (public.share_claim_any(u, sh, v::text, n))->>'result' $$;
create function pg_temp.share_sync(sh uuid, v text) returns void language sql as $$
  select plants.list_seen(sh, (select coalesce(jsonb_agg(jsonb_build_object('id', x)), '[]') from unnest(v::bigint[]) x)) $$;
create function pg_temp.link(p_acc uuid, p_user text, p_plants bigint[], p_at timestamptz) returns uuid language plpgsql as $$
begin
  perform plants.link_login(p_acc, 'sunsynk', p_user,
    (select jsonb_agg(jsonb_build_object('id', x, 'name', 'Plant ' || x)) from unnest(p_plants) x), p_at);
  return (select id from plants.logins where account = p_acc and username = p_user);
end $$;
create function pg_temp.choose(p_acc uuid, p_plants bigint[], p_at timestamptz) returns jsonb language sql as $$
  select billing.set_chosen_plants(p_acc, p_plants, p_at)
$$;
-- a same-plan yearly switch booked before SOLAR-761 (switch_interval no longer books one)
create function pg_temp.old_yearly(p_acc uuid, p_at timestamptz) returns void language plpgsql as $$
declare s billing.subscriptions := billing.live_sub(p_acc); nid uuid;
begin
  nid := (billing.price_keeping_offer(s.plan, 'ZA', 'year', s.offer, p_at)).id;
  update billing.subscriptions set next_price = nid, version = version + 1 where id = s.id;
  perform billing.bump(p_acc);
  perform billing.log_event(p_acc, p_at, 'owner', 'switch_interval', jsonb_build_object('interval', 'month', 'next_price', null),
                            jsonb_build_object('interval', 'year', 'next_price', nid));
end $$;
-- Stands in for start_checkout + apply_payment (phase 3): a new plan from p_at; paying ends the week.
create function pg_temp.pay(p_acc uuid, p_plan text, p_interval text, p_at timestamptz, p_offer text default null)
returns uuid language plpgsql as $$
declare pr billing.prices; s uuid;
begin
  select * into pr from billing.prices where plan = p_plan and market = 'ZA' and interval = p_interval
     and offer is not distinct from p_offer and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor, offer,
                                     status, started_at, billing_day, period_start, period_end)
  values (p_acc, pr.id, p_plan, 'ZAR', p_interval, pr.amount_minor, pr.extra_place_minor, p_offer, 'active', p_at,
          extract(day from p_at at time zone 'Africa/Johannesburg'), p_at,
          p_at + case p_interval when 'year' then interval '1 year' else interval '1 month' end)
  returning id into s;
  update billing.accounts set trial_ends_at = least(trial_ends_at, p_at) where id = p_acc and trial_started_at is not null;
  return s;
end $$;
-- Lookups return '<no plant>' / '<no key>' instead of null when the row or key is
-- missing, so a check that wants null proves the value is really null.
-- Billing's emails live in the one message queue since SOLAR-682. These read them the way the
-- old billing.outbox read, at a test's own clock: bo is one row per billing email, take hands
-- out what the queue would send at p_at (billing's check, the address checks, the facts), done
-- marks one sent at p_at.
create temp view bo as
select q.id, (q.data->>'account')::uuid account, q.kind as key, (q.data->>'invoice')::uuid invoice, q.data->>'ref' ref,
       q.key dedupe_key, q.due_at not_before, (q.data->>'expires_at')::timestamptz expires_at, q.created_at,
       (q.data->>'ended_at')::timestamptz ended_at,
       coalesce(o.status, case q.status when 'skipped' then 'dropped' else q.status end) status, q.sent_at, o.drop_reason
  from public.email_queue q left join msg.outbox o on o.event_id = q.id and o.channel = 'email'
 where q.kind in (select k.key from billing.outbox_kinds k);
create function pg_temp.mail(p_id bigint) returns billing.mail language sql as $$
  select billing.mail_of(q) from public.email_queue q where q.id = p_id
$$;
create function pg_temp.take(p_limit int, p_at timestamptz) returns jsonb language plpgsql as $$
declare q public.email_queue; why text; em text; out jsonb := '[]';
begin
  for q in select e.* from public.email_queue e join msg.outbox o on o.event_id = e.id and o.channel = 'email'
            where o.status = 'queued' and o.not_before <= p_at and e.kind in (select k.key from billing.outbox_kinds k)
            order by o.not_before, e.id limit p_limit loop
    why := billing.mail_check(q, p_at);
    if why = 'wait' then continue; end if;
    em := (select u.email::text from auth.users u where u.id = q.user_id);
    if why is null and em is null then why := 'no address'; end if;
    if why is null and private.mail_blocked(em) then why := 'address blocked'; end if;
    if why is not null then
      update msg.outbox set status = 'dropped', drop_reason = why, done_at = p_at where event_id = q.id and channel = 'email';
      continue;
    end if;
    out := out || jsonb_build_array(jsonb_build_object('id', q.id, 'key', q.kind, 'user', q.user_id, 'email', em,
             'unsub_token', case when (select k.reminder from billing.outbox_kinds k where k.key = q.kind)
                                 then public.email_unsub_token(q.user_id) end) || billing.mail_facts(q, p_at));
  end loop;
  return out;
end $$;
create function pg_temp.done(p_id bigint, p_at timestamptz) returns void language sql as $$
  update msg.outbox set status = 'sent', done_at = p_at where event_id = p_id and channel = 'email';
  update public.email_queue set sent_at = p_at where id = p_id;
$$;
create function pg_temp.key(p_obj jsonb, p_key text) returns text language sql as $$
  select case when p_obj is null then '<no plant>' when not p_obj ? p_key then '<no key>' else p_obj->>p_key end
$$;
create function pg_temp.st(p_acc uuid, p_at timestamptz, p_key text) returns text language sql as $$
  select pg_temp.key(billing.account_state(p_acc, p_at), p_key)
$$;
create function pg_temp.pp(p_acc uuid, p_at timestamptz, p_plant bigint, p_key text) returns text language sql as $$
  select pg_temp.key((select e from jsonb_array_elements(billing.account_state(p_acc, p_at)->'plants') e
                       where (e->>'plant')::bigint = p_plant), p_key)
$$;
create function pg_temp.ps(p_plant bigint, p_at timestamptz, p_key text) returns text language sql as $$
  select pg_temp.key(billing.plant_state(p_plant, p_at), p_key)
$$;
-- the account's latest plan row
create function pg_temp.sub(p_acc uuid) returns billing.subscriptions language sql as $$
  select * from billing.subscriptions where account = p_acc order by started_at desc limit 1
$$;
-- Stands in for the daily job (phase 2): records the first failed renewal try.
create function pg_temp.fail_renewal(p_sub uuid, p_at timestamptz) returns void language sql as $$
  update billing.subscriptions set status = 'past_due', past_due_since = p_at where id = p_sub
$$;

savepoint phase1;

-- ---------------------------------------------------------------------------
-- L1 (final re-score, Sol) the link and claim writes and the account delete wait for a
--    billing run (they take its lock shared), and a share claim writes the billing claim and
--    the link row together. First in the file, while this transaction holds no billing-run
--    lock yet: each call runs in a block that is rolled back, which lets go of the locks it took.
-- ---------------------------------------------------------------------------
create function pg_temp.run_lock_held() returns text language sql as $$
  select string_agg(mode, ',' order by mode) from pg_locks where locktype = 'advisory'
     and classid = 3 and objid = 0 and objsubid = 2 and pid = pg_backend_pid() and granted
$$;
-- runs p_sql in a block that is rolled back: the billing-run lock it held ('none'), or its error
create function pg_temp.run_lock_of(p_sql text) returns text language plpgsql as $$
declare held text;
begin
  begin
    execute p_sql;
    held := coalesce(pg_temp.run_lock_held(), 'none');
    raise exception 'run_lock_of: undo';
  exception when others then
    if sqlerrm <> 'run_lock_of: undo' then held := 'error: ' || sqlerrm; end if;
  end;
  return held;
end $$;

do $$
declare a uuid := pg_temp.acct('l1'); d uuid := pg_temp.acct('l1d'); u uuid; ud uuid; sh uuid; su uuid := gen_random_uuid(); r jsonb;
        live text; live_ok boolean; err text;
begin
  select user_id into u from billing.accounts where id = a;
  perform pg_temp.pay(a, 'home', 'month', now());
  -- plants.claim needs the share login to exist (0283); the later blocks find this one
  if not exists (select 1 from plants.logins where kind = 'share') then
    insert into auth.users (id, email, created_at) values (su, 'l1share@state.test', now());
    insert into plants.logins (user_id, brand, username, status, kind) values (su, 'sunsynk', 'l1share', 'ok', 'share');
  end if;
  perform pg_temp.ok('L1 starts with no billing-run lock held', pg_temp.run_lock_held() is null, pg_temp.run_lock_held());
  perform pg_temp.eq('L1 a link or claim write waits for a billing run',
    pg_temp.run_lock_of(format('select public.billing_links(%L, %L)', 'claim_plant',
                               jsonb_build_object('user', u, 'plant', 990150001, 'name', 'L1'))), 'ShareLock');
  select user_id into ud from billing.accounts where id = d;
  perform set_config('request.jwt.claims', json_build_object('sub', ud, 'role', 'authenticated')::text, true);
  perform pg_temp.eq('L1 the account delete waits for a billing run',
    pg_temp.run_lock_of($q$do $d$ begin if public.api_account_delete()->>'deleted' is distinct from 'true' then
      raise exception 'not deleted'; end if; end $d$ $q$), 'ShareLock');
  perform set_config('request.jwt.claims', '', true);

  begin
    -- the one share login, made here when there is none (pg_temp.share_login comes later in the file)
    select id into sh from plants.logins where kind = 'share';
    if sh is null then
      insert into auth.users (id, email, created_at) values (su, 'l1share@state.test', now());
      insert into plants.logins (user_id, brand, username, status, kind) values (su, 'sunsynk', 'l1share', 'ok', 'share')
      returning id into sh;
    end if;
    update plants.logins set status = 'ok' where id = sh;
    r := public.share_claim_any(u, sh, '990150003', 'L1 live');
    live := r->>'result';
    live_ok := exists (select 1 from plants.claims where plant = pg_temp.pid(990150003) and account = a)
           and exists (select 1 from plants.user_plants where plant_id = pg_temp.pid(990150003) and user_id = u and via_share);
    raise exception 'L1: undo';
  exception when others then
    if sqlerrm <> 'L1: undo' then err := sqlerrm; end if;
  end;
  perform pg_temp.ok('L1 share claims run', err is null, err);
  perform pg_temp.eq('L1 a share claim: claimed by the live rules', live, 'claimed');
  perform pg_temp.ok('L1 ... the billing claim and the link row written together', live_ok);
exception when others then perform set_config('request.jwt.claims', '', true); perform pg_temp.ok('L1 runs', false, sqlerrm);
end $$;

-- ---------------------------------------------------------------------------
-- S1 free week, then pay
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s1'); r jsonb; s uuid;
begin
  perform pg_temp.link(a, 's1', '{990000101,990000102,990000103}', pg_temp.t(0));
  perform pg_temp.eq('S1 linked, nothing chosen: none', pg_temp.st(a, pg_temp.t(0), 'state'), 'none');
  perform pg_temp.eq('S1 none may choose', pg_temp.st(a, pg_temp.t(0), 'may_choose'), 'true');
  perform pg_temp.eq('S1 fit-all plan for 3 plants', pg_temp.st(a, pg_temp.t(0), 'fit_all_plan'), 'family');
  perform pg_temp.fails('S1 an empty choice does not start the week',
    format('select billing.set_chosen_plants(%L, ''{}'', %L)', a, pg_temp.t(0)), 'at least one plant');

  r := pg_temp.choose(a, pg_temp.pids('{990000101,990000102}'), pg_temp.t(0));
  perform pg_temp.eq('S1 choosing starts the week', r->>'state', 'trialing');
  perform pg_temp.eqt('S1 week ends day 7', r->>'trial_ends_at', pg_temp.t(7));
  perform pg_temp.eq('S1 week places', r->>'places', '5');
  perform pg_temp.eq('S1 chosen 2', r->>'chosen', '2');
  perform pg_temp.eq('S1 linked 3', r->>'linked', '3');
  perform pg_temp.eq('S1 open 3', r->>'open', '3');
  perform pg_temp.eq('S1 chosen plant read', pg_temp.pp(a, pg_temp.t(1), pg_temp.pid(990000101), 'read_now'), 'true');
  perform pg_temp.eq('S1 other plant locked', pg_temp.pp(a, pg_temp.t(1), pg_temp.pid(990000103), 'locked'), 'true');
  perform pg_temp.eq('S1 locked plant not read', pg_temp.pp(a, pg_temp.t(1), pg_temp.pid(990000103), 'read_now'), 'false');
  perform pg_temp.eq('S1 poller: chosen plant read', pg_temp.ps(pg_temp.pid(990000101), pg_temp.t(1), 'read_now'), 'true');
  perform pg_temp.eq('S1 poller: locked plant not read', pg_temp.ps(pg_temp.pid(990000103), pg_temp.t(1), 'read_now'), 'false');
  perform pg_temp.ok('S1 only seated plants used their week',
    (select count(*) = 2 and bool_and(trial_used_by = a) from billing.plant_facts where plant in (pg_temp.pid(990000101), pg_temp.pid(990000102)) and trial_used_at = pg_temp.t(0))
    and (pg_temp.trial_at(pg_temp.pid(990000103)) is null));
  perform pg_temp.eq('S1 one login in the week', pg_temp.st(a, pg_temp.t(1), 'may_add_login'), 'false');
  perform pg_temp.fails('S1 second login refused in the week',
    format('select pg_temp.link_login(%L, ''sunsynk'', ''s1b'', null, ''[{"id":990000109}]'', %L)', a, pg_temp.t(1)), 'one login');

  r := pg_temp.choose(a, pg_temp.pids('{990000101,990000103}'), pg_temp.t(1));
  perform pg_temp.eq('S1 switch inside the week', r->>'chosen', '2');
  perform pg_temp.eq('S1 switched-out plant locked', pg_temp.pp(a, pg_temp.t(1), pg_temp.pid(990000102), 'locked'), 'true');
  perform pg_temp.ok('S1 switch logged', (select count(*) = 2 from billing.account_events where account = a and kind = 'set_chosen_plants'));

  s := pg_temp.pay(a, 'home', 'month', pg_temp.t(3));
  r := billing.account_state(a, pg_temp.t(3));
  perform pg_temp.eq('S1 paid: active', r->>'state', 'active');
  perform pg_temp.eq('S1 paid: plan', r->>'plan', 'home');
  perform pg_temp.eq('S1 paid: price', r->>'amount_minor', '9900');
  perform pg_temp.eq('S1 paid: places', r->>'places', '2');
  perform pg_temp.eqt('S1 paying ends the week', r->>'trial_ends_at', pg_temp.t(3));
  perform pg_temp.eqt('S1 next charge', r->>'next_charge_at', pg_temp.t(3) + interval '1 month');
  perform pg_temp.eq('S1 paid may add login', r->>'may_add_login', 'true');
  perform pg_temp.eq('S1 paid may not delete', r->>'may_delete', 'false');
  perform pg_temp.fails('S1 Home holds 2 plants',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990000101,990000102,990000103}''), %L)', a, pg_temp.t(4)), '2 places');
  perform pg_temp.eq('S1 still trialing at day 2 (clock moved back)', pg_temp.st(a, pg_temp.t(2), 'state'), 'trialing');
  perform pg_temp.eq('S1 renewal due, no try recorded: still active', pg_temp.st(a, pg_temp.t(4) + interval '1 month', 'state'), 'active');
  perform pg_temp.fail_renewal(s, pg_temp.t(3) + interval '1 month');
  perform pg_temp.eq('S1 failed try recorded: past_due', pg_temp.st(a, pg_temp.t(4) + interval '1 month', 'state'), 'past_due');
end $$;

-- ---------------------------------------------------------------------------
-- S2 week ends unpaid
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s2'); r jsonb;
begin
  perform pg_temp.link(a, 's2', '{990000201,990000202}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990000201}'), pg_temp.t(0));
  perform pg_temp.eq('S2 day 6.9 still trialing', pg_temp.st(a, pg_temp.t(6.9), 'state'), 'trialing');
  r := billing.account_state(a, pg_temp.t(7));
  perform pg_temp.eq('S2 day 7: ended', r->>'state', 'ended');
  perform pg_temp.eqt('S2 access ended day 7', r->>'access_ended_at', pg_temp.t(7));
  perform pg_temp.eq('S2 places 0', r->>'places', '0');
  perform pg_temp.eq('S2 choice kept', r->>'chosen', '1');
  perform pg_temp.eq('S2 no login added', r->>'may_add_login', 'false');
  perform pg_temp.eq('S2 no choosing', r->>'may_choose', 'false');
  perform pg_temp.eq('S2 may delete', r->>'may_delete', 'true');
  perform pg_temp.eq('S2 reading stops', pg_temp.pp(a, pg_temp.t(7), pg_temp.pid(990000201), 'read_now'), 'false');
  perform pg_temp.eqt('S2 history kept to day 37', pg_temp.pp(a, pg_temp.t(7), pg_temp.pid(990000201), 'delete_at'), pg_temp.t(37));
  perform pg_temp.eq('S2 poller stops', pg_temp.ps(pg_temp.pid(990000201), pg_temp.t(7), 'read_now'), 'false');
  perform pg_temp.eqt('S2 never-chosen plant: delete now', pg_temp.ps(pg_temp.pid(990000202), pg_temp.t(8), 'delete_at'), pg_temp.t(8));
  perform pg_temp.fails('S2 choosing refused', format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990000202}''), %L)', a, pg_temp.t(8)), 'ended');
  perform pg_temp.fails('S2 new login refused', format('select pg_temp.link_login(%L, ''sunsynk'', ''s2b'', null, ''[]'', %L)', a, pg_temp.t(8)), 'without a plan');
  r := pg_temp.link_login(a, 'sunsynk', 's2', null, '[{"id":990000201},{"id":990000202}]', pg_temp.t(8));
  perform pg_temp.eq('S2 reconnecting the same login allowed', r->>'state', 'ended');
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(20));
  perform pg_temp.eq('S2 one payment reads again', pg_temp.pp(a, pg_temp.t(20), pg_temp.pid(990000201), 'read_now'), 'true');
end $$;

-- ---------------------------------------------------------------------------
-- S3 removing the only login after the week
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s3'); l uuid; r jsonb;
begin
  l := pg_temp.link(a, 's3', '{990000301,990000302}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990000301,990000302}'), pg_temp.t(0));
  r := plants.remove_login(a, l, pg_temp.t(10));
  perform pg_temp.eq('S3 both plants lose protection', r->>'unprotected', ('[' || pg_temp.pid(990000301) || ', ' || pg_temp.pid(990000302) || ']'));
  perform pg_temp.eq('S3 still ended (week used)', r->>'state', 'ended');
  perform pg_temp.eq('S3 nothing linked', r->>'linked', '0');
  perform pg_temp.eq('S3 nothing chosen', r->>'chosen', '0');
  perform pg_temp.eqt('S3 history deleted at once', (pg_temp.purged(pg_temp.pid(990000301))::text), pg_temp.t(10));
  perform pg_temp.ok('S3 seats closed as login_removed',
    (select count(*) = 2 from billing.seats where account = a and close_reason = 'login_removed' and closed_at = pg_temp.t(10)));
  perform pg_temp.fails('S3 no new login without a plan',
    format('select pg_temp.link_login(%L, ''sunsynk'', ''s3'', null, ''[{"id":990000301}]'', %L)', a, pg_temp.t(11)), 'without a plan');
end $$;

-- ---------------------------------------------------------------------------
-- S4 two accounts share a plant, one paid one not; a share claim reads too
-- ---------------------------------------------------------------------------
do $$
declare a1 uuid := pg_temp.acct('s4a'); a2 uuid := pg_temp.acct('s4b'); a3 uuid := pg_temp.acct('s4c'); s uuid;
begin
  perform pg_temp.link(a2, 's4b', '{990000401}', pg_temp.t(0));
  perform pg_temp.choose(a2, pg_temp.pids('{990000401}'), pg_temp.t(0));
  perform pg_temp.link(a1, 's4a', '{990000401}', pg_temp.t(0));
  perform pg_temp.eq('S4 week used by the other account: pay screen', pg_temp.st(a1, pg_temp.t(0), 'state'), 'ended');
  s := pg_temp.pay(a1, 'home', 'month', pg_temp.t(1));
  perform pg_temp.choose(a1, pg_temp.pids('{990000401}'), pg_temp.t(1));
  perform pg_temp.eq('S4 plant read for the payer', pg_temp.pp(a1, pg_temp.t(8), pg_temp.pid(990000401), 'read_now'), 'true');
  perform pg_temp.eq('S4 not read for the unpaid one', pg_temp.pp(a2, pg_temp.t(8), pg_temp.pid(990000401), 'read_now'), 'false');
  perform pg_temp.eq('S4 unpaid one: no kept-until, the payer keeps it', pg_temp.pp(a2, pg_temp.t(8), pg_temp.pid(990000401), 'delete_at'), null);
  perform pg_temp.eq('S4 poller reads it', pg_temp.ps(pg_temp.pid(990000401), pg_temp.t(8), 'read_now'), 'true');
  perform pg_temp.eq('S4 protected', pg_temp.ps(pg_temp.pid(990000401), pg_temp.t(8), 'protected'), 'true');
  update billing.subscriptions set cancel_at_period_end = true where id = s;
  perform pg_temp.eqt('S4 both ended: latest end + 30 days', pg_temp.ps(pg_temp.pid(990000401), pg_temp.t(40), 'delete_at'),
                      pg_temp.t(1) + interval '1 month' + interval '30 days');

  perform pg_temp.pid(990000403);
  insert into plants.claims (plant, account, claimed_at) values (pg_temp.pid(990000403), a3, pg_temp.t(0));
  perform pg_temp.choose(a3, pg_temp.pids('{990000403}'), pg_temp.t(0));
  perform pg_temp.eq('S4 share claim is a route', pg_temp.pp(a3, pg_temp.t(1), pg_temp.pid(990000403), 'read_now'), 'true');
end $$;

-- ---------------------------------------------------------------------------
-- S5 two logins reach the same plant
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s5'); l1 uuid; l2 uuid; r jsonb;
begin
  l1 := pg_temp.link(a, 's5a', '{990000501,990000502}', pg_temp.t(0));
  perform pg_temp.pay(a, 'family', 'month', pg_temp.t(0));
  l2 := pg_temp.link(a, 's5b', '{990000502,990000503}', pg_temp.t(0));
  perform pg_temp.ok('S5 plant on two logins: two rows', (select count(*) = 2 from plants.login_plants where plant = pg_temp.pid(990000502)));
  r := pg_temp.choose(a, pg_temp.pids('{990000501,990000502,990000503}'), pg_temp.t(1));
  perform pg_temp.eq('S5 linked counts the plant once', r->>'linked', '3');
  perform pg_temp.ok('S5 one seat', (select count(*) = 1 from billing.seats where plant = pg_temp.pid(990000502) and closed_at is null));
  r := plants.remove_login(a, l1, pg_temp.t(2));
  perform pg_temp.eq('S5 only the plant with no other route loses its seat', r->>'unprotected', ('[' || pg_temp.pid(990000501) || ']'));
  perform pg_temp.eq('S5 shared plant still read', pg_temp.pp(a, pg_temp.t(2), pg_temp.pid(990000502), 'read_now'), 'true');
  perform pg_temp.eq('S5 chosen 2', r->>'chosen', '2');
end $$;

-- ---------------------------------------------------------------------------
-- S6 a login needs reconnecting
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s6'); l uuid;
begin
  l := pg_temp.link(a, 's6', '{990000601}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990000601}'), pg_temp.t(0));
  update plants.logins set status = 'needs_reconnect' where id = l;
  perform pg_temp.eq('S6 broken login: not read', pg_temp.pp(a, pg_temp.t(1), pg_temp.pid(990000601), 'read_now'), 'false');
  perform pg_temp.eq('S6 needs reconnect', pg_temp.pp(a, pg_temp.t(1), pg_temp.pid(990000601), 'needs_reconnect'), 'true');
  perform pg_temp.eq('S6 history kept', pg_temp.ps(pg_temp.pid(990000601), pg_temp.t(1), 'protected'), 'true');
  perform pg_temp.eq('S6 no delete date', pg_temp.ps(pg_temp.pid(990000601), pg_temp.t(1), 'delete_at'), null);
  perform pg_temp.eq('S6 still chosen', pg_temp.pp(a, pg_temp.t(1), pg_temp.pid(990000601), 'chosen'), 'true');
  perform pg_temp.link_login(a, 'sunsynk', 's6', gen_random_uuid(), '[{"id":990000601}]', pg_temp.t(2));
  perform pg_temp.eq('S6 reconnected: read again', pg_temp.pp(a, pg_temp.t(2), pg_temp.pid(990000601), 'read_now'), 'true');
  perform pg_temp.eq('S6 reconnected: flag gone', pg_temp.pp(a, pg_temp.t(2), pg_temp.pid(990000601), 'needs_reconnect'), 'false');
end $$;

-- ---------------------------------------------------------------------------
-- S7 failed card through day 15; paying inside the window
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s7'); b uuid := pg_temp.acct('s7b'); s uuid; p timestamptz := pg_temp.t(0) + interval '1 month'; r jsonb;
begin
  s := pg_temp.pay(a, 'home', 'month', pg_temp.t(0));
  perform pg_temp.link(a, 's7', '{990000701}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990000701}'), pg_temp.t(0));
  perform pg_temp.eqt('S7 next charge on the due date', pg_temp.st(a, p - interval '1 hour', 'next_charge_at'), p);
  perform pg_temp.eq('S7 due, not tried: active', pg_temp.st(a, p + interval '1 day', 'state'), 'active');
  perform pg_temp.eq('S7 due, not tried: no past_due_since', pg_temp.st(a, p + interval '1 day', 'past_due_since'), null);
  perform pg_temp.fails('S7 past_due_since only with past_due',
    format('update billing.subscriptions set past_due_since = %L where id = %L', p, s), 'subscriptions_check');
  -- no card to charge: no retry date to promise (review fix 11)
  perform pg_temp.fail_renewal(s, p);
  perform pg_temp.eq('S7 past due, no card: no retry date', pg_temp.st(a, p + interval '1 day', 'next_retry_at'), null);
  perform pg_temp.eq('S7 past due, no card: no charge date', pg_temp.st(a, p + interval '1 day', 'next_charge_at'), null);
  insert into billing.payment_methods (account, provider, auth_ref, reusable, last4, exp_month, exp_year, active, created_at)
  values (a, 'paystack', 'AUTH_s7', true, '0007', 12, pg_temp.y() + 4, true, pg_temp.t(0));
  r := billing.account_state(a, p + interval '1 day');
  perform pg_temp.eq('S7 day 1: past_due', r->>'state', 'past_due');
  perform pg_temp.eqt('S7 day 0 is the due date', r->>'past_due_since', p);
  perform pg_temp.eqt('S7 next retry day 3', r->>'next_retry_at', p + interval '3 days');
  perform pg_temp.eqt('S7 plan ends at the end of day 15', r->>'plan_ends_at', pg_temp.cut(p));
  perform pg_temp.eq('S7 reading goes on', pg_temp.pp(a, p + interval '1 day', pg_temp.pid(990000701), 'read_now'), 'true');
  perform pg_temp.eq('S7 no switching', r->>'may_switch', 'false');
  perform pg_temp.fails('S7 choosing refused while past_due',
    format('select billing.set_chosen_plants(%L, ''{}'', %L)', a, p + interval '1 day'), 'past_due');
  perform pg_temp.eqt('S7 day 8: next retry day 14', pg_temp.st(a, p + interval '8 days', 'next_retry_at'), p + interval '14 days');
  perform pg_temp.eq('S7 day 14.5: still past_due', pg_temp.st(a, p + interval '14 days 12 hours', 'state'), 'past_due');
  perform pg_temp.eq('S7 day 14.5: no retries left', pg_temp.st(a, p + interval '14 days 12 hours', 'next_retry_at'), null);
  perform pg_temp.eq('S7 day 15, its hour: still past_due (0248)', pg_temp.st(a, p + interval '15 days', 'state'), 'past_due');
  perform pg_temp.eq('S7 last millisecond before the cutoff: past_due', pg_temp.st(a, pg_temp.cut(p) - interval '1 millisecond', 'state'), 'past_due');
  r := billing.account_state(a, pg_temp.cut(p));
  perform pg_temp.eq('S7 end of day 15: ended', r->>'state', 'ended');
  perform pg_temp.eqt('S7 ended at the end of day 15', r->>'access_ended_at', pg_temp.cut(p));
  perform pg_temp.eq('S7 end of day 15: not read', pg_temp.pp(a, pg_temp.cut(p), pg_temp.pid(990000701), 'read_now'), 'false');
  perform pg_temp.eqt('S7 history kept 30 days', pg_temp.pp(a, pg_temp.cut(p), pg_temp.pid(990000701), 'delete_at'), pg_temp.cut(p) + interval '30 days');
  perform pg_temp.eqt('S7 day 4: next retry day 7', pg_temp.st(a, p + interval '4 days', 'next_retry_at'), p + interval '7 days');
  -- paid on day 10: same billing day, next period
  update billing.subscriptions set status = 'active', past_due_since = null, period_start = p, period_end = p + interval '1 month' where id = s;
  r := billing.account_state(a, p + interval '10 days');
  perform pg_temp.eq('S7 paid on day 10: active', r->>'state', 'active');
  perform pg_temp.eqt('S7 billing date kept', r->>'next_charge_at', p + interval '1 month');
  perform pg_temp.eq('S7 paid: read', pg_temp.pp(a, p + interval '10 days', pg_temp.pid(990000701), 'read_now'), 'true');
  -- yearly price copied
  perform pg_temp.pay(b, 'family', 'year', pg_temp.t(0));
  perform pg_temp.eq('S7 yearly = 10 months', pg_temp.st(b, pg_temp.t(1), 'amount_minor'), '199000');
end $$;

-- ---------------------------------------------------------------------------
-- S8 cancel
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s8'); s uuid; e timestamptz := pg_temp.t(0) + interval '1 month'; r jsonb;
begin
  s := pg_temp.pay(a, 'home', 'month', pg_temp.t(0));
  perform pg_temp.link(a, 's8', '{990000801}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990000801}'), pg_temp.t(0));
  update billing.subscriptions set cancel_at_period_end = true where id = s;
  r := billing.account_state(a, pg_temp.t(10));
  perform pg_temp.eq('S8 cancel booked: still active', r->>'state', 'active');
  perform pg_temp.eqt('S8 cancel date', r->>'cancel_at', e);
  perform pg_temp.eq('S8 no next charge', r->>'next_charge_at', null);
  perform pg_temp.eq('S8 may delete: a booked cancel is enough (31 Oct, SOLAR-683)', r->>'may_delete', 'true');
  r := billing.account_state(a, e);
  perform pg_temp.eq('S8 cancel date reached: ended (no job ran)', r->>'state', 'ended');
  perform pg_temp.eqt('S8 ended on the cancel date', r->>'access_ended_at', e);
  perform pg_temp.eqt('S8 history kept 30 days', pg_temp.pp(a, e, pg_temp.pid(990000801), 'delete_at'), e + interval '30 days');
  perform pg_temp.eq('S8 may delete', r->>'may_delete', 'true');
end $$;

-- ---------------------------------------------------------------------------
-- S9 upgrade and downgrade; must_choose after a shrink
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s9'); s uuid; r jsonb;
begin
  perform pg_temp.link(a, 's9', '{990000901,990000902,990000903,990000904}', pg_temp.t(0));
  s := pg_temp.pay(a, 'home', 'month', pg_temp.t(0), 'launch');
  perform pg_temp.eq('S9 launch price', pg_temp.st(a, pg_temp.t(0), 'amount_minor'), '4900');
  perform pg_temp.choose(a, pg_temp.pids('{990000901,990000902}'), pg_temp.t(0));
  perform pg_temp.fails('S9 Home: third plant refused',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990000901,990000902,990000903}''), %L)', a, pg_temp.t(1)), '2 places');
  update billing.subscriptions set plan = 'family', amount_minor = 9900 where id = s;   -- upgrade (phase 3 command)
  r := pg_temp.choose(a, pg_temp.pids('{990000901,990000902,990000903,990000904}'), pg_temp.t(2));
  perform pg_temp.eq('S9 Family: 5 places', r->>'places', '5');
  perform pg_temp.eq('S9 Family: 4 chosen', r->>'chosen', '4');
  update billing.subscriptions set plan = 'home', amount_minor = 4900 where id = s;     -- downgrade applied
  r := billing.account_state(a, pg_temp.t(3));
  perform pg_temp.eq('S9 over places: must choose', r->>'must_choose', 'true');
  perform pg_temp.eq('S9 must choose: nothing read', pg_temp.ps(pg_temp.pid(990000901), pg_temp.t(3), 'read_now'), 'false');
  perform pg_temp.eq('S9 must choose: history kept', pg_temp.ps(pg_temp.pid(990000901), pg_temp.t(3), 'protected'), 'true');
  perform pg_temp.eq('S9 must choose: may choose', r->>'may_choose', 'true');
  r := pg_temp.choose(a, pg_temp.pids('{990000901,990000902}'), pg_temp.t(3));
  perform pg_temp.eq('S9 picked: must choose cleared', r->>'must_choose', 'false');
  perform pg_temp.eq('S9 picked: read again', pg_temp.pp(a, pg_temp.t(3), pg_temp.pid(990000901), 'read_now'), 'true');
  perform pg_temp.eqt('S9 dropped plant: no other holder, deleted now', (pg_temp.purged(pg_temp.pid(990000904))::text), pg_temp.t(3));
end $$;

-- ---------------------------------------------------------------------------
-- S10 a plant whose week was used elsewhere
-- ---------------------------------------------------------------------------
do $$
declare a1 uuid := pg_temp.acct('s10a'); a2 uuid := pg_temp.acct('s10b'); l uuid; r jsonb;
begin
  perform pg_temp.link(a1, 's10a', '{990001001,990001003}', pg_temp.t(0));
  perform pg_temp.choose(a1, pg_temp.pids('{990001001}'), pg_temp.t(0));
  l := pg_temp.link(a2, 's10b', '{990001001}', pg_temp.t(1));
  perform pg_temp.eq('S10 only used plants: pay screen', pg_temp.st(a2, pg_temp.t(1), 'state'), 'ended');
  perform pg_temp.eq('S10 marked used elsewhere', pg_temp.pp(a2, pg_temp.t(1), pg_temp.pid(990001001), 'trial_used_elsewhere'), 'true');
  perform pg_temp.fails('S10 used plant cannot start a week',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990001001}''), %L)', a2, pg_temp.t(1)), 'cannot be chosen');
  r := plants.remove_login(a2, l, pg_temp.t(1));
  perform pg_temp.eq('S10 no login, no week: none (not stuck)', r->>'state', 'none');
  perform pg_temp.link(a2, 's10c', '{990001001,990001002}', pg_temp.t(1));
  perform pg_temp.eq('S10 an unused plant: none', pg_temp.st(a2, pg_temp.t(1), 'state'), 'none');
  -- SOLAR-820: what may start and the places a pick fills are the server's
  r := billing.screen_state(a2, pg_temp.t(1));
  perform pg_temp.eq('S10 screen: the used plant may not start', (select x->>'may_start' || ' ' || (x->>'week_used_elsewhere') from jsonb_array_elements(r->'plants') x
    where (x->>'plant')::bigint = pg_temp.pid(990001001)), 'false true');
  perform pg_temp.eq('S10 screen: the unused plant may start', (select x->>'may_start' || ' ' || (x->>'week_used_elsewhere') from jsonb_array_elements(r->'plants') x
    where (x->>'plant')::bigint = pg_temp.pid(990001002)), 'true false');
  perform pg_temp.eq('S10 screen: the free week''s places', r->>'choose_places', r->>'trial_places');
  perform pg_temp.fails('S10 used plant refused in the week',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990001001,990001002}''), %L)', a2, pg_temp.t(1)), 'already had its free week');
  r := pg_temp.choose(a2, pg_temp.pids('{990001002}'), pg_temp.t(1));
  perform pg_temp.eq('S10 unused plant starts the week', r->>'state', 'trialing');
  r := pg_temp.choose(a1, pg_temp.pids('{990001003}'), pg_temp.t(2));
  r := pg_temp.choose(a1, pg_temp.pids('{990001001}'), pg_temp.t(3));
  perform pg_temp.eq('S10 switching back to its own week''s plant works', r->>'chosen', '1');
end $$;

-- ---------------------------------------------------------------------------
-- S11 more than 5 plants in the week
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s11'); r jsonb;
begin
  perform pg_temp.link(a, 's11', '{990001101,990001102,990001103,990001104,990001105,990001106,990001107}', pg_temp.t(0));
  perform pg_temp.eq('S11 7 linked', pg_temp.st(a, pg_temp.t(0), 'linked'), '7');
  perform pg_temp.eq('S11 no plan fits 7', pg_temp.st(a, pg_temp.t(0), 'fit_all_plan'), null);
  perform pg_temp.fails('S11 6 refused',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990001101,990001102,990001103,990001104,990001105,990001106}''), %L)', a, pg_temp.t(0)), 'up to 5');
  perform pg_temp.eq('S11 refusal starts nothing', pg_temp.st(a, pg_temp.t(0), 'state'), 'none');
  r := pg_temp.choose(a, pg_temp.pids('{990001101,990001102,990001103,990001104,990001105}'), pg_temp.t(0));
  perform pg_temp.eq('S11 5 chosen', r->>'chosen', '5');
  perform pg_temp.eq('S11 sixth locked', pg_temp.pp(a, pg_temp.t(0), pg_temp.pid(990001106), 'locked'), 'true');
  perform pg_temp.ok('S11 unchosen plants keep their week', (pg_temp.trial_at(pg_temp.pid(990001106)) is null));
end $$;

-- ---------------------------------------------------------------------------
-- S12 must_choose after a grant ends; grant-only account
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s12'); b uuid := pg_temp.acct('s12b'); r jsonb;
begin
  perform pg_temp.link(a, 's12', '{990001201,990001202,990001203}', pg_temp.t(0));
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(0));
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (a, 1, 'support', pg_temp.t(0), pg_temp.t(10));
  r := pg_temp.choose(a, pg_temp.pids('{990001201,990001202,990001203}'), pg_temp.t(1));
  perform pg_temp.eq('S12 plan + grant places', r->>'places', '3');
  r := billing.account_state(a, pg_temp.t(10));
  perform pg_temp.eq('S12 grant ended: places 2', r->>'places', '2');
  perform pg_temp.eq('S12 grant ended: must choose', r->>'must_choose', 'true');
  perform pg_temp.eq('S12 must choose: not read', pg_temp.pp(a, pg_temp.t(10), pg_temp.pid(990001201), 'read_now'), 'false');
  perform pg_temp.eq('S12 must choose: kept', pg_temp.pp(a, pg_temp.t(10), pg_temp.pid(990001201), 'delete_at'), null);
  insert into billing.grants (account, places, reason, starts_at) values (b, 2, 'comped', pg_temp.t(0));
  r := billing.account_state(b, pg_temp.t(5));
  perform pg_temp.eq('S12 grant only: active', r->>'state', 'active');
  perform pg_temp.eq('S12 grant only: places', r->>'places', '2');
  perform pg_temp.eq('S12 grant only: no charge', r->>'next_charge_at', null);
  -- a seat on an account with no known end date: no delete date, never "now"
  perform pg_temp.pid(990001209);
  insert into billing.seats (account, plant, chosen_at) values (pg_temp.acct('s12c'), pg_temp.pid(990001209), pg_temp.t(0));
  perform pg_temp.eq('S12 open seat, no end date: delete_at null', pg_temp.ps(pg_temp.pid(990001209), pg_temp.t(1), 'delete_at'), null);
end $$;

-- ---------------------------------------------------------------------------
-- S13 database rules: offer on restart, one live plan, version
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s13'); b uuid; s uuid; v bigint;
begin
  s := pg_temp.pay(a, 'home', 'month', pg_temp.t(0), 'launch');
  perform pg_temp.fails('S13 one live plan per account',
    format('select pg_temp.pay(%L, ''family'', ''month'', %L)', a, pg_temp.t(1)), 'subscriptions_one_live');
  update billing.subscriptions set status = 'ended', ended_at = pg_temp.t(5) where id = s;
  perform pg_temp.fails('S13 launch price refused on a restart',
    format('select pg_temp.pay(%L, ''home'', ''month'', %L, ''launch'')', a, pg_temp.t(6)), 'first-time');
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(6));
  perform pg_temp.eq('S13 restart pays list price', pg_temp.st(a, pg_temp.t(6), 'amount_minor'), '9900');
  v := (select version from billing.accounts where id = a);
  perform pg_temp.link(a, 's13', '{990001301}', pg_temp.t(6));
  perform pg_temp.ok('S13 a link leaves the version: nothing bought changes (SOLAR-776)', (select version = v from billing.accounts where id = a));
  perform pg_temp.choose(a, pg_temp.pids('{990001301}'), pg_temp.t(6));
  perform pg_temp.ok('S13 a command bumps the version', (select version > v from billing.accounts where id = a));
  perform pg_temp.ok('S13 a command is logged', exists (select 1 from billing.account_events where account = a and kind = 'link_login'));
  perform pg_temp.fails('S13 a plant not on the account cannot be chosen',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990000101}''), %L)', a, pg_temp.t(6)), 'not on this account');
  perform pg_temp.choose(a, pg_temp.pids('{990001301}'), pg_temp.t(6));
  perform pg_temp.ok('S13 a seat on a paid plan uses the plant''s week',
    (select trial_used_at = pg_temp.t(6) and trial_used_by = a from billing.plant_facts where plant = pg_temp.pid(990001301)));
  b := pg_temp.acct('s13b');
  perform pg_temp.link(b, 's13b', '{990001301}', pg_temp.t(7));
  perform pg_temp.eq('S13 a paid-for plant gives no free week', pg_temp.st(b, pg_temp.t(7), 'state'), 'ended');
  -- link_login bumps the version of plants whose route changed
  v := (select version from plants.plants where id = pg_temp.pid(990001301));
  perform pg_temp.link_login(a, 'sunsynk', 's13', null, '[{"id":990001302}]', pg_temp.t(8));
  perform pg_temp.ok('S13 a plant gone from the login: version bumped', (select version = v + 1 from plants.plants where id = pg_temp.pid(990001301)));
  perform pg_temp.link_login(a, 'sunsynk', 's13', null, '[{"id":990001302}]', pg_temp.t(9));
  perform pg_temp.ok('S13 nothing changed: no bump', (select version = v + 1 from plants.plants where id = pg_temp.pid(990001301)));
  perform pg_temp.link_login(a, 'sunsynk', 's13', null, '[{"id":990001301},{"id":990001302}]', pg_temp.t(10));
  perform pg_temp.ok('S13 a plant back on the login: version bumped', (select version = v + 2 from plants.plants where id = pg_temp.pid(990001301)));
end $$;

-- ---------------------------------------------------------------------------
-- End of phase 1: its made-up accounts go (rolled back to the savepoint before L1), so phase 2
-- starts with empty billing tables; its results are kept.
-- ---------------------------------------------------------------------------
select coalesce(json_agg(r order by n), '[]') as phase1 from t_results r \gset
rollback to savepoint phase1;
delete from t_results;
insert into t_results (label, pass, detail)
select label, pass, detail from json_populate_recordset(null::t_results, :'phase1') order by n;

-- ---------------------------------------------------------------------------
-- S15 payments from before the switch-over, kept only as references (billing.old_references):
--     a Paystack answer on a paid one refunds nothing; a dispute on one brings its bill and try
--     back, so an open dispute blocks the delete and a lost one is owed. Rolled back.
-- ---------------------------------------------------------------------------
do $$
declare a uuid; r jsonb; res jsonb := '[]'; x jsonb;
begin
  begin
    a := pg_temp.acct('s15');
    insert into billing.old_references (reference, account, status, settled_at, kind, plan, interval, amount_minor) values
      ('psh_s15paid', a, 'paid', now() - interval '30 days', 'renewal', 'home', 'month', 9900),
      ('psh_s15old', a, 'paid', now() - interval '200 days', 'renewal', 'home', 'month', 9900);
    r := billing.apply_payment('psh_s15paid', jsonb_build_object('status', 'success', 'reference', 'psh_s15paid',
           'amount', 9900, 'currency', 'ZAR', 'gateway_response', 'Approved'), now());
    res := res || jsonb_build_object('l', 'S15 an old paid charge answered again: nothing refunded', 'p', r->>'action' = 'again', 'd', r::text);
    res := res || jsonb_build_object('l', 'S15 no refund for an old reference',
      'p', not exists (select 1 from billing.refunds where reference like 'psh_s15%'));
    r := billing.record_dispute('psh_s15old', 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, now(), 'D_s15');
    res := res || jsonb_build_object('l', 'S15 an old paid reference disputed: its bill and try come back',
      'p', r->>'action' = 'recorded' and exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
             where pa.reference = 'psh_s15old' and pa.dispute_open and i.account = a and i.status = 'paid' and i.amount_minor = 9900),
      'd', r::text);
    begin
      perform billing.delete_account(a, now());
      res := res || jsonb_build_object('l', 'S15 ... the open dispute blocks the delete', 'p', false, 'd', 'deleted');
    exception when others then
      res := res || jsonb_build_object('l', 'S15 ... the open dispute blocks the delete', 'p', sqlerrm like '%dispute is open%', 'd', sqlerrm);
    end;
    r := billing.record_dispute('psh_s15old', 'charge.dispute.resolve', 'resolved', true, 9900, now(), 'D_s15');
    res := res || jsonb_build_object('l', 'S15 ... lost: the amount is owed',
      'p', r->>'action' = 'owed' and (select sum(i.amount_minor) = 9900 from billing.invoices i
             where i.account = a and i.kind = 'owed' and i.status = 'open'), 'd', r::text);
    raise exception 's15 undo';
  exception when others then
    if sqlerrm <> 's15 undo' then res := res || jsonb_build_object('l', 'S15 runs', 'p', false, 'd', sqlerrm); end if;
  end;
  for x in select * from jsonb_array_elements(res) loop
    perform pg_temp.ok(x->>'l', (x->>'p')::boolean, x->>'d');
  end loop;
end $$;


-- ===========================================================================
-- Phase 2: money paths, through the real commands. No network: Paystack's answers
-- are made here (pg_temp.tx_ok and pg_temp.answer) and handed to apply_payment.
-- Phase 1's rows are rolled back before it, so the billing tables start empty.
-- ===========================================================================
create function pg_temp.tx_ok(p_ref text, p_card text default null, p_amount bigint default null,
                              p_currency text default 'ZAR') returns jsonb language sql as $$
  -- Provider references are private to one account. Explicit values still exercise collisions.
  with fixture as (
    select coalesce(p_card, 'AUTH_' || (select i.account::text || '_main' from billing.payment_attempts pa
      join billing.invoices i on i.id=pa.invoice where pa.reference=p_ref)) as card
  )
  select jsonb_build_object('status', 'success', 'reference', p_ref, 'currency', p_currency, 'gateway_response', 'Approved',
    'amount', coalesce(p_amount, (select amount_minor from billing.payment_attempts where reference = p_ref)),
    'authorization', jsonb_build_object('authorization_code', card, 'reusable', true, 'last4', right(card, 4),
                                        'exp_month', '12', 'exp_year', (pg_temp.y() + 4)::text, 'card_type', 'visa', 'signature', 'SIG_' || card),
    'customer', jsonb_build_object('email', 'owner@state.test', 'customer_code', 'CUS_' || card))
  from fixture
$$;
create function pg_temp.answer(p_ref text, p_how text, p_at timestamptz, p_card text default null) returns jsonb language sql as $$
  select billing.apply_payment(p_ref, case p_how
    when 'ok' then pg_temp.tx_ok(p_ref, p_card)
    when 'fail' then jsonb_build_object('status', 'failed', 'reference', p_ref, 'gateway_response', 'Insufficient Funds')
    when 'hard' then jsonb_build_object('status', 'failed', 'reference', p_ref, 'gateway_response', 'Stolen card')
    when 'abandoned' then jsonb_build_object('status', 'abandoned', 'reference', p_ref)
    when 'pending' then jsonb_build_object('status', 'paused', 'reference', p_ref, 'authorization_url', 'https://checkout.test/' || p_ref)
    when 'unknown' then jsonb_build_object('status', 'unknown', 'message', 'timeout')
    when 'not_found' then jsonb_build_object('status', 'not_found') end, p_at)
$$;
-- start_checkout + a card page try + Paystack's success
create function pg_temp.buy(p_acc uuid, p_plan text, p_interval text, p_plants bigint[], p_at timestamptz,
                            p_card text default null, p_extras int default 0) returns jsonb language plpgsql as $$
declare inv uuid; ref text;
begin
  inv := (billing.start_checkout(p_acc, p_plan, p_interval, p_extras, p_plants, p_at)->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', p_at)->>'reference';
  return pg_temp.answer(ref, 'ok', p_at, p_card);
end $$;
-- the daily job at p_at; answers this account's charge with p_how (null: left unanswered). Returns its reference.
create function pg_temp.job(p_acc uuid, p_at timestamptz, p_how text default null) returns text language plpgsql as $$
declare r jsonb; c jsonb; mine text;
begin
  r := billing.run(p_at);
  for c in select * from jsonb_array_elements(r->'charges') loop
    if (select account from billing.invoices where id = (c->>'invoice')::uuid) = p_acc then
      mine := c->>'reference';
      if p_how is not null then perform pg_temp.answer(mine, p_how, p_at); end if;
    end if;
  end loop;
  return mine;
end $$;
create function pg_temp.tries(p_acc uuid) returns int language sql as $$
  select count(*)::int from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
   where i.account = p_acc and pa.status <> 'void'
$$;

-- ---------------------------------------------------------------------------
-- P1 first purchase on the card page; replays; webhook dedupe
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p1'); r jsonb; inv uuid; ref text; e jsonb; s billing.subscriptions;
begin
  perform pg_temp.link(a, 'p1', '{990010101,990010102,990010103}', pg_temp.t(0));
  perform pg_temp.fails('P1 checkout needs the plant choice',
    format('select billing.start_checkout(%L, ''home'', ''month'', 0, null, %L)', a, pg_temp.t(0)), 'choose the plants');
  perform pg_temp.fails('P1 checkout: Home holds 2',
    format('select billing.start_checkout(%L, ''home'', ''month'', 0, pg_temp.pids(''{990010101,990010102,990010103}''), %L)', a, pg_temp.t(0)), '2 places');
  r := billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010101,990010102}'), pg_temp.t(0));
  inv := (r->>'invoice')::uuid;
  perform pg_temp.eq('P1 first-time member: launch price', r->>'amount_minor', '4900');
  perform pg_temp.eq('P1 no saved card yet', r->>'saved_card', 'false');
  perform pg_temp.ok('P1 version and choice bound to the bill',
    (select expected_version = (select version from billing.accounts where id = a) and plants = pg_temp.pids('{990010101,990010102}')
       from billing.invoices where id = inv));
  perform pg_temp.eq('P1 checkout changes nothing yet', pg_temp.st(a, pg_temp.t(0), 'state'), 'none');
  perform pg_temp.fails('P1 saved card: none to charge',
    format('select billing.begin_attempt(%L, ''saved_card'', %L)', inv, pg_temp.t(0)), 'no saved card');
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.ok('P1 reference written before the charge', exists (select 1 from billing.payment_attempts
    where reference = ref and status = 'pending' and claimed_until = pg_temp.t(0) + interval '1 hour' and ref like 'psh\_%'));
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '2 minutes');
  perform pg_temp.eq('P1 paid: applied', r->>'action', 'applied');
  r := billing.account_state(a, pg_temp.t(1));
  perform pg_temp.eq('P1 active', r->>'state', 'active');
  perform pg_temp.eq('P1 Home', r->>'plan', 'home');
  perform pg_temp.eq('P1 chosen from the bill', r->>'chosen', '2');
  perform pg_temp.eq('P1 card saved', r->'card'->>'last4', 'main');
  perform pg_temp.eq('P1 next amount', r->>'next_amount_minor', '4900');
  s := pg_temp.sub(a);
  perform pg_temp.ok('P1 billing day and period from the payment',
    s.billing_day = 1 and s.period_start = pg_temp.t(0) + interval '2 minutes' and s.period_end = pg_temp.t(31) + interval '2 minutes' and s.offer = 'launch');
  perform pg_temp.ok('P1 bill paid, period frozen', exists (select 1 from billing.invoices where id = inv and status = 'paid'
    and subscription = s.id and period_end = s.period_end));
  perform pg_temp.ok('P1 seated plants used their week', (select count(*) = 2 from billing.plant_facts where plant in (pg_temp.pid(990010101), pg_temp.pid(990010102)) and trial_used_by = a));
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '3 minutes');
  perform pg_temp.eq('P1 the same answer again: nothing new', r->>'action', 'again');
  perform pg_temp.ok('P1 one plan', (select count(*) = 1 from billing.subscriptions where account = a));
  perform pg_temp.fails('P1 second checkout refused while a plan runs',
    format('select billing.start_checkout(%L, ''family'', ''month'', 0, ''{}'', %L)', a, pg_temp.t(1)), 'already running');
  -- webhook dedupe: (provider, type, entity, status)
  e := billing.event_begin('paystack', 'charge.success', ref, 'success', '{}', pg_temp.t(0));
  perform pg_temp.eq('P1 first webhook: process', e->>'process', 'true');
  e := billing.event_begin('paystack', 'charge.success', ref, 'success', '{}', pg_temp.t(0));
  perform pg_temp.eq('P1 crashed before done: process again', e->>'process', 'true');
  perform billing.event_done((e->>'id')::bigint, null, pg_temp.t(0));
  e := billing.event_begin('paystack', 'charge.success', ref, 'success', '{}', pg_temp.t(0));
  perform pg_temp.eq('P1 processed: duplicate stops', e->>'process', 'false');
  e := billing.event_begin('paystack', 'refund.processed', ref, 'processed', '{}', pg_temp.t(0));
  perform pg_temp.eq('P1 another status of the same entity: process', e->>'process', 'true');
end $$;

-- ---------------------------------------------------------------------------
-- P2 one open purchase bill per account; closing the card page and trying again
--    lands on the same page; a new checkout replaces an open page (no wait);
--    a late success on a replaced bill; the same bill paid twice
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p2'); b uuid := pg_temp.acct('p2b'); c uuid := pg_temp.acct('p2c');
        i1 uuid; i2 uuid; i3 uuid; r1 text; r1b text; r2 text; r jsonb;
begin
  perform pg_temp.link(a, 'p2', '{990010201,990010202}', pg_temp.t(0));
  i1 := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010201}'), pg_temp.t(0))->>'invoice')::uuid;
  r1 := billing.begin_attempt(i1, 'card_page', pg_temp.t(0))->>'reference';
  perform billing.attempt_page(r1, 'https://checkout.paystack.com/p2a');
  perform pg_temp.eq('P2 the same checkout again: the same bill',
    billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010201}'), pg_temp.t(0))->>'invoice', i1::text);
  r := billing.begin_attempt(i1, 'card_page', pg_temp.t(0) + interval '5 minutes');
  perform pg_temp.eq('P2 page closed, tried again: the same page', r->>'url', 'https://checkout.paystack.com/p2a');
  perform pg_temp.eq('P2 ... and the same try', r->>'reference', r1);
  perform pg_temp.ok('P2 a page link is only stored as https', billing.attempt_page(r1, 'javascript:x') is null);
  -- the page lease runs out: verified first; Paystack says abandoned: void, then a new page
  perform pg_temp.ok('P2 lease over: verify first', billing.begin_attempt(i1, 'card_page', pg_temp.t(0) + interval '61 minutes') ? 'verify');
  r := pg_temp.answer(r1, 'abandoned', pg_temp.t(0) + interval '62 minutes');
  perform pg_temp.eq('P2 abandoned page: void', r->>'action', 'void');
  r1b := billing.begin_attempt(i1, 'card_page', pg_temp.t(0) + interval '62 minutes')->>'reference';
  perform pg_temp.ok('P2 abandoned: a new page', r1b is not null and r1b <> r1);
  -- another checkout while that page is open: no wait; the open page is replaced, never
  -- handed back, but stays pending until Paystack says it cannot pay (final fix 1)
  i2 := (billing.start_checkout(a, 'family', 'month', 0, pg_temp.pids('{990010201,990010202}'), pg_temp.t(0) + interval '63 minutes')->>'invoice')::uuid;
  perform pg_temp.ok('P2 a new checkout replaces the open bill', i2 <> i1 and (select status = 'void' from billing.invoices where id = i1));
  perform pg_temp.ok('P2 its open page replaced, still pending', (select status = 'pending' and replaced_at is not null
    from billing.payment_attempts where reference = r1b));
  r2 := billing.begin_attempt(i2, 'card_page', pg_temp.t(0) + interval '63 minutes')->>'reference';
  r := pg_temp.answer(r2, 'ok', pg_temp.t(0) + interval '64 minutes');
  perform pg_temp.eq('P2 paid: applied', r->>'action', 'applied');
  r := pg_temp.answer(r1b, 'ok', pg_temp.t(0) + interval '65 minutes');
  perform pg_temp.eq('P2 late success on the replaced bill: refunded', r->>'action', 'refund');
  perform pg_temp.eq('P2 replaced bill: stale', r->>'reason', 'stale');
  -- the offer gone: a new bill at list price, not the old launch-price one
  perform pg_temp.link(c, 'p2c', '{990010211}', pg_temp.t(0));
  i3 := (billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990010211}'), pg_temp.t(0))->>'invoice')::uuid;
  update billing.offers set valid_until = pg_temp.t(0) - interval '1 day' where code = 'launch';
  perform pg_temp.ok('P2 offer gone: not the old launch-price bill',
    (billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990010211}'), pg_temp.t(0))->>'invoice')::uuid <> i3);
  update billing.offers set valid_until = null where code = 'launch';
  perform pg_temp.eq('P2 the paid choice stands', pg_temp.st(a, pg_temp.t(1), 'plan'), 'family');
  perform pg_temp.ok('P2 one plan', (select count(*) = 1 from billing.subscriptions where account = a));
  perform pg_temp.ok('P2 refund owed against the try', exists (select 1 from billing.refunds r join billing.payment_attempts pa on pa.id = r.attempt
    where pa.reference = r1b and r.reason = 'stale' and r.status = 'due'));
  -- the same bill paid twice (a try let go, then paid late): the second is a duplicate
  perform pg_temp.link(b, 'p2b', '{990010203}', pg_temp.t(0));
  i1 := (billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990010203}'), pg_temp.t(0))->>'invoice')::uuid;
  r1 := billing.begin_attempt(i1, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.answer(r1, 'abandoned', pg_temp.t(0));
  r2 := billing.begin_attempt(i1, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.answer(r2, 'ok', pg_temp.t(0));
  r := pg_temp.answer(r1, 'ok', pg_temp.t(0));
  perform pg_temp.eq('P2 same bill paid twice: duplicate refunded', r->>'reason', 'duplicate');
  perform pg_temp.ok('P2 at most one success per bill', (select count(*) = 1 from billing.payment_attempts where invoice = i1 and status = 'success'));
end $$;

do $$
declare a uuid := pg_temp.acct('p3'); inv uuid; ref text; r jsonb; su uuid := gen_random_uuid();
begin
  perform pg_temp.link(a, 'p3', '{990010301}', pg_temp.t(0));
  -- plants.claim needs the share login (pg_temp.share_login comes later in the file)
  if not exists (select 1 from plants.logins where kind = 'share') then
    insert into auth.users (id, email, created_at) values (su, 'p3share@state.test', now());
    insert into plants.logins (user_id, brand, username, status, kind) values (su, 'sunsynk', 'p3share', 'ok', 'share');
  end if;
  perform plants.claim(a, 'sunsynk', '990010303', 'P3 shared', pg_temp.t(0));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010301}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform plants.unclaim(a, pg_temp.pids('{990010303}'), pg_temp.t(0) + interval '5 minutes');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '10 minutes');
  perform pg_temp.eq('P3 account changed after checkout: stale, refunded', r->>'reason', 'stale');
  perform pg_temp.eq('P3 nothing applied', pg_temp.st(a, pg_temp.t(1), 'state'), 'none');
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010301}'), pg_temp.t(1))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(1))->>'reference';
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref, 'AUTH_main', 100), pg_temp.t(1));
  perform pg_temp.eq('P3 wrong amount: refunded', r->>'reason', 'wrong_amount');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref, 'AUTH_main', null, 'NGN'), pg_temp.t(1));
  perform pg_temp.eq('P3 refunded try: a later answer changes nothing', r->>'action', 'again');
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010301}'), pg_temp.t(1))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(1))->>'reference';
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref, 'AUTH_main', null, 'NGN'), pg_temp.t(1));
  perform pg_temp.eq('P3 wrong currency: refunded', r->>'reason', 'wrong_amount');
  r := billing.apply_payment('psh_nobody', jsonb_build_object('status', 'success', 'reference', 'psh_nobody', 'amount', 4900, 'currency', 'ZAR'), pg_temp.t(1));
  perform pg_temp.eq('P3 our reference, no try held: refunded', r->>'reason', 'unknown_account');
  r := billing.apply_payment('other_ref', jsonb_build_object('status', 'success', 'reference', 'other_ref'), pg_temp.t(1));
  perform pg_temp.eq('P3 not our reference: ignored', r->>'action', 'ignored');
  -- an abandoned card page is not a decline and changes nothing
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(1))->>'reference';
  r := pg_temp.answer(ref, 'abandoned', pg_temp.t(1));
  perform pg_temp.eq('P3 abandoned page: void, not a decline', r->>'action', 'void');
end $$;

-- P3b an inverter linked or a plant claimed while paying changes nothing bought (SOLAR-776):
--     the payment stands, once, with the plants on the bill
do $$
declare a uuid := pg_temp.acct('p3b'); c uuid := pg_temp.acct('p3c'); inv uuid; ref text; r jsonb;
begin
  perform pg_temp.link(a, 'p3b', '{990010311}', pg_temp.t(0));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010311}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.link_login(a, 'sunsynk', 'p3b', null, '[{"id":990010311},{"id":990010312}]', pg_temp.t(0) + interval '5 minutes');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '10 minutes');
  perform pg_temp.eq('P3b a plant linked while paying: applied', r->>'action', 'applied');
  perform pg_temp.eq('P3b ... the plan runs', pg_temp.st(a, pg_temp.t(1), 'state'), 'active');
  perform pg_temp.ok('P3b ... nothing sent back', not exists (select 1 from billing.refunds where account = a));
  perform pg_temp.ok('P3b ... one success', (select count(*) = 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                                              where i.account = a and pa.status = 'success'));
  perform pg_temp.eq('P3b ... the bill''s plant chosen', pg_temp.st(a, pg_temp.t(1), 'chosen'), '1');

  perform pg_temp.link(c, 'p3c', '{990010321}', pg_temp.t(0));
  inv := (billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990010321}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform plants.claim(c, 'sunsynk', '990010322', 'P3c shared', pg_temp.t(0) + interval '5 minutes');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '10 minutes');
  perform pg_temp.eq('P3b a shared plant claimed while paying: applied', r->>'action', 'applied');
  perform pg_temp.eq('P3b ... the plan runs', pg_temp.st(c, pg_temp.t(1), 'state'), 'active');
  perform pg_temp.ok('P3b ... nothing sent back', not exists (select 1 from billing.refunds where account = c));

  -- a relink that takes the bill's plant away does change what was bought: sent back (review, Astra)
  c := pg_temp.acct('p3d');
  perform pg_temp.link(c, 'p3d', '{990010331}', pg_temp.t(0));
  inv := (billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990010331}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.link_login(c, 'sunsynk', 'p3d', null, '[{"id":990010332}]', pg_temp.t(0) + interval '5 minutes');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '10 minutes');
  perform pg_temp.eq('P3b a relink dropped the bill''s plant: sent back', r->>'reason', 'stale');
  perform pg_temp.eq('P3b ... no plan', pg_temp.st(c, pg_temp.t(1), 'state'), 'none');
exception when others then perform pg_temp.ok('P3b runs', false, sqlerrm);
end $$;

-- ---------------------------------------------------------------------------
-- P4 renewal paid; the webhook and the job's charge reply on the same bill
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p4'); ref text; ref2 text; r jsonb; s billing.subscriptions; pe timestamptz; inv uuid;
begin
  perform pg_temp.link(a, 'p4', '{990010401}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010401}'), pg_temp.t(0));
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.eq('P4 before the date: nothing to charge', pg_temp.job(a, pe - interval '1 hour'), null);
  ref := pg_temp.job(a, pe + interval '1 hour');
  perform pg_temp.ok('P4 the job wrote the try first', exists (select 1 from billing.payment_attempts
    where reference = ref and status = 'created' and channel = 'saved_card' and claimed_until = pe + interval '70 minutes'));
  inv := (select invoice from billing.payment_attempts where reference = ref);
  perform pg_temp.ok('P4 renewal bill frozen', exists (select 1 from billing.invoices where id = inv and kind = 'renewal'
    and amount_minor = 4900 and period_start = pe and period_end = pe + interval '1 month'));
  perform pg_temp.eq('P4 Pay while the job charges: busy', billing.begin_attempt(inv, 'saved_card', pe + interval '62 minutes')->>'busy', 'true');
  r := pg_temp.answer(ref, 'ok', pe + interval '61 minutes');          -- the webhook first
  perform pg_temp.eq('P4 webhook applies', r->>'action', 'applied');
  r := pg_temp.answer(ref, 'ok', pe + interval '62 minutes');          -- then the charge reply
  perform pg_temp.eq('P4 charge reply: again', r->>'action', 'again');
  s := pg_temp.sub(a);
  perform pg_temp.ok('P4 one period on, once', s.period_start = pe and s.period_end = pe + interval '1 month' and s.status = 'active');
  perform pg_temp.eq('P4 run again: nothing due', pg_temp.job(a, pe + interval '2 hours'), null);
  perform pg_temp.ok('P4 one bill for the period', (select count(*) = 1 from billing.invoices where subscription = s.id and kind = 'renewal'));
  -- a stale renewal try that pays after another try already paid the bill
  perform pg_temp.fails('P4 one renewal bill per period (database)',
    format('insert into billing.invoices (account, subscription, kind, plan, amount_minor, currency, period_key, created_at) select account, subscription, kind, plan, amount_minor, currency, period_key, created_at from billing.invoices where id = %L', inv),
    'invoices_one_per_period');
end $$;

-- ---------------------------------------------------------------------------
-- P5 failed card: retries on days 3, 7, 14 from the market row; ends day 15
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p5'); pe timestamptz; r jsonb; ref text;
begin
  perform pg_temp.link(a, 'p5', '{990010501}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010501}'), pg_temp.t(0));
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.ok('P5 day 0 charged', pg_temp.job(a, pe, 'fail') is not null);
  r := billing.account_state(a, pe + interval '1 hour');
  perform pg_temp.eq('P5 failed try: past_due', r->>'state', 'past_due');
  perform pg_temp.eqt('P5 past_due since the first try', r->>'past_due_since', pe);
  perform pg_temp.eqt('P5 next retry day 3', r->>'next_retry_at', pe + interval '3 days');
  perform pg_temp.eq('P5 amount due shown', r->>'amount_due_minor', '4900');
  perform pg_temp.eq('P5 reading goes on', pg_temp.pp(a, pe + interval '1 hour', pg_temp.pid(990010501), 'read_now'), 'true');
  perform pg_temp.eq('P5 day 1: no try', pg_temp.job(a, pe + interval '1 day', 'fail'), null);
  perform pg_temp.ok('P5 day 3: retry', pg_temp.job(a, pe + interval '3 days', 'fail') is not null);
  perform pg_temp.eq('P5 day 3 again: no second try', pg_temp.job(a, pe + interval '3 days 2 hours', 'fail'), null);
  perform pg_temp.ok('P5 day 7: retry', pg_temp.job(a, pe + interval '7 days', 'fail') is not null);
  ref := pg_temp.job(a, pe + interval '14 days');
  perform pg_temp.ok('P5 day 14: retry', ref is not null);
  perform pg_temp.answer(ref, 'fail', pe + interval '14 days');
  perform pg_temp.eq('P5 day-14 try failed, a success after the cutoff, job not run yet: refunded',
    billing.apply_payment(ref, pg_temp.tx_ok(ref), pg_temp.cut(pe) + interval '1 hour')->>'reason', 'stale');
  perform pg_temp.eq('P5 four tries', (select count(*) from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
    where i.account = a and i.kind = 'renewal')::text, '4');
  perform pg_temp.job(a, pe + interval '15 days');
  perform pg_temp.ok('P5 day 15, its hour: the job leaves it (0248)', (select status = 'past_due' from billing.subscriptions where account = a));
  perform pg_temp.job(a, pg_temp.cut(pe) + interval '6 hours');
  r := billing.account_state(a, pg_temp.cut(pe) + interval '6 hours');
  perform pg_temp.eq('P5 day 16: ended', r->>'state', 'ended');
  perform pg_temp.ok('P5 the job ended it at the end of day 15', (select status = 'ended' and ended_at = pg_temp.cut(pe) from billing.subscriptions where account = a));
  perform pg_temp.ok('P5 open bill voided', not exists (select 1 from billing.invoices where account = a and status = 'open'));
  perform pg_temp.eq('P5 not read', pg_temp.pp(a, pg_temp.cut(pe), pg_temp.pid(990010501), 'read_now'), 'false');
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
           where i.account = a and i.kind = 'renewal' and pa.status = 'failed' order by pa.created_at desc limit 1);
  perform pg_temp.eq('P5 a late success on the void bill: refunded', billing.apply_payment(ref, pg_temp.tx_ok(ref), pe + interval '16 days')->>'reason', 'stale');
  perform pg_temp.fails('P5 restart: launch price refused (database)',
    format('insert into billing.subscriptions (account, plan, currency, interval, amount_minor, offer, status, started_at, billing_day, period_start, period_end) values (%L, ''home'', ''ZAR'', ''month'', 4900, ''launch'', ''active'', %L, 1, %L, %L)',
           a, pe + interval '20 days', pe + interval '20 days', pe + interval '50 days'), 'first-time');
  perform pg_temp.eq('P5 restart pays list price', billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990010501}'), pe + interval '20 days')->>'amount_minor', '9900');
end $$;

do $$
declare a uuid := pg_temp.acct('p5b'); pe timestamptz;
begin
  update billing.markets set retry_days = '{0,2,5}' where code = 'ZA';
  perform pg_temp.link(a, 'p5b', '{990010551}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010551}'), pg_temp.t(0));
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.job(a, pe, 'fail');
  perform pg_temp.eqt('P5 retry days come from the market row', pg_temp.st(a, pe + interval '1 hour', 'next_retry_at'), pe + interval '2 days');
  perform pg_temp.ok('P5 market day 2: retry', pg_temp.job(a, pe + interval '2 days', 'fail') is not null);
  perform pg_temp.eqt('P5 market: ends at the end of day 6', pg_temp.st(a, pe + interval '3 days', 'plan_ends_at'), pg_temp.cut(pe, 6));
  update billing.markets set retry_days = '{0,3,7,14}' where code = 'ZA';
end $$;

-- ---------------------------------------------------------------------------
-- P6 paying inside the window keeps price and billing date; hard decline
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p6'); b uuid := pg_temp.acct('p6b'); pe timestamptz; inv uuid; ref text; r jsonb;
begin
  perform pg_temp.link(a, 'p6', '{990010601}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010601}'), pg_temp.t(0));
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.job(a, pe, 'fail');
  perform pg_temp.fails('P6 no switching while past_due',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990010601}''), %L)', a, pe + interval '1 day'), 'past_due');
  perform pg_temp.fails('P6 no upgrade while past_due',
    format('select billing.upgrade(%L, ''family'', 0, pg_temp.pids(''{990010601}''), %L)', a, pe + interval '1 day'), 'failed payment first');
  inv := (billing.pay_now(a, pe + interval '5 days')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'saved_card', pe + interval '5 days')->>'reference';
  r := pg_temp.answer(ref, 'ok', pe + interval '5 days');
  perform pg_temp.eq('P6 paid on day 5', r->>'action', 'applied');
  r := billing.account_state(a, pe + interval '5 days');
  perform pg_temp.eq('P6 active again', r->>'state', 'active');
  perform pg_temp.eqt('P6 billing date kept', r->>'next_charge_at', pe + interval '1 month');
  perform pg_temp.eq('P6 price kept', r->>'next_amount_minor', '4900');
  perform pg_temp.eq('P6 past_due_since cleared', r->>'past_due_since', null);
  perform pg_temp.eq('P6 next renewal day 3 does not retry the paid bill', pg_temp.job(a, pe + interval '6 days', 'fail'), null);

  perform pg_temp.link(b, 'p6b', '{990010602}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990010602}'), pg_temp.t(0), 'AUTH_b111');
  pe := (pg_temp.sub(b)).period_end;
  perform pg_temp.job(b, pe, 'hard');
  r := billing.account_state(b, pe + interval '1 hour');
  perform pg_temp.eq('P6 hard decline: past_due', r->>'state', 'past_due');
  perform pg_temp.eq('P6 hard decline: card switched off', r->>'card', null);
  perform pg_temp.ok('P6 hard decline recorded', exists (select 1 from billing.payment_methods where auth_ref = 'AUTH_b111' and disabled_reason = 'hard_decline'));
  perform pg_temp.eq('P6 hard decline: no retry on day 3', pg_temp.job(b, pe + interval '3 days', 'fail'), null);
  inv := (billing.pay_now(b, pe + interval '4 days')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe + interval '4 days')->>'reference';
  r := pg_temp.answer(ref, 'ok', pe + interval '4 days', 'AUTH_b222');
  perform pg_temp.eq('P6 new card pays: active', pg_temp.st(b, pe + interval '4 days', 'state'), 'active');
  perform pg_temp.eq('P6 new card saved', pg_temp.st(b, pe + interval '4 days', 'card')::jsonb->>'last4', 'b222');
end $$;

-- ---------------------------------------------------------------------------
-- P7 a late job catches up one step at a time; unknown results verified first;
--    a bank challenge
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p7'); b uuid := pg_temp.acct('p7b'); c uuid := pg_temp.acct('p7c'); pe timestamptz; ref text; r jsonb; inv uuid;
begin
  perform pg_temp.link(a, 'p7', '{990010701}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010701}'), pg_temp.t(0));
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.eq('P7 job down: still active on day 8', pg_temp.st(a, pe + interval '8 days', 'state'), 'active');
  perform pg_temp.ok('P7 first run on day 8: one try', pg_temp.job(a, pe + interval '8 days', 'fail') is not null);
  -- the window starts on the bill's due date, not the job's first run (review fix 6)
  perform pg_temp.eqt('P7 window starts at the due date', pg_temp.st(a, pe + interval '8 days', 'past_due_since'), pe);
  perform pg_temp.eq('P7 same run time: no second try', pg_temp.job(a, pe + interval '8 days 1 minute', 'fail'), null);
  perform pg_temp.eq('P7 the late try was the day-7 one: none on day 10', pg_temp.job(a, pe + interval '10 days', 'fail'), null);
  perform pg_temp.ok('P7 day 14: one try', pg_temp.job(a, pe + interval '14 days', 'fail') is not null);
  perform pg_temp.eq('P7 days never fire together', pg_temp.job(a, pe + interval '14 days 1 minute', 'fail'), null);
  perform pg_temp.eq('P7 the purchase and two renewal tries', pg_temp.tries(a)::text, '3');
  perform pg_temp.eq('P7 end of day 15 from the due date: ended', pg_temp.st(a, pg_temp.cut(pe), 'state'), 'ended');

  -- unknown result: verify before any new try
  perform pg_temp.link(b, 'p7b', '{990010702}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990010702}'), pg_temp.t(0), 'AUTH_p7b');
  pe := (pg_temp.sub(b)).period_end;
  ref := pg_temp.job(b, pe, 'unknown');
  perform pg_temp.ok('P7 no answer: unknown', (select status = 'unknown' from billing.payment_attempts where reference = ref));
  perform pg_temp.eq('P7 unknown: still active (no failed try)', pg_temp.st(b, pe + interval '5 minutes', 'state'), 'active');
  perform pg_temp.eq('P7 lease held: no new try', pg_temp.job(b, pe + interval '5 minutes'), null);
  r := billing.run(pe + interval '15 minutes');
  perform pg_temp.ok('P7 lease over: listed to verify', r->'verify' ? ref);
  perform pg_temp.ok('P7 lease over: still no new try', not exists (select 1 from jsonb_array_elements(r->'charges') x where x->>'reference' <> ref
    and (select account from billing.invoices where id = (x->>'invoice')::uuid) = b));
  inv := (select invoice from billing.payment_attempts where reference = ref);
  perform pg_temp.ok('P7 Pay asks to verify first', billing.begin_attempt(inv, 'saved_card', pe + interval '20 minutes')->'verify' ? ref);
  r := pg_temp.answer(ref, 'ok', pe + interval '20 minutes');
  perform pg_temp.eq('P7 verify finds it paid: applied once', r->>'action', 'applied');
  perform pg_temp.eq('P7 paid: active', pg_temp.st(b, pe + interval '20 minutes', 'state'), 'active');

  -- a charge that never reached Paystack is void and does not count as a try
  pe := (pg_temp.sub(b)).period_end;
  ref := pg_temp.job(b, pe, 'not_found');
  perform pg_temp.ok('P7 never reached Paystack: void', (select status = 'void' from billing.payment_attempts where reference = ref));
  perform pg_temp.ok('P7 next run charges again', pg_temp.job(b, pe + interval '1 minute', 'ok') is not null);

  -- bank challenge: pending plus a pay link
  perform pg_temp.link(c, 'p7c', '{990010703}', pg_temp.t(0));
  perform pg_temp.buy(c, 'home', 'month', pg_temp.pids('{990010703}'), pg_temp.t(0), 'AUTH_p7c');
  pe := (pg_temp.sub(c)).period_end;
  ref := pg_temp.job(c, pe, 'pending');
  r := billing.account_state(c, pe + interval '1 minute');
  perform pg_temp.eq('P7 bank challenge: past_due', r->>'state', 'past_due');
  perform pg_temp.eq('P7 bank challenge: pay link', r->>'pay_url', 'https://checkout.test/' || ref);
  perform pg_temp.eq('P7 challenge open: no retry inside the lease', pg_temp.job(c, pe + interval '30 minutes'), null);
  r := pg_temp.answer(ref, 'ok', pe + interval '40 minutes');
  perform pg_temp.eq('P7 challenge finished: applied', r->>'action', 'applied');
  perform pg_temp.eq('P7 challenge finished: active', pg_temp.st(c, pe + interval '40 minutes', 'state'), 'active');
end $$;

-- ---------------------------------------------------------------------------
-- P8 month ends: billing_day clamped each month, in the market's time zone
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p8'); s billing.subscriptions;
begin
  perform pg_temp.eqt('P8 31 Jan -> 28 Feb', billing.add_period('2027-01-31 10:00+02', 'month', 31, 'Africa/Johannesburg')::text, '2027-02-28 10:00+02');
  perform pg_temp.eqt('P8 28 Feb (day 31) -> 31 Mar', billing.add_period('2027-02-28 10:00+02', 'month', 31, 'Africa/Johannesburg')::text, '2027-03-31 10:00+02');
  perform pg_temp.eqt('P8 leap year: 31 Jan -> 29 Feb', billing.add_period('2028-01-31 10:00+02', 'month', 31, 'Africa/Johannesburg')::text, '2028-02-29 10:00+02');
  perform pg_temp.eqt('P8 yearly 29 Feb -> 28 Feb', billing.add_period('2028-02-29 10:00+02', 'year', 29, 'Africa/Johannesburg')::text, '2029-02-28 10:00+02');
  perform pg_temp.eqt('P8 local day, not UTC: 1 Mar 00:30 local', billing.add_period('2027-03-01 00:30+02', 'month', 1, 'Africa/Johannesburg')::text, '2027-04-01 00:30+02');
  perform pg_temp.link(a, 'p8', '{990010801}', (pg_temp.y() + 1 || '-01-31 10:00+02')::timestamptz);
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010801}'), (pg_temp.y() + 1 || '-01-31 10:00+02')::timestamptz, 'AUTH_p8');
  s := pg_temp.sub(a);
  perform pg_temp.ok('P8 bought 31 Jan: billing day 31, due 28 Feb', s.billing_day = 31 and s.period_end = (pg_temp.y() + 1 || '-02-28 10:00+02')::timestamptz);
  perform pg_temp.job(a, (pg_temp.y() + 1 || '-02-28 10:05+02')::timestamptz, 'ok');
  perform pg_temp.ok('P8 renewed: due 31 Mar', (pg_temp.sub(a)).period_end = (pg_temp.y() + 1 || '-03-31 10:00+02')::timestamptz);
  perform pg_temp.job(a, (pg_temp.y() + 1 || '-03-31 10:05+02')::timestamptz, 'ok');
  perform pg_temp.ok('P8 renewed: due 30 Apr', (pg_temp.sub(a)).period_end = (pg_temp.y() + 1 || '-04-30 10:00+02')::timestamptz);
end $$;

-- ---------------------------------------------------------------------------
-- P9 upgrade: prorated in the market's days, offer kept, billing day kept, waived
--    below the minimum, clears a booked downgrade; stale upgrade refunded
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p9'); r jsonb; inv uuid; ref text; s billing.subscriptions; pe timestamptz;
begin
  perform pg_temp.link(a, 'p9', '{990010901,990010902,990010903,990010904}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010901,990010902}'), pg_temp.t(0), 'AUTH_p9');
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.fails('P9 upgrade to the same places refused',
    format('select billing.upgrade(%L, ''home'', 0, pg_temp.pids(''{990010901}''), %L)', a, pg_temp.t(10)), 'not more places');
  r := billing.upgrade(a, 'family', 0, pg_temp.pids('{990010901,990010902,990010903,990010904}'), pg_temp.t(10));
  perform pg_temp.eq('P9 21 of 31 days of (9900 - 4900), rounded', r->>'amount_minor', '3387');
  perform pg_temp.eq('P9 not applied before paying', r->>'applied', 'false');
  perform pg_temp.eq('P9 still Home until paid', pg_temp.st(a, pg_temp.t(10), 'plan'), 'home');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.ok('P9 saved card used', (select auth_ref = 'AUTH_p9' from billing.payment_methods where id =
    (select payment_method from billing.payment_attempts where reference = ref)));
  perform pg_temp.eq('P9 upgrade paid', pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_p9')->>'action', 'applied');
  s := pg_temp.sub(a);
  perform pg_temp.ok('P9 Family at the launch price', s.plan = 'family' and s.amount_minor = 9900);
  perform pg_temp.eq('S9 offer kept on upgrade (real command)', s.offer, 'launch');
  perform pg_temp.ok('P9 billing day and date kept', s.billing_day = 1 and s.period_end = pe);
  perform pg_temp.eq('P9 the bound choice applied', pg_temp.st(a, pg_temp.t(10), 'chosen'), '4');
  -- stale: the account changes between the upgrade and the payment
  r := billing.upgrade(a, 'family', 1, pg_temp.pids('{990010901,990010902,990010903,990010904}'), pg_temp.t(20));
  perform pg_temp.eq('P9 11 days of an extra place', r->>'amount_minor', '1029');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(20))->>'reference';
  perform billing.set_chosen_plants(a, pg_temp.pids('{990010901,990010902,990010903}'), pg_temp.t(20));
  perform pg_temp.eq('P9 stale upgrade refunded', pg_temp.answer(ref, 'ok', pg_temp.t(20))->>'reason', 'stale');
  perform pg_temp.eq('P9 stale upgrade: places unchanged', pg_temp.st(a, pg_temp.t(20), 'places'), '5');
  -- below Paystack's minimum: waived, applied at once
  r := billing.upgrade(a, 'family', 1, pg_temp.pids('{990010901,990010902,990010903,990010904}'), pg_temp.t(30));
  perform pg_temp.eq('P9 one day of an extra place (94 c): waived', r->>'status', 'waived');
  perform pg_temp.eq('P9 waived: applied', r->>'applied', 'true');
  perform pg_temp.eq('P9 waived: 6 places', pg_temp.st(a, pg_temp.t(30), 'places'), '6');
  -- a booked "fewer extra places", then an upgrade clears it
  perform billing.downgrade(a, 'family', 0, '{}', pg_temp.t(30));
  perform pg_temp.ok('P9 fewer places booked', (pg_temp.sub(a)).next_extra_places = 0);
  r := billing.upgrade(a, 'family', 2, pg_temp.pids('{990010901,990010902,990010903,990010904}'), pg_temp.t(30));
  perform pg_temp.ok('P9 upgrade clears the booked downgrade', (pg_temp.sub(a)).next_extra_places is null and (pg_temp.sub(a)).next_price is null);
end $$;

-- ---------------------------------------------------------------------------
-- P9b a move to a bigger plan takes the monthly/yearly choice (SOLAR-675). Monthly to yearly:
--     the year in full less the unused days, the year from the payment. Yearly to monthly: the
--     days left of the year now, monthly from the billing date. quote and the bill agree.
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p9b'); b uuid := pg_temp.acct('p9c'); q jsonb; r jsonb; r2 jsonb; ref text;
        s billing.subscriptions; pe timestamptz; inv billing.invoices;
begin
  -- Home monthly (launch R49), 1 Dec; Family yearly (launch R990) on day 10: 21 of 31 days unused
  perform pg_temp.link(a, 'p9b', '{990010951,990010952,990010953}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990010951,990010952}'), pg_temp.t(0), 'AUTH_p9b');
  q := billing.quote(a, 'family', 'year', pg_temp.t(10));
  perform pg_temp.eq('P9b quote: 99000 less 21/31 of 4900', q->>'due_minor', '95681');
  perform pg_temp.ok('P9b quote: yearly from today', q->>'interval' = 'year' and (q->>'starts_now')::boolean
    and (q->>'next_amount_minor')::int = 99000 and (q->>'next_at')::timestamptz = pg_temp.t(10) + interval '1 year');
  r := billing.upgrade(a, 'family', 0, pg_temp.pids('{990010951,990010952,990010953}'), pg_temp.t(10));
  r2 := billing.upgrade(a, 'family', 0, pg_temp.pids('{990010951,990010952,990010953}'), pg_temp.t(10), p_interval => 'year');
  perform pg_temp.ok('P9b another interval: a new bill, the monthly one void', r2->>'invoice' <> r->>'invoice'
    and (select status from billing.invoices where id = (r->>'invoice')::uuid) = 'void');
  perform pg_temp.eq('P9b bill = quote', r2->>'amount_minor', q->>'due_minor');
  perform pg_temp.eq('P9b the same move again: the same bill',
    billing.upgrade(a, 'family', 0, pg_temp.pids('{990010951,990010952,990010953}'), pg_temp.t(10), p_interval => 'year')->>'invoice', r2->>'invoice');
  perform pg_temp.eq('P9b still Home monthly until paid', pg_temp.st(a, pg_temp.t(10), 'interval'), 'month');
  ref := billing.begin_attempt((r2->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.eq('P9b paid', pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_p9b')->>'action', 'applied');
  s := pg_temp.sub(a);
  perform pg_temp.ok('P9b Family yearly at launch, the year from the payment, billing day 11',
    s.plan = 'family' and s.interval = 'year' and s.amount_minor = 99000 and s.offer = 'launch' and s.billing_day = 11
    and s.period_start = pg_temp.t(10) and s.period_end = pg_temp.t(10) + interval '1 year' and s.next_price is null);
  select * into inv from billing.invoices where id = (r2->>'invoice')::uuid;
  perform pg_temp.ok('P9b the bill names the year it bought', inv.interval = 'year'
    and inv.period_start = pg_temp.t(10) and inv.period_end = pg_temp.t(10) + interval '1 year');
  perform pg_temp.eq('P9b all three plants read', pg_temp.st(a, pg_temp.t(10), 'chosen'), '3');

  -- Home yearly (R490), 1 Dec; Family on the Monthly view on day 100: 265 of 365 days left
  perform pg_temp.link(b, 'p9c', '{990010961,990010962,990010963}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'year', pg_temp.pids('{990010961,990010962}'), pg_temp.t(0), 'AUTH_p9c');
  pe := (pg_temp.sub(b)).period_end;
  q := billing.quote(b, 'family', 'month', pg_temp.t(100));
  perform pg_temp.eq('P9b yearly to monthly: 265/365 of (99000 - 49000) now', q->>'due_minor', '36301');
  perform pg_temp.ok('P9b yearly to monthly: R99 a month from the billing date', q->>'interval' = 'month'
    and not (q->>'starts_now')::boolean and (q->>'next_amount_minor')::int = 9900 and (q->>'next_at')::timestamptz = pe);
  r := billing.upgrade(b, 'family', 0, pg_temp.pids('{990010961,990010962,990010963}'), pg_temp.t(100), p_interval => 'month');
  perform pg_temp.eq('P9b yearly to monthly: bill = quote', r->>'amount_minor', q->>'due_minor');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(100))->>'reference';
  perform pg_temp.eq('P9b yearly to monthly: paid', pg_temp.answer(ref, 'ok', pg_temp.t(100), 'AUTH_p9c')->>'action', 'applied');
  s := pg_temp.sub(b);
  perform pg_temp.ok('P9b Family yearly now, the year and billing day kept', s.plan = 'family' and s.interval = 'year'
    and s.amount_minor = 99000 and s.period_end = pe and s.billing_day = 1);
  r := billing.account_state(b, pg_temp.t(100));
  perform pg_temp.ok('P9b monthly booked for the billing date', r->>'next_interval' = 'month'
    and (r->>'next_amount_minor')::int = 9900 and r->>'next_plan' = 'family');

  -- the first renewal after yearly to monthly: R99 for one month from the old billing date
  perform pg_temp.ok('P9b renewal charged', pg_temp.job(b, pe, null) is not null);
  perform pg_temp.ok('P9b first renewal: Family monthly R99, one month',
    (select amount_minor = 9900 and interval = 'month' and plan = 'family' and period_start = pe
            and period_end = pe + interval '1 month' from billing.invoices where account = b and kind = 'renewal' and status = 'open'));
  -- a running plan's quote with no interval stays on its own interval
  perform pg_temp.eq('P9b no interval: the plan''s own', billing.quote(a, 'family', null, pg_temp.t(20))->>'kind', 'interval');

  perform pg_temp.fails('P9b a made-up interval refused',
    format('select billing.upgrade(%L, ''family'', 0, pg_temp.pids(''{990010951}''), %L, p_interval => ''week'')', a, pg_temp.t(20)), 'monthly or yearly');
  perform pg_temp.ok('P9b billing_v2 passes the interval to upgrade and downgrade',
    (select count(*) = 2 from regexp_matches(pg_get_functiondef('public.billing_v2(text, jsonb)'::regprocedure),
                                             'p_interval => p_args->>''interval''', 'g')));
end $$;

-- ---------------------------------------------------------------------------
-- P10 downgrade needs the plants to drop; interval switch at the next billing date;
--     the offer stays on both
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p10'); r jsonb; s billing.subscriptions; pe timestamptz;
begin
  perform pg_temp.link(a, 'p10', '{990011001,990011002,990011003,990011004,990011005}', pg_temp.t(0));
  perform pg_temp.buy(a, 'family', 'month', pg_temp.pids('{990011001,990011002,990011003,990011004}'), pg_temp.t(0), 'AUTH_p10');
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.fails('P10 downgrade without enough plants to drop',
    format('select billing.downgrade(%L, ''home'', 0, pg_temp.pids(''{990011004}''), %L)', a, pg_temp.t(5)), 'pick 1 more');
  perform pg_temp.fails('P10 drop list must be chosen plants',
    format('select billing.downgrade(%L, ''home'', 0, pg_temp.pids(''{990011005,990011004}''), %L)', a, pg_temp.t(5)), 'not chosen');
  r := billing.downgrade(a, 'home', 0, pg_temp.pids('{990011003,990011004}'), pg_temp.t(5));
  perform pg_temp.eq('P10 downgrade booked: next plan', r->>'next_plan', 'home');
  perform pg_temp.eq('P10 next amount: Home launch', r->>'next_amount_minor', '4900');
  perform pg_temp.eq('P10 still Family now', r->>'plan', 'family');
  perform pg_temp.fails('P10 a switch must still fit the next plan',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990011001,990011002,990011003,990011005}''), %L)', a, pg_temp.t(6)), 'drop first');
  r := pg_temp.choose(a, pg_temp.pids('{990011001,990011002,990011003}'), pg_temp.t(6));
  perform pg_temp.eq('P10 switching out a dropped plant is fine', r->>'chosen', '3');
  r := billing.switch_interval(a, 'year', pg_temp.t(7));
  perform pg_temp.eq('P10 yearly booked', r->>'next_interval', 'year');
  perform pg_temp.eq('P10 downgrade kept', r->>'next_plan', 'home');
  perform pg_temp.eq('P10 Home launch yearly', r->>'next_amount_minor', '49000');
  perform pg_temp.ok('P10 renewal charged', pg_temp.job(a, pe, null) is not null);
  perform pg_temp.ok('P10 renewal bill at the booked amount',
    (select amount_minor = 49000 and interval = 'year' and plan = 'home' from billing.invoices where account = a and kind = 'renewal' and status = 'open'));
  perform pg_temp.answer((select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                           where i.account = a and i.kind = 'renewal'), 'ok', pe);
  s := pg_temp.sub(a);
  perform pg_temp.ok('P10 renewed as Home yearly with the offer', s.plan = 'home' and s.interval = 'year'
    and s.amount_minor = 49000 and s.offer = 'launch' and s.next_price is null and s.period_end = pe + interval '1 year');
  r := billing.account_state(a, pe);
  perform pg_temp.eq('P10 dropped plants gone', r->>'chosen', '2');
  perform pg_temp.eq('P10 kept plant read', pg_temp.pp(a, pe, pg_temp.pid(990011001), 'read_now'), 'true');
  perform pg_temp.eq('P10 dropped plant locked', pg_temp.pp(a, pe, pg_temp.pid(990011003), 'locked'), 'true');
  -- undo a booking: back to the current plan
  perform billing.switch_interval(a, 'month', pe + interval '1 day');
  r := billing.switch_interval(a, 'year', pe + interval '1 day');
  perform pg_temp.ok('P10 switching back clears the booking', (pg_temp.sub(a)).next_price is null);
end $$;

-- P9c review cases (SOLAR-675, Astra, Sol, Fable): a given interval wins over a switch booked
--     earlier, none given carries it as before; a retry a day later is priced again
do $$
declare c uuid := pg_temp.acct('p9d'); d uuid := pg_temp.acct('p9e'); e uuid := pg_temp.acct('p9f'); f uuid := pg_temp.acct('p9g');
        r jsonb; r2 jsonb; ref text;
begin
  -- Home monthly, yearly booked, then Family on the Monthly view: stays monthly
  perform pg_temp.link(c, 'p9d', '{990010971,990010972,990010973}', pg_temp.t(0));
  perform pg_temp.buy(c, 'home', 'month', pg_temp.pids('{990010971,990010972}'), pg_temp.t(0), 'AUTH_p9d');
  perform pg_temp.old_yearly(c, pg_temp.t(5));
  perform pg_temp.ok('P9c quote: Family monthly from the billing date',
    (select q->>'interval' = 'month' and (q->>'next_amount_minor')::int = 9900 from billing.quote(c, 'family', 'month', pg_temp.t(10)) q));
  r := billing.upgrade(c, 'family', 0, pg_temp.pids('{990010971,990010972,990010973}'), pg_temp.t(10), p_interval => 'month');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_p9d');
  perform pg_temp.ok('P9c the given monthly replaces the booked yearly', (pg_temp.sub(c)).plan = 'family'
    and (pg_temp.sub(c)).interval = 'month' and (pg_temp.sub(c)).next_price is null);
  -- the same with no interval given: the booked yearly carries over, as before 0279
  perform pg_temp.link(d, 'p9e', '{990010981,990010982,990010983}', pg_temp.t(0));
  perform pg_temp.buy(d, 'home', 'month', pg_temp.pids('{990010981,990010982}'), pg_temp.t(0), 'AUTH_p9e');
  perform pg_temp.old_yearly(d, pg_temp.t(5));
  r := billing.upgrade(d, 'family', 0, pg_temp.pids('{990010981,990010982,990010983}'), pg_temp.t(10));
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_p9e');
  perform pg_temp.ok('P9c no interval: the booked yearly carries to Family',
    (select interval = 'year' and plan = 'family' from billing.prices where id = (pg_temp.sub(d)).next_price));
  -- yearly to monthly left unpaid, tried again a day later: a new bill at the new sum
  perform pg_temp.link(e, 'p9f', '{990010991,990010992,990010993}', pg_temp.t(0));
  perform pg_temp.buy(e, 'home', 'year', pg_temp.pids('{990010991,990010992}'), pg_temp.t(0), 'AUTH_p9f');
  r := billing.upgrade(e, 'family', 0, pg_temp.pids('{990010991,990010992,990010993}'), pg_temp.t(100), p_interval => 'month');
  r2 := billing.upgrade(e, 'family', 0, pg_temp.pids('{990010991,990010992,990010993}'), pg_temp.t(101), p_interval => 'month');
  perform pg_temp.ok('P9c a day later: a new, smaller bill; the old one void', r2->>'invoice' <> r->>'invoice'
    and (r2->>'amount_minor')::int < (r->>'amount_minor')::int
    and (r2->>'amount_minor')::int = (billing.quote(e, 'family', 'month', pg_temp.t(101))->>'due_minor')::int
    and (select status from billing.invoices where id = (r->>'invoice')::uuid) = 'void');
  -- monthly to yearly opened on day 10, its card page paid on day 11: the credit was day 10's,
  -- so it is refunded as stale and Home stays (review, Neon)
  perform pg_temp.link(f, 'p9g', '{990010941,990010942,990010943}', pg_temp.t(0));
  perform pg_temp.buy(f, 'home', 'month', pg_temp.pids('{990010941,990010942}'), pg_temp.t(0), 'AUTH_p9g');
  r := billing.upgrade(f, 'family', 0, pg_temp.pids('{990010941,990010942,990010943}'), pg_temp.t(10), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(10))->>'reference';
  perform pg_temp.eq('P9c paid a day later: stale', pg_temp.answer(ref, 'ok', pg_temp.t(11))->>'reason', 'stale');
  perform pg_temp.ok('P9c ... Home monthly kept', (pg_temp.sub(f)).plan = 'home' and (pg_temp.sub(f)).interval = 'month');
end $$;

-- ---------------------------------------------------------------------------
-- Y  the same plan, monthly to yearly (SOLAR-761): the year in full now less the unused days, the
--    year from the payment; the same rule and code as a bigger plan. Yearly to monthly waits.
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('s761y1'); q jsonb; r jsonb; ref text; s billing.subscriptions; inv billing.invoices;
        before text; pe timestamptz;
begin
  perform pg_temp.link(a, 's761y1', '{990760101,990760102,990760103}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990760101,990760102}'), pg_temp.t(0), 'AUTH_s761y1');
  before := (select string_agg(id::text || plant || chosen_at, ',' order by plant) from billing.seats where account = a and closed_at is null);
  q := billing.quote(a, 'home', 'year', pg_temp.t(10));
  perform pg_temp.ok('Y1 quote: an upgrade from today', q->>'kind' = 'upgrade' and (q->>'starts_now')::boolean and q->>'interval' = 'year', q::text);
  perform pg_temp.eq('Y1 quote: 49000 less 21/31 of 4900', q->>'due_minor', '45681');
  perform pg_temp.ok('Y1 quote: then R490 a year on', (q->>'next_amount_minor')::int = 49000
    and (q->>'next_at')::timestamptz = pg_temp.t(10) + interval '1 year', q::text);
  -- the plants the page sent (none, or another list) change nothing: the same plan keeps its plants
  r := billing.upgrade(a, 'home', null, pg_temp.pids('{990760103}'), pg_temp.t(10), p_interval => 'year');
  perform pg_temp.eq('Y1 bill = quote', r->>'amount_minor', q->>'due_minor');
  perform pg_temp.ok('Y1 nothing moved before the payment', (pg_temp.sub(a)).interval = 'month' and (pg_temp.sub(a)).next_price is null);
  perform pg_temp.eq('Y1 a repeat tap, another tab: the same bill',
    billing.upgrade(a, 'home', null, null, pg_temp.t(10) + interval '1 minute', p_interval => 'year')->>'invoice', r->>'invoice');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.ok('Y1 a second tap while it is charged: busy',
    (billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10) + interval '1 minute')->>'busy')::boolean);
  perform pg_temp.eq('Y1 paid', pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_s761y1')->>'action', 'applied');
  perform pg_temp.eq('Y1 the answer again: nothing', pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_s761y1')->>'action', 'again');
  s := pg_temp.sub(a);
  perform pg_temp.ok('Y1 Home yearly at launch, the year from the payment, billing day 11', s.plan = 'home' and s.interval = 'year'
    and s.amount_minor = 49000 and s.offer = 'launch' and s.billing_day = 11 and s.period_start = pg_temp.t(10)
    and s.period_end = pg_temp.t(10) + interval '1 year' and s.next_price is null, to_jsonb(s)::text);
  select * into inv from billing.invoices where id = (r->>'invoice')::uuid;
  perform pg_temp.ok('Y1 the bill names the year it bought', inv.interval = 'year' and inv.period_start = s.period_start and inv.period_end = s.period_end);
  perform pg_temp.eq('Y1 the same seats, untouched',
    (select string_agg(id::text || plant || chosen_at, ',' order by plant) from billing.seats where account = a and closed_at is null), before);
  perform pg_temp.ok('Y1 Billing: the bill started now', (select (b->>'starts_now')::boolean from jsonb_array_elements(billing.screen_state(a, pg_temp.t(10))->'bills') b
    where b->>'kind' = 'upgrade'));
  perform pg_temp.fails('Y1 a stale tab after the payment: refused',
    format('select billing.upgrade(%L, ''home'', null, null, %L, p_interval => ''year'')', a, pg_temp.t(10) + interval '5 minutes'), 'not more places');
  perform pg_temp.fails('Y1 the paid bill is not paid twice',
    format('select billing.begin_attempt(%L, ''saved_card'', %L)', r->>'invoice', pg_temp.t(10) + interval '5 minutes'), 'already been made');
  perform pg_temp.ok('Y1 no charge on the old billing date', pg_temp.job(a, pg_temp.t(31), null) is null
    and not exists (select 1 from billing.invoices where account = a and kind = 'renewal'));
  -- yearly to monthly waits for the year's end
  pe := s.period_end;
  q := billing.quote(a, 'home', 'month', pg_temp.t(40));
  perform pg_temp.ok('Y1 yearly to monthly: booked, nothing due', q->>'kind' = 'interval' and (q->>'due_minor')::int = 0
    and (q->>'next_at')::timestamptz = pe);
  perform pg_temp.fails('Y1 yearly to monthly is not bought', format('select billing.upgrade(%L, ''home'', null, null, %L, p_interval => ''month'')', a, pg_temp.t(40)), 'not more places');
  r := billing.switch_interval(a, 'month', pg_temp.t(40));
  perform pg_temp.ok('Y1 yearly to monthly: booked for the year''s end', r->>'next_interval' = 'month' and r->>'interval' = 'year'
    and (r->>'period_end')::timestamptz = pe);
  r := billing.switch_interval(a, 'year', pg_temp.t(41));
  perform pg_temp.ok('Y1 stay yearly: the booking goes', (pg_temp.sub(a)).next_price is null and r->>'next_interval' = 'year');
  perform pg_temp.ok('Y1 charged on the new date', pg_temp.job(a, pe, null) is not null);
  perform pg_temp.ok('Y1 renews for R490 on the new date', (select amount_minor = 49000 and period_start = pe and period_end = pe + interval '1 year' from billing.invoices where account = a and kind = 'renewal'));
exception when others then perform pg_temp.ok('Y1 runs', false, sqlerrm);
end $$;

-- Y2 never booked any more; a switch booked before the release stays, is charged as booked, can be
--    undone, or is replaced by paying now
do $$
declare a uuid := pg_temp.acct('s761y2'); b uuid := pg_temp.acct('s761y2b'); c uuid := pg_temp.acct('s761y2c'); r jsonb; ref text; pe timestamptz;
begin
  perform pg_temp.link(a, 's761y2', '{990760201}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990760201}'), pg_temp.t(0), 'AUTH_s761y2');
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.fails('Y2 switch_interval books no yearly', format('select billing.switch_interval(%L, ''year'', %L)', a, pg_temp.t(2)), 'yearly starts when it is paid');
  perform pg_temp.fails('Y2 downgrade''s undo books no yearly', format('select billing.downgrade(%L, %L, null, ''{}'', %L, p_interval => ''year'')', a, (pg_temp.sub(a)).plan, pg_temp.t(2)), 'yearly starts when it is paid');
  perform pg_temp.ok('Y2 nothing booked', (pg_temp.sub(a)).next_price is null);
  perform pg_temp.old_yearly(a, pg_temp.t(2));
  r := billing.switch_interval(a, 'year', pg_temp.t(3));
  perform pg_temp.eq('Y2 an old booking, tapped on an old page: stays', r->>'next_interval', 'year');
  r := billing.downgrade(a, 'home', null, '{}', pg_temp.t(4));
  perform pg_temp.eq('Y2 an old booking: an undo with no interval leaves it', r->>'next_interval', 'year');
  perform pg_temp.ok('Y2 an old booking: charged on its date', pg_temp.job(a, pe, null) is not null);
  perform pg_temp.ok('Y2 ... a year from the old billing date, full price', (select i.amount_minor = p.amount_minor and i.interval = 'year'
      and i.period_start = pe and i.period_end = pe + interval '1 year'
    from billing.invoices i join billing.prices p on p.id = i.price where i.account = a and i.kind = 'renewal'));
  -- paid now instead: one charge, the booking gone
  perform pg_temp.link(b, 's761y2b', '{990760211}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990760211}'), pg_temp.t(0), 'AUTH_s761y2b');
  perform pg_temp.old_yearly(b, pg_temp.t(2));
  r := billing.upgrade(b, 'home', null, null, pg_temp.t(10), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_s761y2b');
  perform pg_temp.ok('Y2 an old booking paid now: the year from today, no booking left', (pg_temp.sub(b)).interval = 'year'
    and (pg_temp.sub(b)).period_start = pg_temp.t(10) and (pg_temp.sub(b)).next_price is null);
  perform pg_temp.ok('Y2 ... and nothing on the old date', pg_temp.job(b, pg_temp.t(31), null) is null);
  -- undone
  perform pg_temp.link(c, 's761y2c', '{990760221}', pg_temp.t(0));
  perform pg_temp.buy(c, 'home', 'month', pg_temp.pids('{990760221}'), pg_temp.t(0), 'AUTH_s761y2c');
  perform pg_temp.old_yearly(c, pg_temp.t(2));
  r := billing.switch_interval(c, 'month', pg_temp.t(3));
  perform pg_temp.ok('Y2 an old booking undone', (pg_temp.sub(c)).next_price is null and r->>'next_interval' = 'month');
exception when others then perform pg_temp.ok('Y2 runs', false, sqlerrm);
end $$;

-- Y3 refused: cancelled, past due, the renewal's day. A booked smaller plan goes, with its drops
do $$
declare a uuid := pg_temp.acct('s761y3'); b uuid := pg_temp.acct('s761y3b'); c uuid := pg_temp.acct('s761y3c'); r jsonb; ref text; pe timestamptz;
begin
  perform pg_temp.link(a, 's761y3', '{990760301,990760302,990760303}', pg_temp.t(0));
  perform pg_temp.buy(a, 'family', 'month', pg_temp.pids('{990760301,990760302,990760303}'), pg_temp.t(0), 'AUTH_s761y3');
  perform billing.downgrade(a, 'home', null, pg_temp.pids('{990760303}'), pg_temp.t(3), p_interval => 'month');
  r := billing.upgrade(a, 'family', null, null, pg_temp.t(10), p_interval => 'year');
  perform pg_temp.ok('Y3 a booked smaller plan stays until paid', (pg_temp.sub(a)).next_price is not null);
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_s761y3');
  perform pg_temp.ok('Y3 paid: Family yearly, the smaller plan and its drop gone', (pg_temp.sub(a)).plan = 'family' and (pg_temp.sub(a)).interval = 'year'
    and (pg_temp.sub(a)).next_price is null and (pg_temp.sub(a)).next_extra_places is null
    and (select count(*) = 3 and not bool_or(drop_at_period_end) from billing.seats where account = a and closed_at is null));
  -- a cancel booked while the card page is open: the payment goes back, the cancel stays
  perform pg_temp.link(b, 's761y3b', '{990760311}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990760311}'), pg_temp.t(0), 'AUTH_s761y3b');
  r := billing.upgrade(b, 'home', null, null, pg_temp.t(10), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(10))->>'reference';
  perform billing.cancel(b, pg_temp.t(10));
  perform pg_temp.eq('Y3 cancelled while paying: refunded', pg_temp.answer(ref, 'ok', pg_temp.t(10) + interval '5 minutes')->>'reason', 'stale');
  perform pg_temp.ok('Y3 ... still monthly, still ending', (pg_temp.sub(b)).interval = 'month' and (pg_temp.sub(b)).cancel_at_period_end);
  perform pg_temp.fails('Y3 a cancelled plan is refused', format('select billing.upgrade(%L, ''home'', null, null, %L, p_interval => ''year'')', b, pg_temp.t(11)), 'the plan is cancelled');
  -- its renewal day and past due
  perform pg_temp.link(c, 's761y3c', '{990760321}', pg_temp.t(0));
  perform pg_temp.buy(c, 'home', 'month', pg_temp.pids('{990760321}'), pg_temp.t(0), 'AUTH_s761y3c');
  pe := (pg_temp.sub(c)).period_end;
  perform pg_temp.eq('Y3 the last minute: the whole year, no days left', billing.quote(c, 'home', 'year', pe - interval '1 minute')->>'due_minor', '49000');
  r := billing.upgrade(c, 'home', null, null, pe - interval '1 minute', p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pe - interval '1 minute')->>'reference';
  perform pg_temp.fails('Y3 the renewal is due: refused', format('select billing.upgrade(%L, ''home'', null, null, %L, p_interval => ''year'')', c, pe), 'the renewal is due');
  perform pg_temp.ok('Y3 the job waits for the open page', pg_temp.job(c, pe, null) is null);
  perform pg_temp.eq('Y3 paid after the month ended: refunded', pg_temp.answer(ref, 'ok', pe + interval '1 minute')->>'reason', 'stale');
  perform pg_temp.ok('Y3 ... and the month renews as usual', pg_temp.job(c, pe + interval '2 hours', null) is not null
    and (pg_temp.sub(c)).interval = 'month', to_jsonb(pg_temp.sub(c))::text);
  perform pg_temp.answer((select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                           where i.account = c and i.kind = 'renewal' order by pa.created_at desc limit 1), 'fail', pe + interval '2 hours');
  perform pg_temp.fails('Y3 past due: refused', format('select billing.upgrade(%L, ''home'', null, null, %L, p_interval => ''year'')', c, pe + interval '1 day'), 'pay the failed payment first');
exception when others then perform pg_temp.ok('Y3 runs', false, sqlerrm);
end $$;

-- Y4 payments that come back: a declined card then the page, paid a day late, plants changed,
--    a bank check answered later, a lost dispute; an old billing's open bill goes back
do $$
declare a uuid := pg_temp.acct('s761y4'); b uuid := pg_temp.acct('s761y4b'); c uuid := pg_temp.acct('s761y4c'); r jsonb; r2 jsonb; ref text; ref2 text; s billing.subscriptions;
begin
  perform pg_temp.link(a, 's761y4', '{990760401,990760402}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990760401}'), pg_temp.t(0), 'AUTH_s761y4');
  r := billing.upgrade(a, 'home', null, null, pg_temp.t(10), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.eq('Y4 declined', pg_temp.answer(ref, 'fail', pg_temp.t(10))->>'action', 'failed');
  perform pg_temp.ok('Y4 ... the month runs on, not past due', (pg_temp.sub(a)).status = 'active' and (pg_temp.sub(a)).interval = 'month');
  ref := billing.begin_attempt((billing.upgrade(a, 'home', null, null, pg_temp.t(10), p_interval => 'year')->>'invoice')::uuid, 'card_page', pg_temp.t(10))->>'reference';
  perform pg_temp.eq('Y4 the card page a day later: refunded', pg_temp.answer(ref, 'ok', pg_temp.t(11))->>'reason', 'stale');
  r2 := billing.upgrade(a, 'home', null, null, pg_temp.t(11), p_interval => 'year');
  perform pg_temp.ok('Y4 a day later: a new bill, a day less off', r2->>'invoice' <> r->>'invoice' and (r2->>'amount_minor')::int = 49000 - round(4900 * 20 / 31.0));
  ref := billing.begin_attempt((r2->>'invoice')::uuid, 'card_page', pg_temp.t(11))->>'reference';
  perform billing.set_chosen_plants(a, pg_temp.pids('{990760401,990760402}'), pg_temp.t(11));
  perform pg_temp.eq('Y4 plants changed while paying: refunded', pg_temp.answer(ref, 'ok', pg_temp.t(11))->>'reason', 'stale');
  perform pg_temp.eq('Y4 ... both plants stay', pg_temp.st(a, pg_temp.t(11), 'chosen'), '2');
  -- two pages: the first still open when the second is paid: one applies, one goes back
  r := billing.upgrade(a, 'home', null, null, pg_temp.t(12), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(12))->>'reference';
  update billing.payment_attempts set claimed_until = pg_temp.t(12) where reference = ref;
  ref2 := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(12))->>'reference';
  if ref2 is null then   -- the first is asked about first
    perform pg_temp.answer(ref, 'abandoned', pg_temp.t(12));
    ref2 := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(12))->>'reference';
  end if;
  perform pg_temp.eq('Y4 the second page paid', pg_temp.answer(ref2, 'ok', pg_temp.t(12))->>'action', 'applied');
  perform pg_temp.eq('Y4 the first page paid too: refunded', pg_temp.answer(ref, 'ok', pg_temp.t(12))->>'reason', 'duplicate');
  -- the year's payment taken back: owed, past due, the dates stay
  s := pg_temp.sub(a);
  perform billing.record_dispute(ref2, 'charge.dispute.resolve', 'lost', true, null, pg_temp.t(30), 'y4d');
  perform pg_temp.ok('Y4 a lost dispute: what was paid is owed, the year''s dates stay', (pg_temp.sub(a)).status = 'past_due'
    and (pg_temp.sub(a)).period_end = s.period_end
    and (select amount_minor = (r->>'amount_minor')::int from billing.invoices where account = a and kind = 'owed' and status = 'open'));
  -- the bank check: paid on its day, heard the next day
  perform pg_temp.link(b, 's761y4b', '{990760411}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990760411}'), pg_temp.t(0), 'AUTH_s761y4b');
  r := billing.upgrade(b, 'home', null, null, pg_temp.t(10), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform billing.apply_payment(ref, jsonb_build_object('status', 'send_otp', 'reference', ref), pg_temp.t(10));
  perform pg_temp.fails('Y4 a bank check under way: no other bill', format('select billing.upgrade(%L, ''family'', 0, pg_temp.pids(''{990760411}''), %L)', b, pg_temp.t(10)), 'already in progress');
  perform pg_temp.eq('Y4 paid on day 10, heard on day 11: applied', billing.apply_payment(ref, jsonb_build_object('status', 'success', 'reference', ref,
    'amount', (r->>'amount_minor')::int, 'currency', 'ZAR', 'paid_at', pg_temp.t(10) + interval '3 minutes'), pg_temp.t(11))->>'action', 'applied');
  perform pg_temp.ok('Y4 ... the year from the payment, not the answer', (pg_temp.sub(b)).period_start = pg_temp.t(10) + interval '3 minutes');
exception when others then perform pg_temp.ok('Y4 runs', false, sqlerrm);
end $$;

-- Y5 extra places (set by hand) stay and are paid for; no offer: the list price
do $$
declare a uuid := pg_temp.acct('s761y5'); b uuid := pg_temp.acct('s761y5b'); q jsonb; r jsonb; ref text; m billing.prices; y billing.prices; inv billing.invoices;
begin
  perform pg_temp.link(a, 's761y5', '{990760501}', pg_temp.t(0));
  perform pg_temp.buy(a, 'family', 'month', pg_temp.pids('{990760501}'), pg_temp.t(0), 'AUTH_s761y5');
  m := billing.price_keeping_offer('family', 'ZA', 'month', 'launch', pg_temp.t(0));
  y := billing.price_keeping_offer('family', 'ZA', 'year', 'launch', pg_temp.t(0));
  update billing.subscriptions set extra_places = 1 where account = a;
  q := billing.quote(a, 'family', 'year', pg_temp.t(10));
  perform pg_temp.eq('Y5 quote with the extra place', q->>'due_minor',
    (y.amount_minor + y.extra_place_minor - round((m.amount_minor + m.extra_place_minor) * 21 / 31.0))::int::text);
  perform pg_temp.eq('Y5 next payment with the extra place', q->>'next_amount_minor', (y.amount_minor + y.extra_place_minor)::text);
  r := billing.upgrade(a, 'family', null, null, pg_temp.t(10), p_interval => 'year');
  perform pg_temp.eq('Y5 bill = quote', r->>'amount_minor', q->>'due_minor');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_s761y5');
  perform pg_temp.ok('Y5 the extra place stays', (pg_temp.sub(a)).extra_places = 1 and (pg_temp.sub(a)).interval = 'year');
  -- list price
  perform pg_temp.link(b, 's761y5b', '{990760511}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990760511}'), pg_temp.t(0), 'AUTH_s761y5b');
  update billing.subscriptions set offer = null, amount_minor = 9900 where account = b;
  perform pg_temp.eq('Y5 no offer: the list price less what the month cost', billing.quote(b, 'home', 'year', pg_temp.t(10))->>'due_minor',
    ((billing.price_for('home', 'ZA', 'year', null, pg_temp.t(10))).amount_minor - round(9900 * 21 / 31.0))::int::text);
exception when others then perform pg_temp.ok('Y5 runs', false, sqlerrm);
end $$;

-- Y6 paid inside the period and heard after it (SOLAR-762), the same plan and a bigger one; a sum
--    other than the one shown is refused before anything is written (SOLAR-763)
create function pg_temp.paid_at(p_ref text, p_paid timestamptz, p_at timestamptz) returns jsonb language sql as $$
  select billing.apply_payment(p_ref, pg_temp.tx_ok(p_ref) || jsonb_build_object('paid_at', p_paid), p_at)
$$;
do $$
declare a uuid; k text; n int := 0; pe timestamptz; t timestamptz; r jsonb; q jsonb; ref text; ren uuid; rref text; s billing.subscriptions; pl text; ids bigint[]; mode text; v bigint;
begin
  foreach pl in array array['home', 'family'] loop
   foreach mode in array array['next minute', 'renewal open', 'renewal failed', 'renewal paid', 'renewal pending', 'changed'] loop
    n := n + 1; k := format('Y6 %s, %s: ', pl, mode);
    a := pg_temp.acct('s762' || n);
    ids := array[990762000 + n * 2, 990762001 + n * 2];
    perform pg_temp.link(a, 's762' || n, ids, pg_temp.t(0));
    ids := pg_temp.pids(ids::text);
    perform pg_temp.buy(a, 'home', 'month', ids, pg_temp.t(0), 'AUTH_s762' || n);
    pe := (pg_temp.sub(a)).period_end; t := pe - interval '2 minutes';
    q := billing.quote(a, pl, 'year', t);
    r := billing.upgrade(a, pl, null, ids, t, p_interval => 'year', p_due => (q->>'due_minor')::int);
    ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', t)->>'reference';
    if mode <> 'next minute' then
      perform pg_temp.job(a, pe + interval '1 minute', null);       -- the renewal's bill; the page holds its charge
      perform pg_temp.ok(k || 'no month charged while the page may be paid', pg_temp.tries(a) = 2);
    end if;
    if mode in ('renewal failed', 'renewal paid', 'renewal pending') then
      perform pg_temp.answer(ref, 'abandoned', pe + interval '2 minutes');
      rref := pg_temp.job(a, pe + interval '2 hours', case mode when 'renewal failed' then 'fail' when 'renewal paid' then 'ok' else 'pending' end);
      perform pg_temp.ok(k || 'the month was tried', rref is not null);
    elsif mode = 'changed' then
      perform billing.cancel(a, pe - interval '30 seconds');
    end if;
    r := pg_temp.paid_at(ref, t + interval '1 minute', pe + interval '3 hours');
    s := pg_temp.sub(a);
    if mode = 'changed' then
      perform pg_temp.eq(k || 'the owner changed the plan: one refund', r->>'reason', 'stale');
      perform pg_temp.ok(k || 'nothing else charged', pg_temp.job(a, pe + interval '1 day', null) is null);
      continue;
    end if;
    perform pg_temp.eq(k || 'honoured', r->>'action', 'applied');
    perform pg_temp.ok(k || 'the year from its payment, active', s.plan = pl and s.interval = 'year' and s.status = 'active' and s.past_due_since is null
      and s.period_start = t + interval '1 minute' and s.period_end = t + interval '1 minute' + interval '1 year' and s.next_price is null, to_jsonb(s)::text);
    perform pg_temp.eq(k || 'charged the sum shown', (select amount_minor::text from billing.payment_attempts where reference = ref), q->>'due_minor');
    if mode = 'renewal paid' then
      perform pg_temp.ok(k || 'the month goes back, all of it, once', jsonb_array_length(r->'refund_also') = 1
        and r->'refund_also'->0->>'reference' = rref
        and (select count(*) = 1 and bool_and(reference = rref and status = 'due' and amount_minor is null) from billing.refunds where account = a), r::text);
    else
      perform pg_temp.ok(k || 'nothing refunded', not exists (select 1 from billing.refunds where account = a));
      perform pg_temp.ok(k || 'the month''s bill is void', not exists (select 1 from billing.invoices where account = a and kind = 'renewal' and status <> 'void'));
    end if;
    if mode = 'renewal pending' then
      perform pg_temp.eq(k || 'the month''s charge, heard later, goes back', pg_temp.answer(rref, 'ok', pe + interval '4 hours')->>'reason', 'stale');
      perform pg_temp.ok(k || '... and the year stands', (pg_temp.sub(a)).period_start = s.period_start and (pg_temp.sub(a)).status = 'active');
    end if;
    perform pg_temp.eq(k || 'the answer again', pg_temp.paid_at(ref, t + interval '1 minute', pe + interval '5 hours')->>'action', 'again');
    perform pg_temp.ok(k || 'no month charged after it', pg_temp.job(a, pe + interval '2 days', null) is null);
    perform pg_temp.eq(k || 'plants kept', pg_temp.st(a, pe + interval '2 days', 'chosen'), '2');
   end loop;
  end loop;

  -- part of the month refunded by hand first: only the rest goes back; Paystack's "reversed" on it
  -- later (a refunded payment reads so) owes nothing
  a := pg_temp.acct('s762k'); perform pg_temp.link(a, 's762k', '{990762921}', pg_temp.t(0)); ids := pg_temp.pids('{990762921}');
  perform pg_temp.buy(a, 'home', 'month', ids, pg_temp.t(0), 'AUTH_s762k');
  pe := (pg_temp.sub(a)).period_end; t := pe - interval '2 minutes';
  ref := billing.begin_attempt((billing.upgrade(a, 'home', null, ids, t, p_interval => 'year')->>'invoice')::uuid, 'card_page', t)->>'reference';
  perform pg_temp.answer(ref, 'abandoned', pe + interval '2 minutes');
  rref := pg_temp.job(a, pe + interval '2 hours', 'ok');
  perform billing.record_refund_event(rref, 'processed', 'hand-1', 1900, null, pe + interval '3 hours');
  r := pg_temp.paid_at(ref, t + interval '1 minute', pe + interval '4 hours');
  perform pg_temp.ok('Y6 hand refund: the rest only', r->>'action' = 'applied' and jsonb_array_length(r->'refund_also') = 1
    and (r->'refund_also'->0->>'amount_minor')::int = 3000, r::text);
  perform billing.apply_payment(rref, jsonb_build_object('status', 'reversed', 'reference', rref), pe + interval '5 hours');
  perform pg_temp.ok('Y6 the sent-back month read as reversed: nothing owed, the year runs', (pg_temp.sub(a)).status = 'active'
    and not exists (select 1 from billing.invoices where account = a and kind = 'owed'));

  -- a bigger plan on the same interval, same boundary: honoured, the renewal at the new price
  a := pg_temp.acct('s762i'); perform pg_temp.link(a, 's762i', '{990762901}', pg_temp.t(0)); ids := pg_temp.pids('{990762901}');
  perform pg_temp.buy(a, 'home', 'month', ids, pg_temp.t(0), 'AUTH_s762i');
  pe := (pg_temp.sub(a)).period_end; t := pe - interval '10 hours';   -- its last local day is free; the day before is not
  t := pe - interval '1 day';
  r := billing.upgrade(a, 'family', 2, ids, t, p_interval => 'month');
  perform pg_temp.ok('Y6 month: a sum to pay', (r->>'amount_minor')::int > 0 and r->>'status' = 'open', r::text);
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', t)->>'reference';
  perform pg_temp.job(a, pe + interval '1 minute', null);
  r := pg_temp.paid_at(ref, t + interval '1 minute', pe + interval '1 hour');
  perform pg_temp.ok('Y6 month: honoured', r->>'action' = 'applied' and (pg_temp.sub(a)).plan = 'family' and (pg_temp.sub(a)).period_end = pe, r::text);
  perform pg_temp.ok('Y6 month: the renewal charged', pg_temp.job(a, pe + interval '2 hours', 'ok') is not null);
  perform pg_temp.ok('Y6 month: ... once, at the new plan''s price', (select count(*) = 1 and bool_and(plan = 'family' and extra_places = 2)
    from billing.invoices where account = a and kind = 'renewal' and status = 'paid') and (pg_temp.sub(a)).status = 'active');

  -- paid after the month ended: still one refund, and the month as usual
  a := pg_temp.acct('s762j'); perform pg_temp.link(a, 's762j', '{990762911}', pg_temp.t(0)); ids := pg_temp.pids('{990762911}');
  perform pg_temp.buy(a, 'home', 'month', ids, pg_temp.t(0), 'AUTH_s762j');
  pe := (pg_temp.sub(a)).period_end;
  ref := billing.begin_attempt((billing.upgrade(a, 'home', null, ids, pe - interval '1 minute', p_interval => 'year')->>'invoice')::uuid, 'card_page', pe - interval '1 minute')->>'reference';
  perform pg_temp.eq('Y6 paid at the period end itself: refunded', pg_temp.paid_at(ref, pe, pe + interval '1 minute')->>'reason', 'stale');

  -- SOLAR-763
  a := pg_temp.acct('s763'); perform pg_temp.link(a, 's763', '{990763001,990763002}', pg_temp.t(0)); ids := pg_temp.pids('{990763001,990763002}');
  perform pg_temp.buy(a, 'home', 'month', ids, pg_temp.t(0), 'AUTH_s763');
  foreach pl in array array['home', 'family'] loop
    q := billing.quote(a, pl, 'year', pg_temp.t(10));
    select version into v from billing.accounts where id = a;
    perform pg_temp.fails('Y7 ' || pl || ': a day later the sum shown is refused', format('select billing.upgrade(%L, %L, null, %L, %L, p_interval => ''year'', p_due => %s)',
      a, pl, ids, pg_temp.t(11), q->>'due_minor'), 'price changed');
    perform pg_temp.ok('Y7 ' || pl || ': nothing written', not exists (select 1 from billing.invoices where account = a and kind = 'upgrade' and status <> 'void')
      and (select version from billing.accounts where id = a) = v);
    r := billing.upgrade(a, pl, null, ids, pg_temp.t(11), p_interval => 'year', p_due => (billing.quote(a, pl, 'year', pg_temp.t(11))->>'due_minor')::int);
    perform pg_temp.eq('Y7 ' || pl || ': the sum shown now is billed', r->>'amount_minor', billing.quote(a, pl, 'year', pg_temp.t(11))->>'due_minor');
    update billing.invoices set status = 'void' where id = (r->>'invoice')::uuid;
  end loop;
  q := billing.quote(a, 'family', 'month', pg_temp.t(31) - interval '1 minute');
  r := billing.upgrade(a, 'family', null, ids, pg_temp.t(31) - interval '1 minute', p_interval => 'month', p_due => (q->>'due_minor')::int);
  perform pg_temp.ok('Y7 nothing to pay shown: 0 is the sum', (q->>'due_minor')::int = 0 and r->>'status' = 'waived');
  -- a plan over while the review was open: the full price is not charged on an upgrade's sum
  a := pg_temp.acct('s763b'); perform pg_temp.link(a, 's763b', '{990763011}', pg_temp.t(0)); ids := pg_temp.pids('{990763011}');
  perform pg_temp.fails('Y7 a first plan at another sum is refused', format('select billing.start_checkout(%L, ''home'', ''year'', null, %L, %L, p_due => 45681)', a, ids, pg_temp.t(8)), 'price changed');
  r := billing.start_checkout(a, 'home', 'year', null, ids, pg_temp.t(8), p_due => (billing.quote(a, 'home', 'year', pg_temp.t(8))->>'due_minor')::int);
  perform pg_temp.eq('Y7 a first plan at the sum shown', r->>'status', 'open');
exception when others then perform pg_temp.ok('Y6 runs', false, sqlerrm || ' ' || coalesce(k, ''));
end $$;

-- P10b a smaller plan on the other interval: both booked for the billing date in one call (SOLAR-675)
do $$
declare a uuid := pg_temp.acct('p10b'); r jsonb;
begin
  perform pg_temp.link(a, 'p10b', '{990011051,990011052,990011053}', pg_temp.t(0));
  perform pg_temp.buy(a, 'family', 'month', pg_temp.pids('{990011051,990011052,990011053}'), pg_temp.t(0), 'AUTH_p10b');
  r := billing.quote(a, 'home', 'year', pg_temp.t(5));
  perform pg_temp.ok('P10b quote: Home yearly from the billing date, nothing now', r->>'kind' = 'downgrade'
    and r->>'interval' = 'year' and (r->>'next_amount_minor')::int = 49000 and (r->>'due_minor')::int = 0);
  r := billing.downgrade(a, 'home', 0, pg_temp.pids('{990011053}'), pg_temp.t(5), p_interval => 'year');
  perform pg_temp.ok('P10b Home yearly booked', r->>'next_plan' = 'home' and r->>'next_interval' = 'year'
    and (r->>'next_amount_minor')::int = 49000 and r->>'plan' = 'family' and r->>'interval' = 'month');
  -- Billing's undo sends the running interval: plan and interval both undone (review, Sol, Fable)
  r := billing.downgrade(a, 'family', null, '{}', pg_temp.t(6), p_interval => 'month');
  perform pg_temp.ok('P10b undo with the running interval: nothing booked', (pg_temp.sub(a)).next_price is null
    and (pg_temp.sub(a)).next_extra_places is null);
  -- yearly on the plan it has is paid now, never booked by an undo (SOLAR-761)
  perform pg_temp.fails('P10b the undo books no yearly', format('select billing.downgrade(%L, ''family'', null, ''{}'', %L, p_interval => ''year'')', a, pg_temp.t(6)), 'yearly starts when it is paid');
  perform billing.downgrade(a, 'home', 0, pg_temp.pids('{990011053}'), pg_temp.t(6), p_interval => 'year');
  perform billing.downgrade(a, 'family', null, '{}', pg_temp.t(6));
  perform pg_temp.ok('P10b undo with no interval: nothing booked either', (pg_temp.sub(a)).next_price is null);
end $$;

-- ---------------------------------------------------------------------------
-- P11 cancel and undo; a late job ends it on the cancel date; restart pays list
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p11'); r jsonb; pe timestamptz;
begin
  perform pg_temp.link(a, 'p11', '{990011101}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990011101}'), pg_temp.t(0), 'AUTH_p11');
  pe := (pg_temp.sub(a)).period_end;
  r := billing.cancel(a, pg_temp.t(3));
  perform pg_temp.eqt('P11 cancel booked', r->>'cancel_at', pe);
  perform pg_temp.eq('P11 cancel: no next charge', r->>'next_charge_at', null);
  r := billing.undo_cancel(a, pg_temp.t(4));
  perform pg_temp.eqt('P11 undo: next charge back', r->>'next_charge_at', pe);
  perform billing.cancel(a, pg_temp.t(5));
  perform pg_temp.ok('P11 cancel booked: may delete (31 Oct, SOLAR-683)', (billing.account_state(a, pg_temp.t(6))->>'may_delete')::boolean);
  perform pg_temp.eq('P11 cancelled: no charge on the date', pg_temp.job(a, pe + interval '3 days'), null);
  perform pg_temp.ok('P11 late job ends it on the cancel date', (select status = 'ended' and ended_at = pe from billing.subscriptions where account = a));
  perform pg_temp.fails('P11 undo after the end refused',
    format('select billing.undo_cancel(%L, %L)', a, pe + interval '4 days'), 'no cancel to undo');
  r := billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990011101}'), pe + interval '5 days');
  perform pg_temp.eq('P11 restart pays list price', r->>'amount_minor', '9900');
  perform pg_temp.eq('P11 saved card offered', r->>'saved_card', 'true');
  perform pg_temp.eq('P11 restart on the saved card', pg_temp.answer(billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pe + interval '5 days')->>'reference',
    'ok', pe + interval '5 days', 'AUTH_p11')->>'action', 'applied');
  perform pg_temp.ok('P11 new billing day', (pg_temp.sub(a)).billing_day = extract(day from (pe + interval '5 days') at time zone 'Africa/Johannesburg'));
end $$;

-- ---------------------------------------------------------------------------
-- P12 disputes; card check; refunds retried
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p12'); b uuid := pg_temp.acct('p12b'); pe timestamptz; buy_ref text; ren_ref text; r jsonb; rf uuid; inv uuid; ref text;
begin
  perform pg_temp.link(a, 'p12', '{990011201}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990011201}'), pg_temp.t(0), 'AUTH_p12');
  buy_ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a and i.kind = 'purchase');
  pe := (pg_temp.sub(a)).period_end;
  ren_ref := pg_temp.job(a, pe, 'ok');
  r := billing.record_dispute(buy_ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pe + interval '2 days');
  r := billing.record_dispute(buy_ref, 'charge.dispute.resolve', 'lost', true, 4900, pe + interval '3 days');
  -- a lost dispute is unpaid on any bill (31 Oct, Q3): past due, the amount a bill of its own
  perform pg_temp.eq('P12 lost on an old period: past due', r->>'action', 'past_due');
  r := billing.account_state(a, pe + interval '3 days');
  perform pg_temp.eq('P12 owed shown', r->>'owed_minor', '4900');
  perform pg_temp.eq('P12 old-period loss: past due', r->>'state', 'past_due');
  r := billing.record_dispute(ren_ref, 'charge.dispute.resolve', 'lost', true, 4900, pe + interval '4 days');
  perform pg_temp.eq('P12 lost on the current period too: past due', r->>'action', 'past_due');
  r := billing.account_state(a, pe + interval '4 days');
  perform pg_temp.eq('P12 both owed', r->>'owed_minor', '9800');
  perform pg_temp.eq('P12 card switched off', r->>'card', null);
  perform pg_temp.eq('P12 reading goes on while past due', pg_temp.pp(a, pe + interval '4 days', pg_temp.pid(990011201), 'read_now'), 'true');
  perform pg_temp.fails('P12 past due blocks delete', format('select billing.delete_account(%L, %L)', a, pe + interval '5 days'), 'cancel it first');

  -- card check: the minimum on a new card, refunded
  perform pg_temp.link(b, 'p12b', '{990011202}', pg_temp.t(0));
  inv := (billing.start_card_check(b, pg_temp.t(0))->>'invoice')::uuid;
  perform pg_temp.ok('P12 card check is the market minimum', (select amount_minor = 100 from billing.invoices where id = inv));
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0), 'AUTH_chk1');
  perform pg_temp.ok('P12 card check: card saved, refund owed', (r->>'refund') is not null
    and pg_temp.st(b, pg_temp.t(0), 'card')::jsonb->>'last4' = 'chk1');
  rf := (r->>'refund')::uuid;
  r := billing.run(pg_temp.t(0));
  perform pg_temp.ok('P12 refund handed to the job', exists (select 1 from jsonb_array_elements(r->'refunds') x where (x->>'refund')::uuid = rf));
  perform pg_temp.ok('P12 the first send asks nothing first', (billing.claim_refund(rf, pg_temp.t(0))->>'ask') = 'false');
  perform billing.record_refund(rf, 'paystack 500: down', null, pg_temp.t(0));
  perform pg_temp.ok('P12 refund failed: not handed out again at once',
    not exists (select 1 from jsonb_array_elements(billing.run(pg_temp.t(0) + interval '30 minutes')->'refunds') x where (x->>'refund')::uuid = rf));
  perform pg_temp.ok('P12 failed refund retried', exists (select 1 from jsonb_array_elements(billing.run(pg_temp.t(0) + interval '61 minutes')->'refunds') x where (x->>'refund')::uuid = rf));
  perform pg_temp.ok('P12 ... looked up before it is sent again', (billing.claim_refund(rf, pg_temp.t(0) + interval '61 minutes')->>'ask') = 'true');
  perform billing.record_refund(rf, null, 'RF_1', pg_temp.t(0) + interval '62 minutes');
  perform billing.record_refund_event(ref, 'processed', 'RF_1', 100, null, pg_temp.t(1));
  perform pg_temp.ok('P12 refund processed', (select status = 'processed' and tries = 2 from billing.refunds where id = rf));
  perform billing.record_refund_event(buy_ref, 'processed', 'RF_hand', 2000, 'by hand', pg_temp.t(1));
  perform pg_temp.ok('P12 dashboard refund recorded against the try', exists (select 1 from billing.refunds r join billing.payment_attempts pa on pa.id = r.attempt
    where pa.reference = buy_ref and r.reason = 'manual' and r.amount_minor = 2000));
end $$;

-- ---------------------------------------------------------------------------
-- P13 delete_account
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p13'); b uuid := pg_temp.acct('p13b'); c uuid := pg_temp.acct('p13c'); pe timestamptz; ref text; r jsonb; inv uuid;
begin
  perform pg_temp.link(a, 'p13', '{990011301}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990011301}'), pg_temp.t(0), 'AUTH_p13');
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a);
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.fails('P13 active: refused', format('select billing.delete_account(%L, %L)', a, pg_temp.t(1)), 'cancel it');
  perform billing.cancel(a, pg_temp.t(1));
  perform pg_temp.ok('P13 cancel booked, plan still running: may delete (31 Oct, SOLAR-683)', (billing.account_state(a, pg_temp.t(2))->>'may_delete')::boolean);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'pending', false, null, pe + interval '1 day');
  perform pg_temp.fails('P13 ended, dispute open: refused', format('select billing.delete_account(%L, %L)', a, pe + interval '2 days'), 'dispute is open');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'won', false, null, pe + interval '3 days');
  inv := (select invoice from billing.payment_attempts where reference = ref);
  r := billing.delete_account(a, pe + interval '4 days');
  perform pg_temp.eq('P13 ended, nothing owed: deleted', r->>'deleted', 'true');
  perform pg_temp.eq('P13 its plant loses protection', r->>'unprotected', ('[' || pg_temp.pid(990011301) || ']'));
  perform pg_temp.ok('P13 account gone', not exists (select 1 from billing.accounts where id = a));
  perform pg_temp.ok('P13 bill and try kept, account cleared', exists (select 1 from billing.invoices i join billing.payment_attempts pa on pa.invoice = i.id
    where i.id = inv and i.account is null and i.amount_minor = 4900 and pa.reference = ref));
  perform pg_temp.ok('P13 card kept, account cleared', exists (select 1 from billing.payment_methods where auth_ref = 'AUTH_p13' and account is null));
  perform pg_temp.ok('P13 plant keeps its used week', (select trial_used_at is not null and trial_used_by is null from billing.plant_facts where plant = pg_temp.pid(990011301)));
  -- a payment for a deleted account refunds itself
  perform pg_temp.link(b, 'p13b', '{990011302}', pg_temp.t(0));
  inv := (billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990011302}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.eq('P13 none, card page inside its hour: may not delete', pg_temp.st(b, pg_temp.t(0), 'may_delete'), 'false');
  perform pg_temp.eq('P13 none, card page left: may delete', pg_temp.st(b, pg_temp.t(0) + interval '2 hours', 'may_delete'), 'true');
  perform billing.delete_account(b, pg_temp.t(0) + interval '2 hours');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '3 hours');
  perform pg_temp.eq('P13 paid after the delete: refunded', r->>'reason', 'unknown_account');
  perform pg_temp.ok('P13 open bill voided on delete', (select status = 'void' from billing.invoices where id = inv));
  -- trialing may delete
  perform pg_temp.link(c, 'p13c', '{990011303}', pg_temp.t(0));
  perform pg_temp.choose(c, pg_temp.pids('{990011303}'), pg_temp.t(0));
  perform pg_temp.eq('P13 trialing: deleted', billing.delete_account(c, pg_temp.t(1))->>'deleted', 'true');
end $$;

-- ---------------------------------------------------------------------------
-- P14 paying in the free week ends the week
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('p14'); r jsonb;
begin
  perform pg_temp.link(a, 'p14', '{990011401,990011402}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990011401}'), pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990011401,990011402}'), pg_temp.t(2), 'AUTH_p14');
  r := billing.account_state(a, pg_temp.t(2));
  perform pg_temp.eq('P14 paid in the week: active', r->>'state', 'active');
  perform pg_temp.eqt('P14 week ends on payment', r->>'trial_ends_at', pg_temp.t(2));
  perform pg_temp.eq('P14 second plant seated with the payment', r->>'chosen', '2');
end $$;


-- ---------------------------------------------------------------------------
-- P15 the billing function's door (public.billing_v2)
-- ---------------------------------------------------------------------------
do $$
declare u uuid := gen_random_uuid(); r jsonb; ref text;
begin
  insert into auth.users (id, email, created_at) values (u, 'door@state.test', now());
  r := public.billing_v2('account_state', jsonb_build_object('user', u));
  perform pg_temp.eq('P15 first call makes the account', r->>'state', 'none');
  perform pg_temp.link_login((select id from billing.accounts where user_id = u), 'sunsynk', 'door', null, '[{"id":990011501}]');
  r := public.billing_v2('start_checkout', jsonb_build_object('user', u, 'plan', 'home', 'interval', 'month', 'plants', ('[' || pg_temp.pid(990011501) || ']')::jsonb));
  ref := public.billing_v2('begin_attempt', jsonb_build_object('invoice', r->>'invoice', 'channel', 'card_page'))->>'reference';
  perform pg_temp.eq('P15 owner of a try', public.billing_v2('attempt_user', jsonb_build_object('reference', ref))->>'user', u::text);
  r := public.billing_v2('apply_payment', jsonb_build_object('reference', ref, 'tx', pg_temp.tx_ok(ref, 'AUTH_door')));
  perform pg_temp.ok('P15 apply answers with the user and first-plan facts', r->>'action' = 'applied' and r->>'user' = u::text
    and r ? 'days_since_plan' and r->'days_since_plan' = 'null'::jsonb);
  perform pg_temp.ok('P15 not callable by signed-in users',
    not has_function_privilege('authenticated', 'public.billing_v2(text, jsonb)', 'execute')
    and not has_function_privilege('anon', 'public.billing_v2(text, jsonb)', 'execute')
    and not has_function_privilege('authenticated', 'billing.apply_payment(text, jsonb, timestamptz)', 'execute'));
  perform pg_temp.ok('P15 the billing function (service_role) may call it',
    has_function_privilege('service_role', 'public.billing_v2(text, jsonb)', 'execute'));
end $$;

-- ===========================================================================
-- Phase 2 review fixes (each block fails without its fix)
-- ===========================================================================
-- a paying account with a saved card; returns its plan's period end
create function pg_temp.member(p_acc uuid, p_name text, p_plant bigint, p_plan text default 'home') returns timestamptz language plpgsql as $$
begin
  perform pg_temp.link(p_acc, p_name, array[p_plant], pg_temp.t(0));
  perform pg_temp.buy(p_acc, p_plan, 'month', array[pg_temp.pid(p_plant)], pg_temp.t(0), 'AUTH_' || p_name);
  return (pg_temp.sub(p_acc)).period_end;
end $$;

-- F1 a renewal that never gets a clear answer still ends on day 15; an open card page holds
--    the retry until Paystack calls it abandoned (phase 3 fix 1); a bank challenge Paystack
--    still calls pending after 24 h stays open (B16), and the job never fails it unasked (fix 2); a late
--    "pending" on a try already settled changes nothing
do $$
declare a uuid := pg_temp.acct('f1a'); b uuid := pg_temp.acct('f1b'); c uuid := pg_temp.acct('f1c'); d uuid := pg_temp.acct('f1d');
        pe timestamptz; ref text; inv uuid;
begin
  pe := pg_temp.member(a, 'f1a', 990020101);
  ref := pg_temp.job(a, pe);                          -- written, no answer yet
  perform billing.run(pe + interval '1 hour');
  perform pg_temp.eq('F1 a written try with its lease over gets time to verify', pg_temp.st(a, pe + interval '1 hour', 'state'), 'active');
  perform pg_temp.answer(ref, 'unknown', pe + interval '1 hour');
  perform pg_temp.eq('F1 unknown day 0: active until the job looks again', pg_temp.st(a, pe + interval '1 day', 'state'), 'active');
  perform billing.run(pe + interval '1 day');
  perform pg_temp.eq('F1 unknown day 0, lease over: the window starts', pg_temp.st(a, pe + interval '1 day', 'state'), 'past_due');
  perform pg_temp.eqt('F1 from the due date', pg_temp.st(a, pe + interval '1 day', 'past_due_since'), pe);
  perform billing.run(pg_temp.cut(pe) + interval '6 hours');
  perform pg_temp.eq('F1 never answered: runs on a day past the cutoff (0248)', (pg_temp.sub(a)).status, 'past_due');
  perform billing.run(pg_temp.cut(pe) + interval '25 hours');
  perform pg_temp.ok('F1 ... then ended on the end of day 15', (pg_temp.sub(a)).status = 'ended' and (pg_temp.sub(a)).ended_at = pg_temp.cut(pe));

  pe := pg_temp.member(b, 'f1b', 990020102);
  ref := pg_temp.job(b, pe, 'fail');
  inv := (billing.pay_now(b, pe + interval '3 days')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe + interval '3 days')->>'reference';
  perform pg_temp.ok('F1 owner''s card page open: no day-3 charge on top of it', pg_temp.job(b, pe + interval '3 days 1 minute') is null);
  perform pg_temp.answer(ref, 'abandoned', pe + interval '3 days 2 hours');
  perform pg_temp.ok('F1 page abandoned: the day-3 retry runs', pg_temp.job(b, pe + interval '3 days 3 hours') is not null);

  pe := pg_temp.member(c, 'f1c', 990020103);
  ref := pg_temp.job(c, pe, 'pending');
  perform billing.run(pe + interval '25 hours');
  perform pg_temp.eq('F1 the job does not fail a pending try unasked', (select status from billing.payment_attempts where reference = ref), 'pending');
  perform pg_temp.ok('F1 ... it is verified instead', billing.run(pe + interval '26 hours')->'verify' ? ref);
  perform pg_temp.answer(ref, 'pending', pe + interval '26 hours');
  -- B16 (Changed): only Paystack's final answer settles it, however long; asked again in an hour
  perform pg_temp.eq('F1 Paystack still says pending after 24 h: still pending (B16)', (select status from billing.payment_attempts where reference = ref), 'pending');
  perform pg_temp.ok('F1 ... asked again in an hour', (select claimed_until = pe + interval '27 hours' from billing.payment_attempts where reference = ref));

  pe := pg_temp.member(d, 'f1d', 990020104);
  ref := pg_temp.job(d, pe, 'not_found');
  perform pg_temp.answer(ref, 'pending', pe + interval '2 minutes');
  perform pg_temp.eq('F1 a late pending on a void try: still active', pg_temp.st(d, pe + interval '3 minutes', 'state'), 'active');
end $$;

-- F2 an upgrade bill with a saved-card charge on its way is not replaced; one with only
--    an open card page is
do $$
declare a uuid := pg_temp.acct('f2'); pe timestamptz; inv uuid; inv2 uuid; ref text;
begin
  perform pg_temp.link(a, 'f2', '{990020201,990020202,990020203}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990020201}'), pg_temp.t(0), 'AUTH_f2');
  inv := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990020201,990020202}'), pg_temp.t(5))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(5))->>'reference';
  inv2 := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990020201,990020202,990020203}'), pg_temp.t(5))->>'invoice')::uuid;
  perform pg_temp.ok('F2 an open card page: the new upgrade replaces it', inv2 <> inv
    and (select status = 'void' from billing.invoices where id = inv)
    and (select status = 'pending' and replaced_at is not null from billing.payment_attempts where reference = ref));
  perform pg_temp.answer(ref, 'abandoned', pg_temp.t(5));                -- the replaced page verified: it cannot pay
  perform billing.begin_attempt(inv2, 'saved_card', pg_temp.t(5));
  perform pg_temp.fails('F2 second upgrade while a charge may still take money',
    format('select billing.upgrade(%L, ''family'', 0, pg_temp.pids(''{990020201,990020202}''), %L)', a, pg_temp.t(5)), 'already in progress');
  perform pg_temp.eq('F2 the charged bill stays open', (select status from billing.invoices where id = inv2), 'open');
end $$;

-- F3 a paid try later reversed: recorded against it, unpaid (past due, Q3)
do $$
declare a uuid := pg_temp.acct('f3'); ref text; r jsonb;
begin
  perform pg_temp.member(a, 'f3', 990020301);
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a);
  r := billing.apply_payment(ref, jsonb_build_object('status', 'reversed', 'reference', ref), pg_temp.t(2));
  perform pg_temp.eq('F3 reversal on the current period: past due', r->>'action', 'past_due');
  perform pg_temp.eq('F3 past due', pg_temp.st(a, pg_temp.t(2), 'state'), 'past_due');
  perform pg_temp.ok('F3 recorded against the try', exists (select 1 from billing.refunds rf join billing.payment_attempts pa on pa.id = rf.attempt
    where pa.reference = ref and rf.reason = 'reversed' and rf.status = 'processed' and pa.status = 'reversed'));
  perform pg_temp.eq('F3 a replay changes nothing',
    billing.apply_payment(ref, jsonb_build_object('status', 'reversed', 'reference', ref), pg_temp.t(3))->>'action', 'again');
end $$;

-- F4 a resolved dispute is final; lost on a plan the clock has ended: owed, end date kept
do $$
declare a uuid := pg_temp.acct('f4'); b uuid := pg_temp.acct('f4b'); ref text; r jsonb; pe timestamptz;
begin
  perform pg_temp.member(a, 'f4', 990020401);
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a);
  r := billing.record_dispute(ref, 'charge.dispute.resolve', 'lost', true, 4900, pg_temp.t(2), 'DSP_1');
  perform pg_temp.eq('F4 lost: past due', r->>'action', 'past_due');
  r := billing.record_dispute(ref, 'charge.dispute.resolve', 'lost', true, 4900, pg_temp.t(3), 'DSP_1');
  perform pg_temp.eq('F4 replay: nothing new', r->>'action', 'again');
  perform pg_temp.ok('F4 owed once', (select count(*) = 1 and sum(amount_minor) = 4900 from billing.invoices where account = a and kind = 'owed'));
  r := billing.record_dispute(ref, 'charge.dispute.remind', 'awaiting-merchant-feedback', false, null, pg_temp.t(4), 'DSP_1');
  perform pg_temp.ok('F4 a later remind does not reopen it', r->>'action' = 'again'
    and not (select dispute_open from billing.payment_attempts where reference = ref));

  pe := pg_temp.member(b, 'f4b', 990020402);
  perform billing.cancel(b, pg_temp.t(1));
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = b);
  r := jsonb_build_object('v', (select version from billing.accounts where id = b));
  r := billing.record_dispute(ref, 'charge.dispute.resolve', 'lost', true, 4900, pe + interval '2 days')
       || jsonb_build_object('v', (r->>'v')::bigint);
  perform pg_temp.ok('F4 owed moves the account version', (select version from billing.accounts where id = b) > (r->>'v')::bigint);
  perform pg_temp.eq('F4 lost after the cancel date: owed', r->>'action', 'owed');
  perform pg_temp.eqt('F4 end date kept', pg_temp.st(b, pe + interval '2 days', 'access_ended_at'), pe);
end $$;

-- F5 a success must name the exact reference
do $$
declare a uuid := pg_temp.acct('f5'); inv uuid; ref text;
begin
  perform pg_temp.link(a, 'f5', '{990020501}', pg_temp.t(0));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990020501}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.fails('F5 success with no reference refused',
    format('select billing.apply_payment(%L, %L, %L)', ref, pg_temp.tx_ok(ref) - 'reference', pg_temp.t(0)), 'does not match');
  perform pg_temp.eq('F5 nothing applied', pg_temp.st(a, pg_temp.t(0), 'state'), 'none');
end $$;

-- F6 a window that starts after the job's clock charges nothing
do $$
declare a uuid := pg_temp.acct('f6'); pe timestamptz;
begin
  pe := pg_temp.member(a, 'f6', 990020601);
  perform pg_temp.job(a, pe, 'fail');
  update billing.subscriptions set past_due_since = pe + interval '2 days' where account = a and status = 'past_due';
  perform pg_temp.eq('F6 no retry day reached yet: no charge', pg_temp.job(a, pe + interval '1 day'), null);
end $$;

-- F7 paid before day 15, answer after the job ended it: applied; a restart after a plan
--    the clock ended but the job did not: accepted
do $$
declare a uuid := pg_temp.acct('f7'); b uuid := pg_temp.acct('f7b'); pe timestamptz; inv uuid; ref text; r jsonb; tx jsonb;
begin
  pe := pg_temp.member(a, 'f7', 990020701);
  perform pg_temp.job(a, pe, 'fail');
  inv := (billing.pay_now(a, pe + interval '14 days')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe + interval '14 days')->>'reference';
  perform billing.run(pg_temp.cut(pe) + interval '6 hours');
  perform pg_temp.eq('F7 the job waits for the page''s answer (0248)', (pg_temp.sub(a)).status, 'past_due');
  perform billing.run(pg_temp.cut(pe) + interval '25 hours');
  perform pg_temp.eq('F7 none a day on: the job ended it at the end of day 15', (pg_temp.sub(a)).status, 'ended');
  tx := pg_temp.tx_ok(ref, 'AUTH_f7') || jsonb_build_object('paid_at', pe + interval '14 days 5 minutes');
  r := billing.apply_payment(ref, tx, pe + interval '17 days');
  perform pg_temp.eq('F7 paid before day 15: applied', r->>'action', 'applied');
  perform pg_temp.eq('F7 active again', pg_temp.st(a, pe + interval '17 days', 'state'), 'active');
  perform pg_temp.ok('F7 same plan row, next period', (pg_temp.sub(a)).period_start = pe and (select count(*) = 1 from billing.subscriptions where account = a));

  pe := pg_temp.member(b, 'f7b', 990020702);
  perform billing.cancel(b, pg_temp.t(1));
  inv := (billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990020702}'), pe + interval '1 day')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe + interval '1 day')->>'reference';
  r := pg_temp.answer(ref, 'ok', pe + interval '1 day');
  perform pg_temp.eq('F7 restart before the job ended the old plan: applied', r->>'action', 'applied');
  perform pg_temp.ok('F7 old plan ended on its cancel date', exists (select 1 from billing.subscriptions where account = b and status = 'ended' and ended_at = pe));
end $$;

-- F8 an upgrade paid after its quoted period ended: refunded
do $$
declare a uuid := pg_temp.acct('f8'); pe timestamptz; inv uuid; ref text; r jsonb;
begin
  perform pg_temp.link(a, 'f8', '{990020801,990020802}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990020801}'), pg_temp.t(0), 'AUTH_f8');
  pe := (pg_temp.sub(a)).period_end;
  inv := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990020801,990020802}'), pe - interval '2 days')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe - interval '2 days')->>'reference';
  r := pg_temp.answer(ref, 'ok', pe + interval '1 hour');
  perform pg_temp.eq('F8 settled after the period: refunded', r->>'reason', 'stale');
end $$;

-- F9 a new card while past due pays the bill, not the R1 check
do $$
declare a uuid := pg_temp.acct('f9'); pe timestamptz;
begin
  pe := pg_temp.member(a, 'f9', 990020901);
  perform pg_temp.job(a, pe, 'fail');
  perform pg_temp.eq('F9 new card pays the renewal', billing.start_card_check(a, pe + interval '1 day')->>'kind', 'renewal');
end $$;

-- F11 a hard decline asks for a new card, once per bill
do $$
declare a uuid := pg_temp.acct('f11'); pe timestamptz; r text;
begin
  pe := pg_temp.member(a, 'f11', 990021101);
  r := pg_temp.job(a, pe, 'hard');
  perform pg_temp.ok('F11 update-card email queued for that bill', (select count(*) = 1 from pg_temp.bo o
    join billing.payment_attempts pa on pa.invoice = o.invoice where pa.reference = r and o.key = 'card_update'));
end $$;

-- F12 the last launch place goes to one checkout; a place is freed when a checkout lapses
do $$
declare a uuid := pg_temp.acct('f12a'); b uuid := pg_temp.acct('f12b'); members int;
begin
  -- other tests' checkouts left open hold places until verified: let them go first
  update billing.payment_attempts set status = 'void' where status in ('created', 'pending', 'unknown')
     and invoice in (select id from billing.invoices where kind = 'purchase' and status = 'open');
  members := (select count(distinct account) from billing.subscriptions where offer = 'launch');
  update billing.offers set max_members = members + 1 where code = 'launch';
  perform pg_temp.link(a, 'f12a', '{990021201}', pg_temp.t(0));
  perform pg_temp.link(b, 'f12b', '{990021202}', pg_temp.t(0));
  perform pg_temp.eq('F12 first checkout: launch price',
    billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990021201}'), pg_temp.t(200))->>'amount_minor', '4900');
  perform pg_temp.eq('F12 second checkout: the place is held',
    billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990021202}'), pg_temp.t(200))->>'amount_minor', '9900');
  perform pg_temp.eq('F12 first checkout lapsed (30 minutes): place free again',
    billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990021202}'), pg_temp.t(200) + interval '2 hours')->>'amount_minor', '4900');
  update billing.offers set max_members = 100 where code = 'launch';
end $$;

-- F12b a test account's launch plan and open checkout hold no place (SOLAR-674)
do $$
declare t uuid := pg_temp.acct('f12bt'); c uuid := pg_temp.acct('f12bc'); a uuid := pg_temp.acct('f12ba'); members int;
begin
  update billing.payment_attempts set status = 'void' where status in ('created', 'pending', 'unknown')
     and invoice in (select id from billing.invoices where kind = 'purchase' and status = 'open');
  insert into private.test_users (user_id) select user_id from billing.accounts where id in (t, c);
  members := (select count(distinct account) from billing.subscriptions where offer = 'launch');
  update billing.offers set max_members = members + 1 where code = 'launch';
  perform pg_temp.link(t, 'f12bt', '{990021211}', pg_temp.t(0));
  perform pg_temp.link(c, 'f12bc', '{990021212}', pg_temp.t(0));
  perform pg_temp.link(a, 'f12ba', '{990021213}', pg_temp.t(0));
  perform pg_temp.pay(t, 'home', 'month', pg_temp.t(100), 'launch');
  -- day 300: F12's checkouts at day 200 still hold their hour there
  perform pg_temp.eq('F12b test account checkout: launch price',
    billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990021212}'), pg_temp.t(300))->>'amount_minor', '4900');
  perform pg_temp.eq('F12b last place still free after a test plan and a test checkout',
    billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990021213}'), pg_temp.t(300))->>'amount_minor', '4900');
  update billing.offers set max_members = 100 where code = 'launch';
end $$;

-- F13 refund events out of order: processed stays processed
do $$
declare a uuid := pg_temp.acct('f13'); inv uuid; ref text; rf uuid;
begin
  perform pg_temp.link(a, 'f13', '{990021301}', pg_temp.t(0));
  inv := (billing.start_card_check(a, pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  rf := (pg_temp.answer(ref, 'ok', pg_temp.t(0))->>'refund')::uuid;
  perform billing.record_refund(rf, null, 'RF_f13', pg_temp.t(0));
  perform billing.record_refund_event(ref, 'processed', 'RF_f13', 100, null, pg_temp.t(1));
  perform billing.record_refund_event(ref, 'pending', 'RF_f13', 100, null, pg_temp.t(2));
  perform pg_temp.eq('F13 late pending after processed', (select status from billing.refunds where id = rf), 'processed');
  -- an event with no refund id is matched on the payment's reference
  update billing.refunds set status = 'pending' where id = rf;
  perform billing.record_refund_event(ref, 'processed', null, 100, null, pg_temp.t(3), 'RFREF_f13');
  perform pg_temp.ok('F13 no id: matched, no second row', (select status = 'processed' from billing.refunds where id = rf)
    and (select count(*) = 1 from billing.refunds where reference = ref));
end $$;

-- F15 a plan the clock ended shows no next plan; a card with no expiry is not "expires first"
do $$
declare a uuid := pg_temp.acct('f15'); pe timestamptz; r jsonb;
begin
  pe := pg_temp.member(a, 'f15', 990021501);
  update billing.payment_methods set exp_month = null, exp_year = null where account = a and active;
  r := billing.account_state(a, pg_temp.t(1));
  perform pg_temp.eq('F15 no expiry: not expiring first', r->>'card_expires_first', 'false');
  perform pg_temp.job(a, pe, 'fail');
  r := billing.account_state(a, pe + interval '16 days');       -- day 15 passed, the job not run
  perform pg_temp.ok('F15 ended by the clock: no next plan or amount', r->>'state' = 'ended' and r->'next_plan' = 'null'::jsonb
    and r->'next_amount_minor' = 'null'::jsonb);
end $$;

-- F18 an open dispute blocks deleting an account that could otherwise go
do $$
declare a uuid := pg_temp.acct('f18'); pe timestamptz; ref text;
begin
  pe := pg_temp.member(a, 'f18', 990021801);
  perform billing.cancel(a, pg_temp.t(1));
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a);
  perform pg_temp.eq('F18 ended, no dispute: may delete', pg_temp.st(a, pe + interval '1 day', 'may_delete'), 'true');
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pe + interval '2 days');
  perform pg_temp.eq('F18 dispute open: may not delete', pg_temp.st(a, pe + interval '2 days', 'may_delete'), 'false');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'won', false, null, pe + interval '3 days');
  perform pg_temp.eq('F18 dispute won: may delete again', pg_temp.st(a, pe + interval '3 days', 'may_delete'), 'true');
end $$;

-- ===========================================================================
-- Phase 3: reading, deleting and history fetches (0246). No network: the poller's
-- and recover's writes are called directly with made-up rows; the clock moves.
-- ===========================================================================
-- the stored inverter-cloud login behind a billing login: since 0283 the same row
create function pg_temp.stored(p_login uuid) returns uuid language sql as $$
  select id from plants.logins where id = p_login
$$;
create function pg_temp.share_login() returns uuid language plpgsql as $$
declare s uuid; u uuid := gen_random_uuid();
begin
  select id into s from plants.logins where kind = 'share';
  if s is null then
    insert into auth.users (id, email, created_at) values (u, 'share@state.test', now());
    insert into plants.logins (user_id, brand, username, status, kind) values (u, 'sunsynk', 'share', 'ok', 'share')
    returning id into s;
  end if;
  update plants.logins set status = 'ok' where id = s and status <> 'ok';
  return s;
end $$;
create function pg_temp.lane_of(p_plant bigint, p_at timestamptz) returns text language sql as $$
  select coalesce((select account_id::text from public.poll_jobs_v2(0, 1, null, p_at) where plant_id = p_plant), '<not read>')
$$;
create function pg_temp.ver(p_plant bigint) returns bigint language sql as $$
  select version from plants.plants where id = p_plant
$$;
-- stored history for a plant, as a guarded write would leave it (the clock here is not now()):
-- an inverter's sample (SOLAR-790 plan 3b: public.agg_minute is no longer written; no day table of
-- raw readings reaches every date asked here)
create function pg_temp.agg(p_plant bigint, p_at timestamptz, p_guarded boolean default true) returns void language sql as $$
  select set_config('billing.guarded', case when p_guarded then 'on' else 'off' end, true);
  insert into public.inverter_history (plant_id, sn, ts, pv_w)
  values (p_plant, 'BT' || p_plant, extract(epoch from date_trunc('minute', p_at))::bigint, 100)
  on conflict do nothing;
  select set_config('billing.guarded', 'off', true);
$$;
-- the plant has history: a reading, a block or an inverter's sample
create function pg_temp.has_agg(p_plant bigint) returns boolean language sql as $$
  select exists (select 1 from public.readings where plant_id = p_plant)
      or exists (select 1 from plants.inverter_5m where plant_id = p_plant)
      or exists (select 1 from public.inverter_history where plant_id = p_plant)
$$;
-- an account's place on a plant's history import (SOLAR-686), in the old fetch's words: queued
-- (not started), running, done, dropped (stopped, or the account left); the step it holds now
create type pg_temp.fetch as (id bigint, status text, drop_reason text, target_s int, fetch_no int, started_at timestamptz,
  days_total int, lane uuid, requested_at timestamptz, step bigint, claim uuid, day_next date, day_floor date, next_at timestamptz);
create function pg_temp.fetch_row(p_acc uuid, p_plant bigint) returns pg_temp.fetch language sql as $$
  select i.id,
         case when i.status = 'stopped' or a.left_at is not null then 'dropped'
              when i.status = 'open' then case when i.started_at is null then 'queued' else 'running' end
              else i.status end,
         case when i.status = 'stopped' or a.left_at is not null then coalesce(i.stop_reason, 'switched_out') end,
         a.pace_s, a.fetch_no, i.started_at,
         (select count(*) from history.days d where d.import = i.id and d.kind = 'minutes')::int,
         i.lane, a.requested_at,
         (select d.id from history.days d where d.import = i.id and d.status = 'queued' and d.claimed_until is not null
           order by d.claimed_until desc, d.id limit 1),
         (select d.claim from history.days d where d.import = i.id and d.status = 'queued' and d.claimed_until is not null
           order by d.claimed_until desc, d.id limit 1),
         (select max(d.day) from history.days d where d.import = i.id and d.status = 'queued' and d.kind = 'minutes'),
         i.floor_day, i.next_at
    from history.import_accounts a join history.imports i on i.id = a.import
   where a.account = p_acc and i.plant = p_plant order by i.id desc limit 1
$$;
-- a handed-out step ends
create function pg_temp.done(f pg_temp.fetch, p_result text, p_at timestamptz) returns jsonb language sql as $$
  select history.step_done('day', f.step, f.claim, p_result, null, p_at)
$$;
-- every queued row of an import done but the newest p_left (to reach its end quickly)
create function pg_temp.skip_to_end(p_import bigint, p_left int, p_at timestamptz) returns void language sql as $$
  update history.days set status = 'done', closed_at = p_at, claim = null, claimed_until = null
   where import = p_import and status = 'queued'
     and id not in (select d.id from history.days d where d.import = p_import and d.status = 'queued'
                     order by d.day desc, (d.kind = 'minutes') desc, d.id limit p_left)
$$;
-- an import finished by hand
create function pg_temp.finish(p_import bigint, p_at timestamptz) returns void language sql as $$
  update history.days set status = 'done', closed_at = p_at, claim = null, claimed_until = null where import = p_import and status = 'queued';
  update history.imports set status = 'done', finished_at = p_at where id = p_import and status = 'open';
$$;
-- the queue's take, with every plant's kWh totals left out: they are a step of their own on the
-- same login, due first, and these blocks test the day walk
create function pg_temp.take(p_at timestamptz) returns jsonb language sql as $$
  delete from history.totals;
  select history.take(0, 1, p_at)
$$;
create function pg_temp.handed(w jsonb, p_plant bigint) returns boolean language sql as $$
  select exists (select 1 from jsonb_array_elements(w) x where (x->>'plant')::bigint = p_plant and x->>'step' = 'day')
$$;
create function pg_temp.alert(p_kind text, p_ref text, p_at timestamptz) returns boolean language sql as $$
  select exists (select 1 from jsonb_array_elements(billing.alerts(p_at)) a where a->>'kind' = p_kind and a->>'ref' = p_ref)
$$;
-- the backlog alert's waiting count for one queue; no alert reads 0
create function pg_temp.waiting(p_ref text, p_at timestamptz) returns int language sql as $$
  select coalesce((select (a->>'waiting')::int from jsonb_array_elements(billing.alerts(p_at)) a
                    where a->>'kind' = 'outbox_backlog' and a->>'ref' = p_ref), 0)
$$;

do $$
begin
  perform pg_temp.ok('R0 the switch row is there (0252)', exists (select 1 from billing.switch_over));
  update billing.switch_over set switched_at = pg_temp.t(0);
  -- earlier blocks queued billing emails and fetches with no stored login behind them: start clean
  update msg.outbox o set status = 'dropped', drop_reason = 'test reset', done_at = now()
   where o.status = 'queued' and o.kind in (select k.key from billing.outbox_kinds k);
  update history.days set status = 'dropped', closed_at = pg_temp.t(0) where status = 'queued';
  update history.imports set status = 'stopped', stop_reason = 'test reset', finished_at = pg_temp.t(0) where status = 'open';
  delete from history.totals;
  perform pg_temp.ok('R0 switched on', billing.is_live());
end $$;

-- SOLAR-765 every refund request takes one claim; what Paystack holds decides a resend
do $$
declare a uuid := pg_temp.acct('rc'); b uuid := pg_temp.acct('rc2'); inv uuid; ref text; rf uuid; c jsonb; t0 timestamptz := pg_temp.t(0); ids uuid[] := '{}'; k int;
begin
  perform pg_temp.link(a, 'rc', '{990076501}', t0);
  for k in 1..7 loop
    inv := (billing.start_card_check(a, t0)->>'invoice')::uuid;
    ref := billing.begin_attempt(inv, 'card_page', t0)->>'reference';
    ids := ids || (pg_temp.answer(ref, 'ok', t0)->>'refund')::uuid;
  end loop;
  update billing.payment_attempts set amount_minor = 4900 where id in (select attempt from billing.refunds where id = any(ids));

  -- 1: one claim at a time
  rf := ids[1];
  c := billing.claim_refund(rf, t0);
  perform pg_temp.ok('RC1 the first claim sends', c->>'try' = '1' and c->>'amount_minor' is null);
  perform pg_temp.ok('RC1 ... no second while it is out', billing.claim_refund(rf, t0 + interval '9 minutes') is null);
  perform pg_temp.ok('RC1 ... and the job does not name it', not (billing.run(t0 + interval '9 minutes')->'refunds' @> jsonb_build_array(jsonb_build_object('refund', rf))));
  -- crashed before its answer was recorded: the next claim asks Paystack
  c := billing.claim_refund(rf, t0 + interval '11 minutes');
  perform pg_temp.ok('RC1 a crash: claimed again, asked first', c->>'try' = '2' and (c->>'ask')::boolean);
  perform billing.record_refund(rf, null, 'RC_late', t0, 1);
  perform pg_temp.eq('RC1 an answer to the old claim changes nothing', (select status || coalesce(provider_refund_id, '-') from billing.refunds where id = rf), 'sending-');
  perform pg_temp.eq('RC1 ... a look-up of the old claim sends nothing', billing.refund_checked(rf, 1, 4900, '[]', t0)::text, '{}');
  perform pg_temp.eq('RC1 it went: nothing to send', billing.refund_checked(rf, 2, 4900, '[{"id":"76501","amount":4900,"status":"pending"}]', t0)::text, '{}');
  perform pg_temp.eq('RC1 ... recorded as sent', (select status || provider_refund_id from billing.refunds where id = rf), 'pending76501');
  perform pg_temp.ok('RC1 ... never claimed again', billing.claim_refund(rf, t0 + interval '30 days') is null);

  -- 2: a lost answer; a failed notice that comes during the claim does not free it
  rf := ids[2]; ref := (select reference from billing.refunds where id = rf);
  perform billing.claim_refund(rf, t0);
  perform billing.record_refund(rf, 'paystack /refund: timed out', null, t0, 1);
  perform pg_temp.ok('RC2 a lost answer is alerted', pg_temp.alert('refund_failed', ref, t0));
  perform pg_temp.ok('RC2 ... waits an hour', billing.claim_refund(rf, t0 + interval '59 minutes') is null);
  perform billing.record_refund_event(ref, 'failed', '76502', 4900, 'x', t0 + interval '1 minute');
  perform pg_temp.ok('RC2 ... its claim holds through a notice', billing.claim_refund(rf, t0 + interval '2 minutes') is null);
  c := billing.claim_refund(rf, t0 + interval '2 hours');
  perform pg_temp.ok('RC2 being sent again is still alerted', pg_temp.alert('refund_failed', ref, t0 + interval '2 hours'));
  perform pg_temp.eq('RC2 only a failed one there: sent whole', billing.refund_checked(rf, 2, 4900, '[{"id":"76502","amount":4900,"status":"failed"}]', t0)->>'send', '4900');
  perform billing.record_refund(rf, null, '76503', t0, 2);
  perform pg_temp.eq('RC2 ... the new one recorded', (select status || provider_refund_id from billing.refunds where id = rf), 'pending76503');

  perform billing.record_refund_event(ref, 'failed', '76502', 4900, 'late', t0);
  perform pg_temp.eq('RC2 a late notice of the failed one is no new refund', (select string_agg(status, ',') from billing.refunds where reference = ref), 'pending');

  -- 3: a part refunded by hand before ours goes: not taken for ours, only the rest is sent
  rf := ids[3]; ref := (select reference from billing.refunds where id = rf);
  perform billing.record_refund_event(ref, 'processed', '76504', 1000, null, t0);
  perform pg_temp.eq('RC3 a part by hand is a row of its own', (select status from billing.refunds where id = rf), 'due');
  c := billing.claim_refund(rf, t0);
  perform pg_temp.ok('RC3 ... Paystack is asked', (c->>'ask')::boolean);
  perform pg_temp.eq('RC3 ... the rest is sent', billing.refund_checked(rf, 1, 4900, '[{"id":"76504","amount":1000,"status":"processed"}]', t0)->>'send', '3900');
  perform billing.record_refund(rf, null, '76505', t0, 1);
  perform billing.record_refund_event(ref, 'processed', '76505', 3900, null, t0);
  perform pg_temp.eq('RC3 ... and done', (select status from billing.refunds where id = rf), 'processed');

  -- 4: it all went back by hand
  rf := ids[4]; ref := (select reference from billing.refunds where id = rf);
  perform billing.record_refund_event(ref, 'processed', '76506', 1000, null, t0);
  perform billing.record_refund_event(ref, 'processed', '76507', 3900, null, t0);
  perform billing.claim_refund(rf, t0);
  perform pg_temp.eq('RC4 all by hand: nothing sent', billing.refund_checked(rf, 1, 4900, '[{"id":"76506","amount":1000,"status":"processed"},{"id":"76507","amount":3900,"status":"processed"}]', t0)::text, '{}');
  perform pg_temp.eq('RC4 ... closed', (select status || last_error from billing.refunds where id = rf), 'processedrefunded by hand');

  -- 4b: all by hand but one still on its way: not closed yet, asked again; a later failure sends that part
  update billing.refunds set status = 'due', tries = 1, claimed_until = null where id = rf;
  perform billing.claim_refund(rf, t0);
  perform billing.refund_checked(rf, 2, 4900, '[{"id":"76506","amount":1000,"status":"processed"},{"id":"76507","amount":3900,"status":"pending"}]', t0);
  perform pg_temp.eq('RC4 a hand refund on its way: ours waits', (select status from billing.refunds where id = rf), 'due');
  perform billing.claim_refund(rf, t0 + interval '2 hours');
  perform pg_temp.eq('RC4 ... it failed: that part is sent', billing.refund_checked(rf, 3, 4900, '[{"id":"76506","amount":1000,"status":"processed"},{"id":"76507","amount":3900,"status":"failed"}]', t0)->>'send', '3900');
  -- 4c: a late "pending" notice does not end a send under way
  perform billing.record_refund_event(ref, 'pending', null, 3900, null, t0, 'RFREF_rc4');
  perform pg_temp.eq('RC4 a late pending notice: still being sent', (select status from billing.refunds where id = rf), 'sending');

  -- 5: needs attention at Paystack: never sent again, still alerted
  rf := ids[5]; ref := (select reference from billing.refunds where id = rf);
  perform billing.claim_refund(rf, t0);
  perform billing.record_refund(rf, null, '76508', t0, 1);
  perform billing.record_refund_event(ref, 'needs-attention', '76508', 4900, null, t0);
  perform billing.claim_refund(rf, t0 + interval '1 day');
  perform pg_temp.eq('RC5 needs attention: not sent again', billing.refund_checked(rf, 2, 4900, '[{"id":"76508","amount":4900,"status":"needs-attention"}]', t0)::text, '{}');
  perform pg_temp.ok('RC5 ... still alerted', pg_temp.alert('refund_failed', ref, t0));

  update billing.refunds set status = 'sending', tries = 3 where id = rf;
  perform billing.refund_checked(rf, 3, 4900, '[{"id":"1","amount":1000,"status":"needs-attention"},{"id":"2","amount":3900,"status":"processed"}]', t0);
  perform pg_temp.eq('RC5 a part that needs attention keeps it open', (select status from billing.refunds where id = rf), 'failed');

  -- 6: the notice that it failed comes before Paystack's answer is recorded
  rf := ids[6]; ref := (select reference from billing.refunds where id = rf);
  perform billing.claim_refund(rf, t0);
  perform billing.record_refund_event(ref, 'failed', null, 4900, 'x', t0, 'RFREF_rc6');   -- no id, only its reference
  perform billing.record_refund(rf, null, '76509', t0, 1);
  perform pg_temp.eq('RC6 the failure stands', (select status from billing.refunds where id = rf), 'failed');
  perform pg_temp.ok('RC6 ... and it is sent again', (billing.claim_refund(rf, t0 + interval '11 minutes')->>'ask')::boolean);

  -- a wrong sum taken: a part by hand is not taken for ours, nor does it close it
  update billing.refunds set status = 'due', tries = 0, reason = 'wrong_amount', provider_refund_id = null, claimed_until = null where id = rf;
  perform billing.record_refund_event(ref, 'processed', '76510', 4900, null, t0);
  perform pg_temp.ok('RC6 wrong sum: a hand refund leaves ours owed', (select status = 'due' from billing.refunds where id = rf)
    and (billing.claim_refund(rf, t0 + interval '1 hour')->>'ask')::boolean);

  -- 7: never sent (the function stopped first): the job names it, and a day on it is alerted
  rf := ids[7]; ref := (select reference from billing.refunds where id = rf);
  perform pg_temp.ok('RC7 the job names one never sent', billing.run(t0 + interval '1 minute')->'refunds' @> jsonb_build_array(jsonb_build_object('refund', rf)));
  perform pg_temp.ok('RC7 ... naming claims nothing', (select status = 'due' and tries = 0 from billing.refunds where id = rf));
  perform pg_temp.ok('RC7 ... not alerted within the day', not pg_temp.alert('refund_failed', ref, t0 + interval '25 hours'));
  perform pg_temp.ok('RC7 ... alerted after it', pg_temp.alert('refund_failed', ref, t0 + interval '27 hours'));
  perform pg_temp.ok('RC service role''s door only', not has_function_privilege('authenticated', 'billing.claim_refund(uuid, timestamptz)', 'execute')
    and not has_function_privilege('authenticated', 'billing.refund_checked(uuid, integer, bigint, jsonb, timestamptz)', 'execute'));
end $$;

-- ---------------------------------------------------------------------------
-- R1 read_now through two logins and a share claim; a broken login
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('r1'); l1 uuid; l2 uuid; sh uuid := pg_temp.share_login(); n int;
begin
  l1 := pg_temp.link(a, 'r1a', '{990030101,990030102}', pg_temp.t(0));
  perform pg_temp.stored(l1);
  perform pg_temp.choose(a, pg_temp.pids('{990030101,990030102}'), pg_temp.t(0));
  perform pg_temp.pay(a, 'family', 'month', pg_temp.t(0.5));
  l2 := pg_temp.link(a, 'r1b', '{990030102}', pg_temp.t(0.6));
  perform pg_temp.stored(l2);
  perform pg_temp.pid(990030103);
  insert into plants.claims (plant, account, claimed_at) values (pg_temp.pid(990030103), a, pg_temp.t(0.6));
  perform pg_temp.choose(a, pg_temp.pids('{990030101,990030102,990030103}'), pg_temp.t(0.7));

  select count(*) into n from public.poll_jobs_v2(0, 1, null, pg_temp.t(1)) where plant_id = pg_temp.pid(990030102);
  perform pg_temp.eq('R1 plant on two logins read once', n::text, '1');
  perform pg_temp.eq('R1 through the earlier login', pg_temp.lane_of(pg_temp.pid(990030102), pg_temp.t(1)), l1::text);
  perform pg_temp.eq('R1 share claim read through the share login', pg_temp.lane_of(pg_temp.pid(990030103), pg_temp.t(1)), sh::text);
  perform pg_temp.ok('R1 job carries the plant version', (select plant_version = pg_temp.ver(pg_temp.pid(990030101))
    from public.poll_jobs_v2(0, 1, null, pg_temp.t(1)) where plant_id = pg_temp.pid(990030101)));
  select count(*) into n from public.poll_jobs_v2(0, 2, null, pg_temp.t(1)) where plant_id = pg_temp.pid(990030101);
  select n + count(*) into n from public.poll_jobs_v2(1, 2, null, pg_temp.t(1)) where plant_id = pg_temp.pid(990030101);
  perform pg_temp.eq('R1 in exactly one shard', n::text, '1');
  perform pg_temp.eq('R1 one account only', (select count(*)::text from public.poll_jobs_v2(0, 1, l2, pg_temp.t(1))), '0');

  -- l1 breaks: the shared plant moves to l2, the other is not read, history kept
  perform pg_temp.agg(pg_temp.pid(990030101), pg_temp.t(1));
  n := pg_temp.ver(pg_temp.pid(990030101));
  update plants.logins set status = 'needs_reconnect' where id = l1;
  perform pg_temp.eq('R1 broken login is one row', (select status from plants.logins where id = l1), 'needs_reconnect');
  perform pg_temp.ok('R1 its plants'' versions moved', pg_temp.ver(pg_temp.pid(990030101)) = n + 1);
  perform pg_temp.eq('R1 shared plant now through the other login', pg_temp.lane_of(pg_temp.pid(990030102), pg_temp.t(1)), l2::text);
  perform pg_temp.eq('R1 broken login: not read', pg_temp.lane_of(pg_temp.pid(990030101), pg_temp.t(1)), '<not read>');
  perform pg_temp.eq('R1 broken login: protected', pg_temp.ps(pg_temp.pid(990030101), pg_temp.t(1), 'protected'), 'true');
  perform billing.delete_due(pg_temp.t(1));
  perform pg_temp.ok('R1 broken login: history kept by the delete job', pg_temp.has_agg(pg_temp.pid(990030101)));
  perform pg_temp.ok('R1 status change logged', exists (select 1 from billing.account_events where account = a and kind = 'login_status'));
  update plants.logins set status = 'ok' where id = l1;
  perform pg_temp.eq('R1 fixed: read again', pg_temp.lane_of(pg_temp.pid(990030101), pg_temp.t(1)), l1::text);
  update plants.logins set status = 'disabled' where id = l1;
  perform pg_temp.eq('R1 disabled is not a broken login', (select status from plants.logins where id = l1), 'disabled');
  update plants.logins set status = 'ok' where id = l1;
end $$;

-- ---------------------------------------------------------------------------
-- R2 a switch during a fetch writes nothing; the switched-out request is dropped
-- ---------------------------------------------------------------------------
do $$
declare b uuid := pg_temp.acct('r2'); l uuid; v bigint; r jsonb;
begin
  l := pg_temp.link(b, 'r2', '{990030201,990030202}', pg_temp.t(0));
  perform pg_temp.stored(l);
  perform pg_temp.choose(b, pg_temp.pids('{990030201}'), pg_temp.t(0));
  v := pg_temp.ver(pg_temp.pid(990030201));
  perform pg_temp.eq('R2 first plant queued for history', (pg_temp.fetch_row(b, pg_temp.pid(990030201))).status, 'queued');
  perform pg_temp.choose(b, pg_temp.pids('{990030202}'), pg_temp.t(0.5));      -- switched while the minute was read
  r := public.poll_commit_v2(jsonb_build_object(pg_temp.pid(990030201)::text, v), l, extract(epoch from pg_temp.t(0.5))::bigint,
         jsonb_build_array(jsonb_build_object('plant_id', pg_temp.pid(990030201), 'ts', extract(epoch from pg_temp.t(0.5))::bigint, 'sn', 'R2A', 'carried', false, 'pv_w', 5)),
         '[]', '[]', '[]', '[]', null, null, pg_temp.t(0.5));
  perform pg_temp.eq('R2 poll write refused', r->>'refused', ('[' || pg_temp.pid(990030201) || ']'));
  perform pg_temp.ok('R2 nothing written', not pg_temp.has_agg(pg_temp.pid(990030201)));
  perform pg_temp.fails('R2 history write refused',
    format('select public.q_insert_inverter_history_v2(pg_temp.pid(990030201), %s, %L, %L, %L)', v, 'SN1',
           jsonb_build_array(jsonb_build_object('ts', extract(epoch from pg_temp.t(-3))::bigint, 'pv', 1)), pg_temp.t(0.5)),
    'is not read now');
  perform pg_temp.fails('R2 a write with no version is refused',
    format('select public.q_insert_inverter_history_v2(pg_temp.pid(990030202), null, %L, %L, %L)', 'SN1', '[]', pg_temp.t(0.5)), 'is not read now');
  perform pg_temp.eq('R2 switched-out request dropped', (pg_temp.fetch_row(b, pg_temp.pid(990030201))).drop_reason, 'switched_out');
  perform pg_temp.eq('R2 new plant queued', (pg_temp.fetch_row(b, pg_temp.pid(990030202))).status, 'queued');
  r := public.poll_commit_v2(jsonb_build_object(pg_temp.pid(990030202)::text, pg_temp.ver(pg_temp.pid(990030202))), l, extract(epoch from pg_temp.t(0.6))::bigint,
         jsonb_build_array(jsonb_build_object('plant_id', pg_temp.pid(990030202), 'ts', extract(epoch from pg_temp.t(0.6))::bigint, 'sn', 'R2B', 'carried', false, 'pv_w', 5)),
         '[]', '[]', '[]', '[]', 'tok', 1, pg_temp.t(0.6));
  perform pg_temp.ok('R2 the plant read now is written', r->'refused' = '[]'::jsonb and pg_temp.has_agg(pg_temp.pid(990030202)));
  perform pg_temp.eq('R2 token saved', (select access_token from plants.logins where id = l), 'tok');
end $$;

-- ---------------------------------------------------------------------------
-- R3 the delete job: waits for a pending payment, then deletes; purge then new readings;
--    a restart fetches the kept plant again; the win-back event
-- ---------------------------------------------------------------------------
do $$
declare c uuid := pg_temp.acct('r3'); l uuid; inv uuid; ref text; r jsonb; v bigint; uid uuid;
begin
  l := pg_temp.link(c, 'r3', '{990030301}', pg_temp.t(0));
  perform pg_temp.stored(l);
  perform pg_temp.choose(c, pg_temp.pids('{990030301}'), pg_temp.t(0));
  perform pg_temp.agg(pg_temp.pid(990030301), pg_temp.t(1));
  perform pg_temp.eqt('R3 week over unpaid: deleted 30 days after', pg_temp.ps(pg_temp.pid(990030301), pg_temp.t(8), 'delete_at'), pg_temp.t(37));
  r := billing.delete_due(pg_temp.t(36));
  perform pg_temp.ok('R3 not before its date', pg_temp.has_agg(pg_temp.pid(990030301)));

  inv := (billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990030301}'), pg_temp.t(37.5))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(37.5))->>'reference';
  r := billing.delete_due(pg_temp.t(38));
  perform pg_temp.eq('R3 held while a payment is pending', r->>'held', ('[' || pg_temp.pid(990030301) || ']'));
  perform pg_temp.ok('R3 history still there', pg_temp.has_agg(pg_temp.pid(990030301)));
  perform pg_temp.ok('R3 held plant is not an alert', not pg_temp.alert('history_unprotected', pg_temp.pid(990030301)::text, pg_temp.t(38)));
  perform pg_temp.ok('R3 try pending over an hour: alert', pg_temp.alert('attempt_pending', ref, pg_temp.t(38)));
  perform pg_temp.ok('R3 history past its date, no hold: alert', pg_temp.alert('history_unprotected', pg_temp.pid(990030301)::text, pg_temp.t(39)));
  v := pg_temp.ver(pg_temp.pid(990030301));
  r := billing.delete_due(pg_temp.t(39));
  perform pg_temp.eq('R3 deleted once the hold is over 24 hours', r->>'deleted', ('[' || pg_temp.pid(990030301) || ']'));
  perform pg_temp.ok('R3 readings gone', not pg_temp.has_agg(pg_temp.pid(990030301)));
  perform pg_temp.eqt('R3 purge recorded', (pg_temp.purged(pg_temp.pid(990030301))::text), pg_temp.t(39));
  perform pg_temp.ok('R3 version moved', pg_temp.ver(pg_temp.pid(990030301)) = v + 1);
  perform pg_temp.eq('R3 purged: no kept-until', pg_temp.ps(pg_temp.pid(990030301), pg_temp.t(39), 'delete_at'), null);
  perform pg_temp.ok('R3 no alert after the delete', not pg_temp.alert('history_unprotected', pg_temp.pid(990030301)::text, pg_temp.t(39)));
  r := billing.delete_due(pg_temp.t(40));
  perform pg_temp.ok('R3 a purged plant is skipped', not (r->'deleted') @> ('[' || pg_temp.pid(990030301) || ']')::jsonb);
  perform pg_temp.ok('R3 heartbeat written', (select last_run_at from billing.job_heartbeats where job = 'delete') = pg_temp.t(40));

  -- the late payment lands: the plan restarts, the kept plant is fetched again
  uid := (select user_id from billing.accounts where id = c);
  -- one sent before the switch
  set local session_replication_role = replica;
  insert into public.email_queue (user_id, kind, key, due_at) values (uid, 'winback', 'winback:state-test:' || uid, pg_temp.t(37));
  set local session_replication_role = origin;
  update public.email_queue set status = 'sent', sent_at = pg_temp.t(37) where key = 'winback:state-test:' || uid;
  r := pg_temp.answer(ref, 'ok', pg_temp.t(40));
  perform pg_temp.eq('R3 payment applied', r->>'action', 'applied');
  perform pg_temp.ok('R3 restart: history asked for again', (select f.status = 'queued' and f.requested_at = pg_temp.t(40)
    from pg_temp.fetch_row(c, pg_temp.pid(990030301)) f));
  perform pg_temp.ok('R3 win-back return found', (billing.winback_return(ref)->>'user')::uuid = uid
    and (billing.winback_return(ref)->>'days')::int = 3);
  r := public.billing_jobs('winback', jsonb_build_object('reference', ref));
  perform pg_temp.ok('R3 win-back through the door', r ? 'email_id');
  perform pg_temp.ok('R3 the old public.winback_return reads the new tables', (select w.user_id = uid and w.days = 3
    from public.winback_return(ref) w));

  perform public.q_insert_inverter_history_v2(pg_temp.pid(990030301), pg_temp.ver(pg_temp.pid(990030301)), 'SN1',
    jsonb_build_array(jsonb_build_object('ts', extract(epoch from date_trunc('minute', pg_temp.t(39.5)))::bigint, 'pv', 7)),
    pg_temp.t(40));
  perform pg_temp.ok('R3 new readings written', pg_temp.has_agg(pg_temp.pid(990030301)));
  perform pg_temp.eq('R3 the restart cleared the purge (phase 3 fix 20: not the readings)', (pg_temp.purged(pg_temp.pid(990030301))::text), null);
  perform pg_temp.eq('R3 a whole past day is missing for the history queue',
    (select count(*)::text from plants.inverter_5m a, (select public.day_start_epoch_tz((now() at time zone 'Africa/Johannesburg')::date - 3, 'Africa/Johannesburg') as lo) b
      where a.plant_id = pg_temp.pid(990030301) and a.ts >= b.lo and a.ts < b.lo + 86400 and a.covered_s > 0), '0');
end $$;

-- ---------------------------------------------------------------------------
-- R4 fetch speed: fetches 1-3 normal, then twice as long each time, capped at 24 h;
--    a fetch drops out of the count after 7 days; slowed by the wait between days
-- ---------------------------------------------------------------------------
do $$
declare d uuid := pg_temp.acct('r4'); l uuid; i int; got text := ''; f pg_temp.fetch; w jsonb; s jsonb; gone uuid;
begin
  l := pg_temp.link(d, 'r4', '{990030401,990030402,990030403,990030404,990030405,990030406,990030407,990030408}', pg_temp.t(0));
  perform pg_temp.stored(l);
  perform pg_temp.pay(d, 'home', 'month', pg_temp.t(0));
  for i in 1..7 loop
    perform pg_temp.choose(d, array[pg_temp.pid(990030400 + i)]::bigint[], pg_temp.t(i * 0.1));
    got := got || (pg_temp.fetch_row(d, pg_temp.pid(990030400 + i))).target_s || ' ';
  end loop;
  -- the first choice after the login was linked is not a switch: not counted
  perform pg_temp.eq('R4 targets for choices 1-7', got, '0 0 0 0 1200 2400 4800 ');
  perform pg_temp.eq('R4 first choice after the link not counted', (select (after->>'counted') from billing.account_events
    where account = d and kind = 'history_fetch' order by id limit 1), 'false');
  perform pg_temp.eq('R4 fetch number logged', (select max((after->>'fetch_no')::int)::text from billing.account_events
    where account = d and kind = 'history_fetch'), '6');
  perform pg_temp.ok('R4 seven switches in a week: alert', pg_temp.alert('many_switches', d::text, pg_temp.t(1)));
  perform pg_temp.ok('R4 not after the week', not pg_temp.alert('many_switches', d::text, pg_temp.t(8)));
  -- SOLAR-847: seven switches on an account deleted since: nobody to act on, no alert; before
  -- its delete it still raised one
  gone := gen_random_uuid();
  for i in 1..7 loop
    insert into billing.account_events (account, at, actor, kind, before, after)
    values (gone, pg_temp.t(0.1 * i), 'owner', 'set_chosen_plants', jsonb_build_object('plants', jsonb_build_array(i)),
            jsonb_build_object('plants', jsonb_build_array(i + 1)));
  end loop;
  perform pg_temp.ok('R4 seven switches, not deleted: alert', pg_temp.alert('many_switches', gone::text, pg_temp.t(0.8)));
  insert into billing.account_events (account, at, actor, kind) values (gone, pg_temp.t(0.9), 'owner', 'delete_account');
  perform pg_temp.ok('R4 deleted since: no alert', not pg_temp.alert('many_switches', gone::text, pg_temp.t(1)));
  perform pg_temp.ok('R4 before its delete: still an alert', pg_temp.alert('many_switches', gone::text, pg_temp.t(0.8)));
  -- 7 days after the 4th (t 0.4): fetches at 0.5, 0.6, 0.7 still count, so this is the 4th
  perform pg_temp.choose(d, pg_temp.pids('{990030408}'), pg_temp.t(7.4));
  perform pg_temp.eq('R4 older fetches dropped out of the count', (pg_temp.fetch_row(d, pg_temp.pid(990030408))).fetch_no::text, '4');
  perform pg_temp.eq('R4 so it is 20 minutes again', (pg_temp.fetch_row(d, pg_temp.pid(990030408))).target_s::text, '1200');
  -- the 1200 s import starts at once and spreads over its rows (60 days, one day step each: SOLAR-790);
  -- its kWh totals are a step of their own on the same login, left out here
  delete from history.totals where plant = pg_temp.pid(990030408);
  w := pg_temp.take(pg_temp.t(7.4));
  f := pg_temp.fetch_row(d, pg_temp.pid(990030408));
  perform pg_temp.ok('R4 started at once', f.status = 'running' and f.started_at = pg_temp.t(7.4) and f.days_total = 60);
  perform pg_temp.ok('R4 handed out with its login and version', exists (select 1 from jsonb_array_elements(w) x
    where (x->>'plant')::bigint = pg_temp.pid(990030408) and x->'login'->>'id' = l::text
      and (x->>'version')::bigint = pg_temp.ver(pg_temp.pid(990030408))));
  perform pg_temp.eq('R4 newest day first, minutes first', (select x->>'day' || ' ' || (x->>'kind') from jsonb_array_elements(w) x
    where (x->>'plant')::bigint = pg_temp.pid(990030408)), f.day_next || ' minutes');
  s := pg_temp.done(f, 'ok', pg_temp.t(7.4) + interval '5 seconds');
  -- 60 rows on 59 gaps: 1200 s / 59 after the start (phase 3 fix 17)
  perform pg_temp.eqt('R4 the next row waits a 59th of the target', (pg_temp.fetch_row(d, pg_temp.pid(990030408))).next_at::text,
    pg_temp.t(7.4) + make_interval(secs => 1200.0 / 59));
  -- slowed: nothing for it until then, and the claim is let go
  w := pg_temp.take(pg_temp.t(7.4) + interval '6 seconds');
  perform pg_temp.ok('R4 a slowed import: nothing handed out before its time', not pg_temp.handed(w, pg_temp.pid(990030408)));
  w := pg_temp.take(pg_temp.t(7.4) + interval '21 seconds');
  perform pg_temp.ok('R4 ... and its next row when due', pg_temp.handed(w, pg_temp.pid(990030408)));
  -- the earliest finish: the last row starts no earlier than the target after the start
  f := pg_temp.fetch_row(d, pg_temp.pid(990030408));
  perform pg_temp.skip_to_end(f.id, 2, pg_temp.t(7.41));
  f := pg_temp.fetch_row(d, pg_temp.pid(990030408));
  s := pg_temp.done(f, 'ok', pg_temp.t(7.4) + interval '30 seconds');
  perform pg_temp.ok('R4 the last row starts at the target or later (fix 17)',
    (pg_temp.fetch_row(d, pg_temp.pid(990030408))).next_at >= f.started_at + make_interval(secs => f.target_s));
  -- the cap: eleven fetches in a day
  for i in 1..11 loop
    perform pg_temp.choose(d, array[pg_temp.pid(990030401 + (i % 2))]::bigint[], pg_temp.t(20 + i * 0.01));
  end loop;
  perform pg_temp.eq('R4 capped at 24 h', (select a.pace_s::text from history.import_accounts a where a.account = d
    order by a.requested_at desc, a.import desc limit 1), '86400');
end $$;

-- ---------------------------------------------------------------------------
-- R5 the queue: one fetch per login at a time; turns per account on the share login;
--    429 backs the login off; a finished walk is done
-- ---------------------------------------------------------------------------
do $$
declare e1 uuid := pg_temp.acct('r5a'); e2 uuid := pg_temp.acct('r5b'); sh uuid := pg_temp.share_login();
        w jsonb; f pg_temp.fetch; s jsonb; n int;
begin
  -- R1's claim import holds the share login since R4's take: finish it
  perform pg_temp.finish(i.id, pg_temp.t(0)) from history.imports i where i.lane = sh and i.status = 'open';
  perform pg_temp.pid(990030501); perform pg_temp.pid(990030502); perform pg_temp.pid(990030503);
  insert into plants.claims (plant, account, claimed_at) values (pg_temp.pid(990030501), e1, pg_temp.t(0)),
    (pg_temp.pid(990030502), e1, pg_temp.t(0)), (pg_temp.pid(990030503), e2, pg_temp.t(0));
  perform pg_temp.choose(e1, pg_temp.pids('{990030501,990030502}'), pg_temp.t(0));
  perform pg_temp.choose(e2, pg_temp.pids('{990030503}'), pg_temp.t(0.001));
  w := pg_temp.take(pg_temp.t(0.01));
  select count(*) into n from history.imports where lane = sh and status = 'open' and started_at is not null;
  perform pg_temp.eq('R5 one import at a time on the share login', n::text, '1');
  perform pg_temp.eq('R5 first asked, first started', (pg_temp.fetch_row(e1, pg_temp.pid(990030501))).status, 'running');
  perform pg_temp.finish((pg_temp.fetch_row(e1, pg_temp.pid(990030501))).id, pg_temp.t(0.02));
  w := pg_temp.take(pg_temp.t(0.02));
  perform pg_temp.eq('R5 the other account takes its turn', (pg_temp.fetch_row(e2, pg_temp.pid(990030503))).status, 'running');
  perform pg_temp.eq('R5 the first account waits', (pg_temp.fetch_row(e1, pg_temp.pid(990030502))).status, 'queued');

  f := pg_temp.fetch_row(e2, pg_temp.pid(990030503));
  s := pg_temp.done(f, 'throttled', pg_temp.t(0.02) + interval '10 seconds');   -- inside its 90 s claim
  perform pg_temp.eq('R5 429: backed off a minute', (select backoff_s::text from history.lanes where lane = sh), '60');
  perform pg_temp.eq('R5 ... no try spent', (select tries::text from history.days where id = f.step), '0');
  w := pg_temp.take(pg_temp.t(0.02) + interval '40 seconds');
  perform pg_temp.ok('R5 nothing handed out on a backed-off login', not pg_temp.handed(w, pg_temp.pid(990030503)));
  w := pg_temp.take(pg_temp.t(0.02) + interval '71 seconds');
  f := pg_temp.fetch_row(e2, pg_temp.pid(990030503));
  s := pg_temp.done(f, 'throttled', pg_temp.t(0.02) + interval '72 seconds');
  perform pg_temp.eq('R5 429 again: twice as long', (select backoff_s::text from history.lanes where lane = sh), '120');
  -- the walk ends at its floor
  perform pg_temp.skip_to_end(f.id, 1, pg_temp.t(0.09));
  w := pg_temp.take(pg_temp.t(0.1));
  f := pg_temp.fetch_row(e2, pg_temp.pid(990030503));
  s := pg_temp.done(f, 'ok', pg_temp.t(0.1));
  perform pg_temp.eq('R5 last day walked: done', (pg_temp.fetch_row(e2, pg_temp.pid(990030503))).status, 'done');
  perform pg_temp.ok('R5 a good answer clears the back-off', (select backoff_s = 0 from history.lanes where lane = sh));
  w := pg_temp.take(pg_temp.t(0.11));
  perform pg_temp.eq('R5 then the first account again', (pg_temp.fetch_row(e1, pg_temp.pid(990030502))).status, 'running');
  -- switched out while running: dropped
  perform pg_temp.choose(e1, pg_temp.pids('{990030501}'), pg_temp.t(0.12));
  perform pg_temp.eq('R5 switched out: dropped', (pg_temp.fetch_row(e1, pg_temp.pid(990030502))).drop_reason, 'switched_out');
  -- the share login breaks while a request waits: it waits, it is not dropped
  perform pg_temp.choose(e1, pg_temp.pids('{990030501,990030502}'), pg_temp.t(0.125));
  update plants.logins set status = 'needs_reconnect' where id = sh;
  w := pg_temp.take(pg_temp.t(0.13));
  f := pg_temp.fetch_row(e1, pg_temp.pid(990030502));
  perform pg_temp.eq('R5 share login down: the new request waits', f.status, 'queued');
  perform pg_temp.ok('R5 nothing handed out without a working login', not pg_temp.handed(w, pg_temp.pid(990030502)));
  update plants.logins set status = 'ok' where id = sh;
end $$;

-- ---------------------------------------------------------------------------
-- R6 the poller's plant list; the alert list; heartbeats; the door's rights
-- ---------------------------------------------------------------------------
do $$
declare g uuid := pg_temp.acct('r6'); l uuid; r jsonb; v bigint; w int; w0 int; u uuid;
begin
  l := pg_temp.link(g, 'r6', '{990030601,990030602}', pg_temp.t(0));
  perform pg_temp.choose(g, pg_temp.pids('{990030601,990030602}'), pg_temp.t(0));
  r := plants.list_seen(l, '[{"id":990030601},{"id":990030603,"name":"New"}]', pg_temp.t(0.5));
  perform pg_temp.eq('R6 new plant on the login added', r->>'new', ('[' || pg_temp.pid(990030603) || ']'));
  perform pg_temp.eq('R6 missing once: not gone yet', r->>'gone', '[]');
  v := pg_temp.ver(pg_temp.pid(990030602));
  r := plants.list_seen(l, '[{"id":990030601},{"id":990030603}]', pg_temp.t(0.5) + interval '1 hour');
  perform pg_temp.eq('R6 missing twice an hour apart: gone', r->>'gone', ('[' || pg_temp.pid(990030602) || ']'));
  perform pg_temp.ok('R6 gone plant''s version moved', pg_temp.ver(pg_temp.pid(990030602)) = v + 1);
  perform pg_temp.eq('R6 gone plant not read', pg_temp.pp(g, pg_temp.t(1), pg_temp.pid(990030602), 'read_now'), 'false');
  perform pg_temp.eq('R6 new plant waits to be chosen', pg_temp.pp(g, pg_temp.t(1), pg_temp.pid(990030603), 'chosen'), 'false');
  perform pg_temp.eq('R6 unknown login: nothing', plants.list_seen(gen_random_uuid(), '[]', pg_temp.t(1))::text, null);

  insert into billing.refunds (reference, reason, status, tries, last_error, created_at, updated_at)
  values ('R6-REF', 'stale', 'failed', 3, 'boom', pg_temp.t(1), pg_temp.t(1));
  w := pg_temp.waiting('msg_email', pg_temp.t(2));
  perform billing.outbox_put(g, 'receipt', null, null, 'r6-late', pg_temp.t(0), null, pg_temp.t(0));
  perform pg_temp.ok('R6 failed refund: alert', pg_temp.alert('refund_failed', 'R6-REF', pg_temp.t(2)));
  perform pg_temp.eq('R6 a billing email waiting over an hour: one more in the one queue''s alert (SOLAR-682)',
    pg_temp.waiting('msg_email', pg_temp.t(2))::text, (w + 1)::text);
  perform pg_temp.ok('R6 no billing outbox alert of its own', not pg_temp.alert('outbox_backlog', 'billing_outbox', pg_temp.t(2)));
  update msg.outbox o set status = 'dropped', drop_reason = 'test reset', done_at = now()
    from public.email_queue q where q.id = o.event_id and q.key = 'r6-late';
  -- emails wait in msg.outbox (0272): a "down" an hour late counts, its "back" waits for it
  u := (select user_id from billing.accounts where id = g);
  w := pg_temp.waiting('msg_email', pg_temp.t(2));
  w0 := pg_temp.waiting('msg_email', pg_temp.t(0) + interval '59 minutes');
  insert into public.email_queue (user_id, kind, key, due_at) values (u, 'grid_down', 'r6:down', pg_temp.t(0)) returning id into v;
  insert into public.email_queue (user_id, kind, key, pair_key, due_at) values (u, 'grid_back', 'r6:back', 'r6:down', pg_temp.t(0));
  perform pg_temp.eq('R6 an email an hour late in the outbox: one more in the alert',
    pg_temp.waiting('msg_email', pg_temp.t(2))::text, (w + 1)::text);
  perform pg_temp.eq('R6 an email due under an hour ago: not in the alert',
    pg_temp.waiting('msg_email', pg_temp.t(0) + interval '59 minutes')::text, w0::text);
  update msg.outbox set not_before = pg_temp.t(2) - interval '10 minutes' where dedupe_key = v || ':email';
  perform pg_temp.eq('R6 a retry moves the next try on: still late from its due time',
    pg_temp.waiting('msg_email', pg_temp.t(2))::text, (w + 1)::text);
  update msg.outbox set status = 'sent', done_at = pg_temp.t(1) where dedupe_key = v || ':email';
  perform pg_temp.eq('R6 down sent: it leaves the alert, its late back joins',
    pg_temp.waiting('msg_email', pg_temp.t(2))::text, (w + 1)::text);
  update msg.outbox o set status = 'sent', done_at = pg_temp.t(1)
    from public.email_queue q where q.id = o.event_id and q.key = 'r6:back' and o.channel = 'email';
  perform pg_temp.eq('R6 both sent: none in the alert', pg_temp.waiting('msg_email', pg_temp.t(2))::text, w::text);
  insert into public.email_queue (user_id, kind, key, due_at) values (u, 'r6_no_route', 'r6:old', pg_temp.t(0));
  perform pg_temp.eq('R6 a queued row on the old email table: no alert reads it',
    pg_temp.waiting('email_queue', pg_temp.t(2))::text, '0');
  perform pg_temp.ok('R6 billing run never seen: quiet after 26 h', pg_temp.alert('job_quiet', 'billing-run', pg_temp.t(2)));
  perform public.billing_jobs('heartbeat', jsonb_build_object('job', 'billing-run', 'result', '{}'::jsonb));
  perform pg_temp.ok('R6 heartbeat through the door', exists (select 1 from billing.job_heartbeats where job = 'billing-run'));
  perform pg_temp.ok('R6 history job quiet 10 min after its last run', pg_temp.alert('job_quiet', 'history', pg_temp.t(1)));
  perform pg_temp.ok('R6 alerts through the door', jsonb_typeof(public.billing_jobs('alerts')) = 'array');
  perform pg_temp.fails('R6 unknown command refused', 'select public.billing_jobs(''alertz'')', 'unknown billing_jobs command');
  -- a write outside the guarded functions lands only on a plant read now
  perform pg_temp.agg(pg_temp.pid(990030699), now(), false);
  perform pg_temp.ok('R6 unguarded write to a plant nobody reads dropped', not pg_temp.has_agg(pg_temp.pid(990030699)));
  perform pg_temp.ok('R6 not callable by signed-in users',
    not has_function_privilege('authenticated', 'public.billing_jobs(text, jsonb)', 'execute')
    and not has_function_privilege('authenticated', 'public.poll_jobs_v2(int, int, uuid, timestamptz)', 'execute')
    and not has_function_privilege('anon', 'public.poll_commit_v2(jsonb, uuid, bigint, jsonb, jsonb, jsonb, jsonb, jsonb, text, bigint, timestamptz)', 'execute')
    and not has_function_privilege('authenticated', 'billing.delete_due(timestamptz)', 'execute')
    and has_function_privilege('service_role', 'public.billing_jobs(text, jsonb)', 'execute'));
end $$;

-- ---------------------------------------------------------------------------
-- RQ phase 3 review fixes (history queue, deleting). Fix 17 is in R4.
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('rq14'); b uuid := pg_temp.acct('rq15'); c1 uuid := pg_temp.acct('rq16a');
        c2 uuid := pg_temp.acct('rq16b'); d uuid := pg_temp.acct('rq21'); e uuid := pg_temp.acct('rq22');
        g uuid := pg_temp.acct('rq23'); h uuid := pg_temp.acct('rq24');
        sh uuid := pg_temp.share_login(); l uuid; w jsonb; f pg_temp.fetch; s jsonb; old uuid; n int;
begin
  -- 14: only the run holding the claim moves the step; a run whose claim ran out is told so
  l := pg_temp.link(a, 'rq14', '{990061401}', pg_temp.t(30)); perform pg_temp.stored(l);
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(30));
  perform pg_temp.choose(a, pg_temp.pids('{990061401}'), pg_temp.t(30));
  w := pg_temp.take(pg_temp.t(30.01));
  f := pg_temp.fetch_row(a, pg_temp.pid(990061401));
  perform pg_temp.ok('RQ14 handed out with its claim', exists (select 1 from jsonb_array_elements(w) x
    where (x->>'id')::bigint = f.step and (x->>'claim')::uuid = f.claim));
  perform pg_temp.eq('RQ14 a step with another claim is refused',
    history.step_done('day', f.step, gen_random_uuid(), 'ok', null, pg_temp.t(30.01))->>'status', 'not_yours');
  perform pg_temp.ok('RQ14 the holder renews its claim', history.renew('day', f.step, f.claim, pg_temp.t(30.01) + interval '60 seconds'));
  old := f.claim;
  w := pg_temp.take(pg_temp.t(30.01) + interval '200 seconds');   -- the claim ran out: handed out again
  f := pg_temp.fetch_row(a, pg_temp.pid(990061401));
  perform pg_temp.ok('RQ14 a new claim after it ran out', f.claim is not null and f.claim <> old);
  perform pg_temp.eq('RQ14 the old run cannot release it',
    history.step_done('day', f.step, old, 'ok', null, pg_temp.t(30.01) + interval '201 seconds')->>'status', 'not_yours');
  perform pg_temp.ok('RQ14 ... nor renew it', not history.renew('day', f.step, old, pg_temp.t(30.01) + interval '202 seconds'));
  perform pg_temp.fails('RQ14 ... nor write',
    format('select history.bank_minutes(%s, %L, %L, %L, %L)', f.step, old,
           jsonb_build_array(jsonb_build_object('ts', extract(epoch from pg_temp.t(-3))::bigint, 'pv_w', 1)), 'invhistory',
           pg_temp.t(30.01) + interval '203 seconds'), 'claim lost');

  -- 15: the share login breaks while a claimed plant's import runs: nothing handed out, days kept
  perform pg_temp.finish(i.id, pg_temp.t(31)) from history.imports i where i.lane = sh and i.status = 'open';
  perform pg_temp.pid(990061501);
  insert into plants.claims (plant, account, claimed_at) values (pg_temp.pid(990061501), b, pg_temp.t(31));
  perform pg_temp.pay(b, 'home', 'month', pg_temp.t(31));
  perform pg_temp.choose(b, pg_temp.pids('{990061501}'), pg_temp.t(31));
  w := pg_temp.take(pg_temp.t(31.01));
  f := pg_temp.fetch_row(b, pg_temp.pid(990061501));
  perform pg_temp.eq('RQ15 running on the share login', f.status || ':' || (f.lane = sh)::text, 'running:true');
  s := pg_temp.done(f, 'ok', pg_temp.t(31.01));
  f := pg_temp.fetch_row(b, pg_temp.pid(990061501));
  update plants.logins set status = 'needs_reconnect' where id = sh;
  w := pg_temp.take(pg_temp.t(31.02));
  perform pg_temp.ok('RQ15 login broke mid-import: nothing handed out', not pg_temp.handed(w, pg_temp.pid(990061501)));
  perform pg_temp.ok('RQ15 ... its days kept', (pg_temp.fetch_row(b, pg_temp.pid(990061501))).day_next = f.day_next);
  update plants.logins set status = 'ok' where id = sh;
  w := pg_temp.take(pg_temp.t(31.03));
  perform pg_temp.ok('RQ15 login back: carries on from where it was', pg_temp.handed(w, pg_temp.pid(990061501))
    and (pg_temp.fetch_row(b, pg_temp.pid(990061501))).day_next = f.day_next);
  perform pg_temp.finish((pg_temp.fetch_row(b, pg_temp.pid(990061501))).id, pg_temp.t(31.04));

  -- 16: a slowed import waiting between days does not hold the shared login
  perform pg_temp.pid(990061601); perform pg_temp.pid(990061602);
  insert into plants.claims (plant, account, claimed_at) values (pg_temp.pid(990061601), c1, pg_temp.t(32)), (pg_temp.pid(990061602), c2, pg_temp.t(32));
  perform pg_temp.pay(c1, 'home', 'month', pg_temp.t(32));
  perform pg_temp.pay(c2, 'home', 'month', pg_temp.t(32));
  perform pg_temp.choose(c1, pg_temp.pids('{990061601}'), pg_temp.t(32));
  delete from history.totals where plant = pg_temp.pid(990061601);
  w := pg_temp.take(pg_temp.t(32.01));
  f := pg_temp.fetch_row(c1, pg_temp.pid(990061601));
  update history.import_accounts set pace_s = 86400 where import = f.id;      -- A's 10th switch: a day long
  s := pg_temp.done(f, 'ok', pg_temp.t(32.01) + interval '10 seconds');
  perform pg_temp.ok('RQ16 the slowed import waits for its next row (a 119th of a day)',
    (pg_temp.fetch_row(c1, pg_temp.pid(990061601))).next_at > pg_temp.t(32.01) + interval '10 minutes');
  perform pg_temp.choose(c2, pg_temp.pids('{990061602}'), pg_temp.t(32.015));
  w := pg_temp.take(pg_temp.t(32.015) + interval '1 second');
  perform pg_temp.ok('RQ16 another account''s first import starts on the same login at once', pg_temp.handed(w, pg_temp.pid(990061602)));

  -- 18: the old engines are gone (SOLAR-686 H24)
  perform pg_temp.ok('RQ18 no old history queue', to_regprocedure('billing.history_take(timestamptz)') is null
    and to_regprocedure('private.first_load_continue()') is null);

  -- 20: readings never clear a delete; only a seat opening does
  perform pg_temp.ok('RQ20 no write path touches the plant row', to_regprocedure('billing.readings_arrived(bigint[])') is null);

  -- 21: the full delete clears five-minute history too
  l := pg_temp.link(d, 'rq21', '{990062101}', pg_temp.t(33));
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) values (pg_temp.pid(990062101), extract(epoch from pg_temp.t(33))::bigint, 'SN_rq21', 300, 300);
  perform billing.delete_due(pg_temp.t(33.1));
  perform pg_temp.ok('RQ21 a plant with only 5-minute rows: deleted', not exists (select 1 from plants.inverter_5m where plant_id = pg_temp.pid(990062101)));
  perform pg_temp.ok('RQ21 ... and marked', (pg_temp.purged(pg_temp.pid(990062101)) is not null));

  -- 22: a seat chosen after the job started keeps the plant
  l := pg_temp.link(e, 'rq22', '{990062201}', pg_temp.t(34)); perform pg_temp.stored(l);
  perform pg_temp.pay(e, 'home', 'month', pg_temp.t(34));
  perform pg_temp.agg(pg_temp.pid(990062201), pg_temp.t(34));
  insert into billing.seats (account, plant, chosen_at) values (e, pg_temp.pid(990062201), pg_temp.t(34.5));   -- chosen after the job's start
  perform billing.delete_due(pg_temp.t(34.2));
  perform pg_temp.ok('RQ22 chosen after the job started: kept', pg_temp.has_agg(pg_temp.pid(990062201)));

  -- 23: a switch deletes at once, so switching straight back finds it gone
  l := pg_temp.link(g, 'rq23', '{990062301,990062302}', pg_temp.t(35)); perform pg_temp.stored(l);
  perform pg_temp.pay(g, 'home', 'month', pg_temp.t(35));
  perform pg_temp.choose(g, pg_temp.pids('{990062301}'), pg_temp.t(35));
  perform pg_temp.agg(pg_temp.pid(990062301), pg_temp.t(35));
  perform pg_temp.choose(g, pg_temp.pids('{990062302}'), pg_temp.t(35.1));
  perform pg_temp.ok('RQ23 switched out: deleted in the same step', not pg_temp.has_agg(pg_temp.pid(990062301)));
  perform pg_temp.choose(g, pg_temp.pids('{990062301}'), pg_temp.t(35.2));
  perform pg_temp.ok('RQ23 switched straight back: still gone', not pg_temp.has_agg(pg_temp.pid(990062301))
    and (pg_temp.purged(pg_temp.pid(990062301)) is null));

  -- 24: history with no open seat for over an hour: alert
  l := pg_temp.link(h, 'rq24', '{990062401}', pg_temp.t(36));
  perform pg_temp.pay(h, 'home', 'month', pg_temp.t(36));
  perform pg_temp.choose(h, pg_temp.pids('{990062401}'), pg_temp.t(36));
  perform pg_temp.agg(pg_temp.pid(990062401), pg_temp.t(36));
  perform plants.remove_login(h, l, pg_temp.t(36.1));
  -- remove_login deletes it now (final fix 7); here the delete is undone, as if it were missed
  insert into billing.plant_facts (plant, history_purged_at) values (pg_temp.pid(990062401), null) on conflict (plant) do update set history_purged_at = excluded.history_purged_at;
  perform pg_temp.agg(pg_temp.pid(990062401), pg_temp.t(36.1));
  perform pg_temp.ok('RQ24 not within the hour', not pg_temp.alert('history_unprotected', pg_temp.pid(990062401)::text, pg_temp.t(36.1) + interval '30 minutes'));
  perform pg_temp.ok('RQ24 history with no seat for over an hour: alert',
    pg_temp.alert('history_unprotected', pg_temp.pid(990062401)::text, pg_temp.t(36.1) + interval '2 hours'));
end $$;

-- ---------------------------------------------------------------------------
-- Q phase 3 review fixes (money). Fixes 1, 2 and 7 are in F1.
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('q3'); b uuid := pg_temp.acct('q4'); c uuid := pg_temp.acct('q5'); d uuid := pg_temp.acct('q6');
        e uuid := pg_temp.acct('q9'); f uuid := pg_temp.acct('q10'); g uuid := pg_temp.acct('q11');
        pe timestamptz; ref text; inv uuid; i1 jsonb; i2 jsonb; r jsonb; l uuid;
begin
  -- 3: a saved-card charge called abandoned is a failed try: the window starts on its due date
  pe := pg_temp.member(a, 'q3', 990050301);
  ref := pg_temp.job(a, pe, 'abandoned');
  perform pg_temp.eq('Q3 abandoned saved-card charge: a failed try', (select status from billing.payment_attempts where reference = ref), 'failed');
  perform pg_temp.eqt('Q3 ... the unpaid window starts on the due date', pg_temp.st(a, pe + interval '1 hour', 'past_due_since'), pe);

  -- 4: the owner's card page on the renewal, no clear answer: the window starts from the due date
  pe := pg_temp.member(b, 'q4', 990050401);
  inv := (billing.pay_now(b, pe + interval '1 minute')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe + interval '1 minute')->>'reference';
  perform pg_temp.answer(ref, 'unknown', pe + interval '2 minutes');
  perform billing.run(pe + interval '1 hour');
  perform pg_temp.eq('Q4 manual renewal unanswered: past due', pg_temp.st(b, pe + interval '1 hour', 'state'), 'past_due');
  perform pg_temp.eqt('Q4 ... from the due date', pg_temp.st(b, pe + interval '1 hour', 'past_due_since'), pe);

  -- 5: the same upgrade again gets the same bill
  pe := pg_temp.member(c, 'q5', 990050501);
  perform pg_temp.link_login(c, 'sunsynk', 'q5', null, '[{"id":990050501},{"id":990050502},{"id":990050503}]', pg_temp.t(1));
  i1 := billing.upgrade(c, 'family', 0, pg_temp.pids('{990050501,990050502,990050503}'), pg_temp.t(5));
  perform billing.begin_attempt((i1->>'invoice')::uuid, 'card_page', pg_temp.t(5));
  i2 := billing.upgrade(c, 'family', 0, pg_temp.pids('{990050501,990050502,990050503}'), pg_temp.t(5) + interval '10 minutes');
  perform pg_temp.eq('Q5 upgrade again: the same bill', i2->>'invoice', i1->>'invoice');

  -- 6: an upgrade paid before the period ended, answered after its renewal bill exists: refunded
  pe := pg_temp.member(d, 'q6', 990050601);
  perform pg_temp.link_login(d, 'sunsynk', 'q6', null, '[{"id":990050601},{"id":990050602},{"id":990050603}]', pg_temp.t(1));
  inv := (billing.upgrade(d, 'family', 0, pg_temp.pids('{990050601,990050602,990050603}'), pg_temp.t(5))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(5))->>'reference';
  perform billing.run(pe);
  perform pg_temp.ok('Q6 the renewal bill was made', exists (select 1 from billing.invoices i join billing.subscriptions s on s.id = i.subscription
    where s.account = d and i.kind = 'renewal'));
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pg_temp.t(6)), pe + interval '1 hour');
  perform pg_temp.eq('Q6 late upgrade answer: refunded', r->>'action', 'refund');
  perform pg_temp.eq('Q6 ... as stale', r->>'reason', 'stale');

  -- 8: a try locks the bill's plants and the seats (the delete job skips locked plants).
  -- Left a text check: a lock shows only from a second session, and a second session cannot
  -- see this test's rows, which are never committed.
  perform pg_temp.ok('Q8 begin_attempt locks the plants', (select prosrc ~ 'lock_plants' from pg_proc p join pg_namespace n
    on n.oid = p.pronamespace where n.nspname = 'billing' and p.proname = 'begin_attempt'));

  -- 9: a hand refund told twice with no id: one row, no key error
  pe := pg_temp.member(e, 'q9', 990050901);
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
           where i.account = e and pa.status = 'success' limit 1);
  perform billing.record_refund_event(ref, 'pending', null, 1000, null, pg_temp.t(1), 'RREF_q9');
  begin
    perform billing.record_refund_event(ref, 'processed', null, 1000, null, pg_temp.t(2), 'RREF_q9');
    perform pg_temp.ok('Q9 the second event is no error', true);
  exception when others then
    perform pg_temp.ok('Q9 the second event is no error', false, sqlerrm);
  end;
  perform pg_temp.eq('Q9 one hand refund, processed', (select string_agg(status, ',') from billing.refunds where reference = ref and reason = 'manual'), 'processed');

  -- 10: a second dispute (new id) on the same payment is applied
  pe := pg_temp.member(f, 'q10', 990051001);
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
           where i.account = f and pa.status = 'success' limit 1);
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'won', false, 4900, pg_temp.t(2), 'D1_q10');
  r := billing.record_dispute(ref, 'charge.dispute.resolve', 'lost', true, 4900, pg_temp.t(3), 'D2_q10');
  perform pg_temp.ok('Q10 a new dispute after one resolved: applied', r->>'action' <> 'again');
  r := billing.record_dispute(ref, 'charge.dispute.resolve', 'lost', true, 4900, pg_temp.t(4), 'D2_q10');
  perform pg_temp.eq('Q10 the same dispute again: final', r->>'action', 'again');

  -- 11: a plant new on the login during a checkout does not refund it
  l := pg_temp.link(g, 'q11', '{990051101}', pg_temp.t(0));
  inv := (billing.start_checkout(g, 'home', 'month', 0, pg_temp.pids('{990051101}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform plants.list_seen(l, '[{"id":990051101},{"id":990051102}]', pg_temp.t(0) + interval '1 minute');
  perform pg_temp.eq('Q11 checkout paid after the login list changed: applied',
    pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '2 minutes')->>'action', 'applied');
end $$;

-- ---------------------------------------------------------------------------
-- O emails (0247): each kind is queued by its cause and checked again when sent
-- ---------------------------------------------------------------------------
create function pg_temp.ob(p_acc uuid, p_key text) returns pg_temp.bo language sql as $$
  select * from pg_temp.bo where account = p_acc and key = p_key order by id desc limit 1
$$;
create function pg_temp.guard(p_acc uuid, p_key text, p_at timestamptz) returns text language sql as $$
  select coalesce(billing.outbox_guard(pg_temp.mail((pg_temp.ob(p_acc, p_key)).id), p_at), 'send')
$$;

-- O1 receipt: queued when the bill is paid, reads the frozen bill
do $$
declare a uuid := pg_temp.acct('o1'); o pg_temp.bo; w jsonb; b jsonb;
begin
  perform pg_temp.link(a, 'o1', '{990040101}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990040101}'), pg_temp.t(0));
  o := pg_temp.ob(a, 'receipt');
  perform pg_temp.ok('O1 receipt queued for the paid bill', o.id is not null and o.invoice is not null);
  perform pg_temp.eq('O1 receipt sends', pg_temp.guard(a, 'receipt', pg_temp.t(0.01)), 'send');
  update billing.prices set amount_minor = 12345 where plan = 'home' and interval = 'month' and offer = 'launch';
  w := pg_temp.take(500, pg_temp.t(0.01));
  select x into b from jsonb_array_elements(w) x where (x->>'id')::bigint = o.id;
  perform pg_temp.eq('O1 receipt amount from the frozen bill', b->'bill'->>'amount_minor', '4900');
  perform pg_temp.eq('O1 receipt names the plan', b->'bill'->>'plan_name', 'Home');
  perform pg_temp.ok('O1 receipt carries the reference and card', b->'bill'->>'reference' like 'psh\_%' and b->'bill'->>'last4' = 'main');
  perform pg_temp.eq('O1 state read at send time', b->'state'->>'state', 'active');
  update billing.prices set amount_minor = 4900 where plan = 'home' and interval = 'month' and offer = 'launch';
  perform pg_temp.done(o.id, pg_temp.t(0.02));
  perform pg_temp.eq('O1 sent once', (select status from pg_temp.bo where id = o.id), 'sent');
  perform pg_temp.ok('O1 not handed out again', not exists (select 1 from jsonb_array_elements(pg_temp.take(500, pg_temp.t(0.03))) x
    where (x->>'id')::bigint = o.id));
end $$;

-- O2 failed card: queued on the failed renewal try; dropped once that bill is paid
do $$
declare a uuid := pg_temp.acct('o2'); pe timestamptz; ref text;
begin
  pe := pg_temp.member(a, 'o2', 990040201);
  perform pg_temp.job(a, pe, 'fail');
  perform pg_temp.eq('O2 failed-card email queued, sends while unpaid', pg_temp.guard(a, 'payment_failed', pe + interval '1 hour'), 'send');
  ref := pg_temp.job(a, pe + interval '3 days', 'ok');
  perform pg_temp.eq('O2 paid before it went: dropped', pg_temp.guard(a, 'payment_failed', pe + interval '3 days 1 hour'), 'bill settled');
end $$;

-- O3 a cancel then its undo inside 2 minutes: only the undo goes
do $$
declare a uuid := pg_temp.acct('o3'); pe timestamptz;
begin
  pe := pg_temp.member(a, 'o3', 990040301);
  perform billing.cancel(a, pg_temp.t(2));
  perform pg_temp.eq('O3 cancel email waits 2 minutes', (pg_temp.ob(a, 'change_booked')).not_before::text,
    (pg_temp.t(2) + interval '2 minutes')::text);
  perform billing.undo_cancel(a, pg_temp.t(2) + interval '1 minute');
  perform pg_temp.eq('O3 the cancel email dropped', coalesce(billing.outbox_guard(pg_temp.mail((pg_temp.ob(a, 'change_booked')).id), pg_temp.t(2.01)), 'send'), 'changed again');
  perform pg_temp.eq('O3 the undo email goes', pg_temp.guard(a, 'change_undone', pg_temp.t(2.01)), 'send');
  perform billing.downgrade(a, 'home', 0, '{}', pg_temp.t(3));
  perform pg_temp.eq('O3 same plan again is an undo',
    (select count(*)::text from pg_temp.bo where account = a and key = 'change_undone'), '2');
end $$;

-- O4 the free week: ends-soon queued 2 days before, dropped when paid; ended queued after
do $$
declare a uuid := pg_temp.acct('o4'); b uuid := pg_temp.acct('o4b');
begin
  perform pg_temp.link(a, 'o4', '{990040401}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990040401}'), pg_temp.t(0));
  perform billing.outbox_sweep(pg_temp.t(4));
  perform pg_temp.ok('O4 not before day 5', pg_temp.ob(a, 'trial_ends_soon') is null or (pg_temp.ob(a, 'trial_ends_soon')).id is null);
  perform billing.outbox_sweep(pg_temp.t(5.1));
  perform pg_temp.eq('O4 ends-soon queued on day 5', pg_temp.guard(a, 'trial_ends_soon', pg_temp.t(5.1)), 'send');
  perform billing.outbox_sweep(pg_temp.t(5.2));
  perform pg_temp.eq('O4 queued once', (select count(*)::text from pg_temp.bo where account = a and key = 'trial_ends_soon'), '1');
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990040401}'), pg_temp.t(5.3));
  perform pg_temp.eq('O4 paid: ends-soon dropped', pg_temp.guard(a, 'trial_ends_soon', pg_temp.t(5.4)), 'week over or paid');
  -- b: the week runs out unpaid
  perform pg_temp.link(b, 'o4b', '{990040402}', pg_temp.t(0));
  perform pg_temp.choose(b, pg_temp.pids('{990040402}'), pg_temp.t(0));
  perform billing.outbox_sweep(pg_temp.t(7.1));
  perform pg_temp.eq('O4 week over: ended email', pg_temp.guard(b, 'trial_ended', pg_temp.t(7.1)), 'send');
  -- reminders switched off: dropped
  insert into public.email_prefs (user_id, reminders) select user_id, false from billing.accounts where id = b
  on conflict (user_id) do update set reminders = false;
  perform pg_temp.eq('O4 reminders off: dropped', pg_temp.guard(b, 'trial_ended', pg_temp.t(7.1)), 'reminders off');
end $$;

-- O5 history: delete-soon on day 14 after the end, dropped on a restart; deleted email
do $$
declare a uuid := pg_temp.acct('o5'); pe timestamptz;
begin
  pe := pg_temp.member(a, 'o5', 990040501);
  perform billing.cancel(a, pg_temp.t(1));
  perform billing.run(pe + interval '1 hour');
  perform pg_temp.eq('O5 plan ended email', pg_temp.guard(a, 'plan_ended', pe + interval '2 hours'), 'send');
  perform billing.outbox_sweep(pe + interval '14 days 1 hour');
  perform pg_temp.eq('O5 delete-soon on day 14', pg_temp.guard(a, 'history_delete_soon', pe + interval '14 days 2 hours'), 'send');
  perform pg_temp.eqt('O5 it names the delete date', to_timestamp((pg_temp.ob(a, 'history_delete_soon')).ref::bigint)::text,
    pe + interval '30 days');
  insert into billing.plant_facts (plant, history_purged_at) values (pg_temp.pid(990040501), pe + interval '30 days 1 hour') on conflict (plant) do update set history_purged_at = excluded.history_purged_at;
  perform pg_temp.eq('O5 history deleted email', pg_temp.guard(a, 'history_deleted', pe + interval '30 days 2 hours'), 'send');
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990040501}'), pe + interval '30 days 3 hours');
  perform pg_temp.eq('O5 restarted: delete-soon dropped', pg_temp.guard(a, 'history_delete_soon', pe + interval '30 days 4 hours'), 'expired');
  perform pg_temp.eq('O5 restarted: deleted email dropped', pg_temp.guard(a, 'history_deleted', pe + interval '30 days 4 hours'), 'plan running again');
end $$;

-- O6 screen state: names, prices, what letting a plant go does; the quote matches the upgrade bill
do $$
declare a uuid := pg_temp.acct('o6'); b uuid := pg_temp.acct('o6b'); s jsonb; q jsonb; inv jsonb;
begin
  perform pg_temp.link(a, 'o6', '{990040601,990040602,990040603}', pg_temp.t(0));
  perform pg_temp.link(b, 'o6b', '{990040601}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990040601}'), pg_temp.t(0), 'AUTH_o6b');
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990040601,990040602}'), pg_temp.t(0), 'AUTH_o6a');
  s := billing.screen_state(a, pg_temp.t(1));
  perform pg_temp.eq('O6 plan name', s->>'plan_name', 'Home');
  -- SOLAR-820: on a plan, the plan's places; a chosen plant does not start again, the third may
  perform pg_temp.eq('O6 the plan''s places', s->>'choose_places', '2');
  perform pg_temp.eq('O6 may start: chosen no, third yes', (select string_agg(x->>'may_start', ' ' order by (x->>'plant')::bigint) from jsonb_array_elements(s->'plants') x),
    'false false true');
  perform pg_temp.eq('O6 fits all three: Family', s->>'fit_all_name', 'Family');
  perform pg_temp.eq('O6 four prices', jsonb_array_length(s->'prices')::text, '4');
  perform pg_temp.eq('O6 the launch price kept', (select x->>'amount_minor' from jsonb_array_elements(s->'prices') x
    where x->>'plan' = 'family' and x->>'interval' = 'month'), '9900');
  perform pg_temp.eq('O6 shared plant kept by the other account', (select x->>'kept_elsewhere' from jsonb_array_elements(s->'plants') x
    where (x->>'plant')::bigint = pg_temp.pid(990040601)), 'true');
  perform pg_temp.eq('O6 own plant not kept elsewhere', (select x->>'kept_elsewhere' from jsonb_array_elements(s->'plants') x
    where (x->>'plant')::bigint = pg_temp.pid(990040602)), 'false');
  perform pg_temp.eqt('O6 history after a cancel', s->>'if_cancelled_delete_at', (pg_temp.sub(a)).period_end + interval '30 days');
  q := billing.quote(a, 'family', 'month', pg_temp.t(5));
  inv := billing.upgrade(a, 'family', 0, pg_temp.pids('{990040601,990040602,990040603}'), pg_temp.t(5));
  perform pg_temp.eq('O6 quote is the upgrade bill', q->>'due_minor', inv->>'amount_minor');
  perform pg_temp.eq('O6 quote is an upgrade', q->>'kind', 'upgrade');
  perform pg_temp.eq('O6 downgrade quote: nothing to drop while the bill is unpaid', billing.quote(a, 'home', 'month', pg_temp.t(5))->>'drop', '0');
end $$;

-- O7 claims: first claim wins; the first choice after a claim is not counted
do $$
declare a uuid := pg_temp.acct('o7'); b uuid := pg_temp.acct('o7b');
begin
  perform plants.claim(a, 'sunsynk', '990040701', 'Shared', pg_temp.t(0));
  perform pg_temp.fails('O7 second claim refused', format('select plants.claim(%L, ''sunsynk'', ''990040701'', ''x'', %L)', b, pg_temp.t(0)), 'taken');
  perform pg_temp.choose(a, pg_temp.pids('{990040701}'), pg_temp.t(0));
  perform pg_temp.eq('O7 a claim is a route', pg_temp.pp(a, pg_temp.t(0.1), pg_temp.pid(990040701), 'chosen'), 'true');
  perform plants.unclaim(a, pg_temp.pids('{990040701}'), pg_temp.t(1));
  perform pg_temp.ok('O7 unclaimed: seat closed', not exists (select 1 from billing.seats where account = a and closed_at is null));
end $$;

-- O9 plant totals (sync-plant-energy) land only on a plant still read
do $$
declare rows jsonb := '[{"bucket":"month","period":"2026-11-01","pv_kwh":1,"load_kwh":2,"imp_kwh":0,"exp_kwh":0,"chg_kwh":0,"dischg_kwh":0,"synced_at":"2026-12-01T10:00:00Z"}]';
begin
  perform pg_temp.stored((select id from plants.logins where username = 'o1'));
  perform pg_temp.fails('O9 a plant nobody reads: refused',
    format('select public.q_upsert_plant_energy_v2(pg_temp.pid(990040701), %s, %L, %L)', pg_temp.ver(pg_temp.pid(990040701)), rows, pg_temp.t(1)), 'not read now');
  perform pg_temp.fails('O9 a stale version: refused',
    format('select public.q_upsert_plant_energy_v2(pg_temp.pid(990040101), %s, %L, %L)', pg_temp.ver(pg_temp.pid(990040101)) - 1, rows, pg_temp.t(1)), 'not read now');
  perform pg_temp.eq('O9 read now, its version: written',
    public.q_upsert_plant_energy_v2(pg_temp.pid(990040101), pg_temp.ver(pg_temp.pid(990040101)), rows, pg_temp.t(1))::text, '1');
end $$;

-- O10 the old rules that still run follow the new state once live
do $$
declare a uuid := pg_temp.acct('o10'); u uuid;
begin
  u := (select user_id from billing.accounts where id = a);
  perform pg_temp.link(a, 'o10', '{990041001}', pg_temp.t(0));
  perform pg_temp.ok('O10 nothing chosen: the need-a-hand choose email waits', private.pick_waiting(u));
  perform pg_temp.ok('O10 a second login in none: refused', not public.link_login_allowed(u, 'o10-other'));
  perform pg_temp.ok('O10 the same login again: allowed', public.link_login_allowed(u, 'O10'));
end $$;

-- O8 the sender's batch: every queued row either goes or is dropped with a reason
do $$
declare w jsonb;
begin
  w := pg_temp.take(1000, pg_temp.t(60));
  perform pg_temp.ok('O8 a batch is handed out', jsonb_typeof(w) = 'array');
  perform pg_temp.ok('O8 dropped rows carry a reason', not exists (select 1 from pg_temp.bo where status = 'dropped' and drop_reason is null));
  perform pg_temp.ok('O8 every handed-out row has an email and state', not exists (select 1 from jsonb_array_elements(w) x
    where x->>'email' is null or x->'state' is null));
  perform pg_temp.ok('O8 not callable by signed-in users',
    not has_function_privilege('authenticated', 'billing.mail_facts(public.email_queue, timestamptz)', 'execute')
    and has_function_privilege('authenticated', 'public.api_account_state()', 'execute')
    and not has_function_privilege('anon', 'public.api_account_state()', 'execute')
    and not has_function_privilege('authenticated', 'public.billing_links(text, jsonb)', 'execute'));
end $$;

-- ---------------------------------------------------------------------------
-- U an unpaid renewal (0248, SOLAR-644): the end-of-day cutoff, why it is unpaid, the next
-- try, a payment that lands after the cutoff, the plan_ended hold, what is still payable.
-- Each block records its own failure.
-- ---------------------------------------------------------------------------
-- outbox_take without keeping its leases (they would hide rows from later blocks): the ids it hands out
create function pg_temp.taken(p_at timestamptz) returns bigint[] language plpgsql as $$
declare ids bigint[];
begin
  begin
    ids := array(select (x->>'id')::bigint from jsonb_array_elements(pg_temp.take(1000, p_at)) x);
    raise exception 'undo the take';
  exception when raise_exception then null;
  end;
  return ids;
end $$;
-- the account's open renewal bill
create function pg_temp.due(p_acc uuid) returns uuid language sql as $$
  select id from billing.invoices where account = p_acc and kind = 'renewal' and status = 'open' order by created_at desc limit 1
$$;

-- U1 the cutoff: the last millisecond of the local day, printed as that day
do $$
declare c timestamptz;
begin
  c := billing.past_due_cutoff('2026-11-23 15:30+02', '{0,3,7,14}', 'Africa/Johannesburg');
  perform pg_temp.eqt('U1 23 Nov 15:30 + 15 days: the end of 8 Dec', c::text, '2026-12-08 23:59:59.999+02');
  perform pg_temp.eq('U1 shown as 8 Dec', (c at time zone 'Africa/Johannesburg')::date::text, '2026-12-08');
  perform pg_temp.eq('U1 no past_due_since: none', billing.past_due_cutoff(null, '{0,3,7,14}', 'Africa/Johannesburg')::text, null);
  perform pg_temp.eqt('U1 the next daily run after a morning slot is the next day',
    billing.next_run_at('2026-11-26 15:30+02')::text, '2026-11-27 04:00+00');
  perform pg_temp.eqt('U1 before 04:00 UTC: that morning', billing.next_run_at('2026-11-27 03:00+00')::text, '2026-11-27 04:00+00');
  perform pg_temp.eqt('U1 inside the window: now', billing.next_run_at('2026-11-27 05:10+00')::text, '2026-11-27 05:10+00');
  -- SOLAR-719: billing-run's last start is 05:58 UTC (1-58/3 4-5)
  perform pg_temp.eqt('U1 the window''s last call: now', billing.next_run_at('2026-11-27 05:58+00')::text, '2026-11-27 05:58+00');
  perform pg_temp.eqt('U1 after the last call: next morning', billing.next_run_at('2026-11-27 05:59+00')::text, '2026-11-28 04:00+00');
exception when others then perform pg_temp.ok('U1 runs', false, sqlerrm);
end $$;

-- U2 why it is unpaid, and the next try
do $$
declare a uuid := pg_temp.acct('u2a'); b uuid := pg_temp.acct('u2b'); c uuid := pg_temp.acct('u2c'); d uuid := pg_temp.acct('u2d');
        pe timestamptz; r jsonb; ref text;
begin
  -- a soft decline: retrying, then the last try failed
  pe := pg_temp.member(a, 'u2a', 990160201);
  perform pg_temp.job(a, pe, 'fail');
  r := billing.account_state(a, pe + interval '1 hour');
  perform pg_temp.eq('U2 soft decline: retrying', r->>'past_due_reason', 'retrying');
  perform pg_temp.eq('U2 next try: the morning run after day 3', r->>'next_try_on',
    (billing.next_run_at(pe + interval '3 days') at time zone 'Africa/Johannesburg')::date::text);
  perform pg_temp.eqt('U2 re-read at the end of that run''s window', r->>'retry_window_ends_at',
    ((billing.next_run_at(pe + interval '3 days') at time zone 'UTC')::date + time '06:00') at time zone 'UTC');
  perform pg_temp.eq('U2 the bill owed', r->'due_bill'->>'id', pg_temp.due(a)::text);
  perform pg_temp.eq('U2 not in flight', r->>'renewal_in_flight', 'false');
  perform pg_temp.eq('U2 day 3 reached, not tried: still that run', pg_temp.st(a, pe + interval '3 days 1 hour', 'next_try_on'),
    (billing.next_run_at(pe + interval '3 days 1 hour') at time zone 'Africa/Johannesburg')::date::text);
  perform pg_temp.job(a, billing.next_run_at(pe + interval '3 days'), 'fail');
  perform pg_temp.job(a, billing.next_run_at(pe + interval '7 days'), 'fail');
  perform pg_temp.eq('U2 the day-14 slot: tried the next morning, before the cutoff',
    pg_temp.st(a, pe + interval '14 days 1 hour', 'next_try_on'), (pg_temp.cut(pe) at time zone 'Africa/Johannesburg')::date::text);
  perform pg_temp.eq('U2 that morning run skipped: no try left', pg_temp.st(a, billing.next_run_at(pe + interval '14 days') + interval '3 hours', 'next_try_on'), null);
  perform pg_temp.eq('U2 ... the last try failed', pg_temp.st(a, billing.next_run_at(pe + interval '14 days') + interval '3 hours', 'past_due_reason'), 'last_try_failed');
  perform pg_temp.job(a, billing.next_run_at(pe + interval '14 days'), 'fail');
  perform pg_temp.eq('U2 the day-14 try failed: last try failed', pg_temp.st(a, billing.next_run_at(pe + interval '14 days') + interval '1 hour', 'past_due_reason'), 'last_try_failed');
  perform pg_temp.eqt('U2 plan ends at the end of day 15', pg_temp.st(a, pe + interval '15 days', 'plan_ends_at'), pg_temp.cut(pe));

  -- a saved-card try under way: checking
  pe := pg_temp.member(b, 'u2b', 990160202);
  perform pg_temp.job(b, pe, 'fail');
  ref := pg_temp.job(b, billing.next_run_at(pe + interval '3 days'));
  perform pg_temp.eq('U2 a try with no answer yet: checking', pg_temp.st(b, billing.next_run_at(pe + interval '3 days') + interval '1 minute', 'past_due_reason'), 'checking');
  perform pg_temp.eq('U2 ... in flight', pg_temp.st(b, billing.next_run_at(pe + interval '3 days') + interval '1 minute', 'renewal_in_flight'), 'true');
  perform pg_temp.eq('U2 never answered: no hold a day after the cutoff', pg_temp.st(b, pg_temp.cut(pe) + interval '24 hours', 'renewal_in_flight'), 'false');

  -- a hard decline: refused, the card email names that try
  pe := pg_temp.member(c, 'u2c', 990160203);
  ref := pg_temp.job(c, pe, 'hard');
  r := billing.account_state(c, pe + interval '1 hour');
  perform pg_temp.eq('U2 hard decline: refused', r->>'past_due_reason', 'refused');
  perform pg_temp.eq('U2 refused: no next try', r->>'next_try_on', null);
  perform pg_temp.ok('U2 refused: no card to charge', r->'card' is null or jsonb_typeof(r->'card') = 'null');
  perform pg_temp.eq('U2 refused: the card is still shown', r->'refused_card'->>'last4', (select last4 from billing.payment_methods where auth_ref = 'AUTH_u2c'));
  perform pg_temp.ok('U2 refused: never charged again', pg_temp.job(c, billing.next_run_at(pe + interval '3 days')) is null
    and pg_temp.job(c, billing.next_run_at(pe + interval '7 days')) is null and pg_temp.tries(c) = 2);
  perform pg_temp.eq('U2 a soft decline shows no refused card', pg_temp.st(a, pe + interval '1 hour', 'refused_card'), null);
  perform pg_temp.eq('U2 the card email names the refused try', (pg_temp.ob(c, 'card_update')).ref,
    (select id::text from billing.payment_attempts where reference = ref));
  perform pg_temp.ok('U2 refused: no failed-card email', pg_temp.ob(c, 'payment_failed') is null);

  -- no card on the due date: no_card, payment_due
  pe := pg_temp.member(d, 'u2d', 990160204);
  update billing.payment_methods set active = false, disabled_reason = 'replaced' where account = d;
  perform pg_temp.job(d, pe);
  r := billing.account_state(d, pe + interval '1 hour');
  perform pg_temp.eq('U2 no card: no_card', r->>'past_due_reason', 'no_card');
  perform pg_temp.eq('U2 no card: payment due email queued', pg_temp.guard(d, 'payment_due', pe + interval '1 hour'), 'send');
  perform pg_temp.ok('U2 no card: no "last try" email', pg_temp.ob(d, 'payment_failed') is null);
  insert into billing.payment_methods (account, provider, auth_ref, reusable, last4, exp_month, exp_year, active, created_at)
  values (d, 'paystack', 'AUTH_u2d_new', true, '0204', 12, pg_temp.y() + 4, true, pe + interval '2 hours');
  perform pg_temp.eq('U2 a card saved since: the due email drops', pg_temp.guard(d, 'payment_due', pe + interval '3 hours'), 'card replaced');
exception when others then perform pg_temp.ok('U2 runs', false, sqlerrm);
end $$;

-- U3 the owner's card page: no email when it fails; a later failed page does not swallow the card email
do $$
declare a uuid := pg_temp.acct('u3a'); pe timestamptz; pref text;
begin
  pe := pg_temp.member(a, 'u3a', 990160301);
  perform pg_temp.job(a, pe, 'fail');
  pref := billing.begin_attempt(pg_temp.due(a), 'card_page', pe + interval '2 hours', a)->>'reference';
  perform pg_temp.answer(pref, 'fail', pe + interval '2 hours');
  perform pg_temp.ok('U3 a failed card page queues no email',
    not exists (select 1 from pg_temp.bo o join billing.payment_attempts pa on pa.id::text = o.ref where pa.reference = pref));
  perform pg_temp.eq('U3 the failed-card email still goes', pg_temp.guard(a, 'payment_failed', pe + interval '3 hours'), 'send');
exception when others then perform pg_temp.ok('U3 runs', false, sqlerrm);
end $$;

-- U4 a card page paid just before the cutoff, answered the next day: the plan runs on (readings
--    with no gap), the job leaves it, then the payment lands and the plan carries on
do $$
declare a uuid := pg_temp.acct('u4a'); pe timestamptz; c timestamptz; ref text; r jsonb;
begin
  pe := pg_temp.member(a, 'u4a', 990160401);
  c := pg_temp.cut(pe);
  perform pg_temp.job(a, pe, 'fail');
  ref := billing.begin_attempt(pg_temp.due(a), 'card_page', c - interval '2 minutes', a)->>'reference';
  perform pg_temp.eq('U4 a page just opened is not in flight', pg_temp.st(a, c - interval '1 minute', 'renewal_in_flight'), 'false');
  perform pg_temp.answer(ref, 'pending', c - interval '30 seconds');
  perform pg_temp.ok('U4 Paystack says processing: verified', (select verified_processing from billing.payment_attempts where reference = ref));
  r := billing.account_state(a, c - interval '10 seconds');
  perform pg_temp.eq('U4 before the cutoff: in flight', r->>'renewal_in_flight', 'true');
  perform pg_temp.eq('U4 before the cutoff: nothing to re-check yet', r->>'held_reference', null);
  r := billing.account_state(a, c + interval '1 minute');
  perform pg_temp.eq('U4 past the cutoff: still running, checking', r->>'state' || '/' || (r->>'past_due_reason'), 'past_due/checking');
  perform pg_temp.eq('U4 ... the page to re-check', r->>'held_reference', ref);
  perform pg_temp.eq('U4 ... the plant is still read', pg_temp.ps(pg_temp.pid(990160401), c + interval '1 minute', 'read_now'), 'true');
  perform pg_temp.fails('U4 ... the bill is not paid twice',
    format('select billing.begin_attempt(%L, ''card_page'', %L, %L)', pg_temp.due(a), c + interval '1 minute', a), 'already in progress');
  perform pg_temp.job(a, c + interval '6 hours');
  perform pg_temp.eq('U4 the job leaves it running', (pg_temp.sub(a)).status, 'past_due');
  perform pg_temp.ok('U4 no ended email', pg_temp.ob(a, 'plan_ended') is null);
  perform pg_temp.fails('U4 no restart while it may land',
    format('select billing.start_checkout(%L, ''home'', ''month'', 0, pg_temp.pids(''{990160401}''), %L)', a, c + interval '7 hours'), 'already running');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref, 'AUTH_u4a') || jsonb_build_object('paid_at', c - interval '10 seconds'), c + interval '8 hours');
  perform pg_temp.eq('U4 paid at 23:59:59, answered 8 hours on: applied', r->>'action', 'applied');
  perform pg_temp.eq('U4 the plan carries on', pg_temp.st(a, c + interval '8 hours', 'state'), 'active');
  perform pg_temp.eq('U4 ... still read', pg_temp.ps(pg_temp.pid(990160401), c + interval '8 hours', 'read_now'), 'true');
  perform pg_temp.ok('U4 ... never ended', not exists (select 1 from billing.account_events e where e.account = a and e.kind = 'plan_ended'));
  perform pg_temp.ok('U4 settled: verified cleared', not (select verified_processing from billing.payment_attempts where reference = ref));
exception when others then perform pg_temp.ok('U4 runs', false, sqlerrm);
end $$;

-- U5 an abandoned card page at the cutoff: readings stop at the cutoff (not in flight), the job
--    waits for the page's verify, then ends the plan on the cutoff and says it wasn't paid
do $$
declare a uuid := pg_temp.acct('u5a'); pe timestamptz; c timestamptz; ref text; o pg_temp.bo;
begin
  pe := pg_temp.member(a, 'u5a', 990160501);
  c := pg_temp.cut(pe);
  perform pg_temp.job(a, pe, 'fail');
  ref := billing.begin_attempt(pg_temp.due(a), 'card_page', c - interval '1 hour', a)->>'reference';
  perform pg_temp.eq('U5 not in flight (never answered as processing): ended', pg_temp.st(a, c + interval '1 minute', 'state'), 'ended');
  perform pg_temp.eq('U5 ... not read', pg_temp.ps(pg_temp.pid(990160501), c + interval '1 minute', 'read_now'), 'false');
  perform pg_temp.job(a, c + interval '6 hours');
  perform pg_temp.eq('U5 the job waits for the page''s verify', (pg_temp.sub(a)).status, 'past_due');
  perform pg_temp.ok('U5 a restart is not held', billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990160501}'), c + interval '6 hours') ? 'invoice');
  perform pg_temp.answer(ref, 'abandoned', c + interval '6 hours 1 minute');
  perform pg_temp.job(a, c + interval '6 hours 2 minutes');
  perform pg_temp.eq('U5 answered: the next run ends it on the cutoff', (pg_temp.sub(a)).status || '/' || ((pg_temp.sub(a)).ended_at = c)::text, 'ended/true');
  o := pg_temp.ob(a, 'plan_ended');
  perform pg_temp.ok('U5 ... and the email is handed out', o.id = any (pg_temp.taken(c + interval '6 hours 3 minutes')));
  perform pg_temp.eq('U5 it says why: unpaid', billing.plan_ended_facts(pg_temp.mail(o.id))->>'reason', 'unpaid');
  perform pg_temp.eq('U5 ... and the payment is known not made', billing.plan_ended_facts(pg_temp.mail(o.id))->>'paid_unknown', 'false');
  perform pg_temp.eq('U5 ... and nothing taken back was owed', billing.plan_ended_facts(pg_temp.mail(o.id))->>'owed_minor', '0');
exception when others then perform pg_temp.ok('U5 runs', false, sqlerrm);
end $$;

-- U6 no answer from Paystack after the cutoff: the plan runs on and a restart is refused; at
--    cutoff + 24 hours readings stop, the page fails, the plan ends on the cutoff, and the email
--    leaves out "It wasn't paid"
do $$
declare a uuid := pg_temp.acct('u6a'); pe timestamptz; c timestamptz; pref text; r jsonb; o pg_temp.bo;
begin
  pe := pg_temp.member(a, 'u6a', 990160601);
  c := pg_temp.cut(pe);
  perform pg_temp.job(a, pe, 'fail');
  pref := billing.begin_attempt(pg_temp.due(a), 'card_page', c - interval '1 hour', a)->>'reference';
  perform pg_temp.job(a, c + interval '6 hours');
  perform pg_temp.eq('U6 no answer: recorded', billing.verify_unanswered(pref, c + interval '6 hours')->>'action', 'unanswered');
  insert into billing.payments_pause default values;
  perform pg_temp.fails('U6 paused: nothing recorded', format('select billing.verify_unanswered(%L, %L)', pref, c + interval '6 hours'), 'on hold');
  delete from billing.payments_pause;
  r := billing.account_state(a, c + interval '6 hours');
  perform pg_temp.eq('U6 running on, checking', r->>'state' || '/' || (r->>'past_due_reason'), 'past_due/checking');
  perform pg_temp.eq('U6 ... with the page to re-check', r->>'held_reference', pref);
  perform pg_temp.eq('U6 ... read', pg_temp.ps(pg_temp.pid(990160601), c + interval '6 hours', 'read_now'), 'true');
  perform pg_temp.fails('U6 restart refused, as the screen says',
    format('select billing.start_checkout(%L, ''home'', ''month'', 0, pg_temp.pids(''{990160601}''), %L)', a, c + interval '6 hours'), 'already running');
  r := billing.account_state(a, c + interval '24 hours 1 minute');
  perform pg_temp.eq('U6 a day on: ended', r->>'state' || '/' || (r->>'renewal_in_flight'), 'ended/false');
  perform pg_temp.eqt('U6 ... on the cutoff', r->>'access_ended_at', c);
  perform pg_temp.eq('U6 ... not read', pg_temp.ps(pg_temp.pid(990160601), c + interval '24 hours 1 minute', 'read_now'), 'false');
  perform pg_temp.eq('U6 still no answer after 24 hours: the page fails', billing.verify_unanswered(pref, c + interval '25 hours')->>'action', 'failed');
  perform pg_temp.ok('U6 ... marked as a timeout', (select status = 'failed' and gateway_response like 'timeout: %' and not hard_decline
    from billing.payment_attempts where reference = pref));
  perform pg_temp.ok('U6 ... with no email', not exists (select 1 from pg_temp.bo o2 join billing.payment_attempts pa on pa.id::text = o2.ref
    where pa.reference = pref));
  perform pg_temp.job(a, c + interval '25 hours');
  perform pg_temp.eq('U6 the job ends it on the cutoff', (pg_temp.sub(a)).status || '/' || ((pg_temp.sub(a)).ended_at = c)::text, 'ended/true');
  o := pg_temp.ob(a, 'plan_ended');
  perform pg_temp.eq('U6 the ended email does not say it wasn''t paid', billing.plan_ended_facts(pg_temp.mail(o.id))->>'paid_unknown', 'true');
  perform pg_temp.ok('U6 a restart goes ahead', billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990160601}'), c + interval '25 hours') ? 'invoice');
exception when others then perform pg_temp.ok('U6 runs', false, sqlerrm);
end $$;

-- U9 the day-14 saved-card try answered after the cutoff: the plan runs on meanwhile, then carries on
do $$
declare a uuid := pg_temp.acct('u9a'); pe timestamptz; c timestamptz; ref text;
begin
  pe := pg_temp.member(a, 'u9a', 990160901);
  c := pg_temp.cut(pe);
  perform pg_temp.job(a, pe, 'fail');
  perform pg_temp.job(a, billing.next_run_at(pe + interval '3 days'), 'fail');
  perform pg_temp.job(a, billing.next_run_at(pe + interval '7 days'), 'fail');
  ref := pg_temp.job(a, billing.next_run_at(pe + interval '14 days'));
  perform pg_temp.eq('U9 past the cutoff, no answer yet: running, checking',
    pg_temp.st(a, c + interval '2 hours', 'state') || '/' || pg_temp.st(a, c + interval '2 hours', 'past_due_reason'), 'past_due/checking');
  perform pg_temp.eq('U9 ... read', pg_temp.ps(pg_temp.pid(990160901), c + interval '2 hours', 'read_now'), 'true');
  perform pg_temp.job(a, c + interval '6 hours');
  perform pg_temp.eq('U9 the job leaves it', (pg_temp.sub(a)).status, 'past_due');
  perform pg_temp.eq('U9 ... no pay email past the pay-by date', pg_temp.guard(a, 'payment_failed', c + interval '6 hours'), 'past the pay-by date');
  perform pg_temp.eq('U9 paid before the cutoff, answered 7 hours on: applied', billing.apply_payment(ref, pg_temp.tx_ok(ref, 'AUTH_u9a')
    || jsonb_build_object('paid_at', billing.next_run_at(pe + interval '14 days') + interval '1 minute'), c + interval '7 hours')->>'action', 'applied');
  perform pg_temp.eq('U9 the plan carries on', pg_temp.st(a, c + interval '7 hours', 'state'), 'active');
exception when others then perform pg_temp.ok('U9 runs', false, sqlerrm);
end $$;

-- U10 a page held open past the cutoff and paid on it after the cutoff: too late, refunded
do $$
declare a uuid := pg_temp.acct('u10a'); pe timestamptz; c timestamptz; ref text; r jsonb;
begin
  pe := pg_temp.member(a, 'u10a', 990161001);
  c := pg_temp.cut(pe);
  perform pg_temp.job(a, pe, 'fail');
  ref := billing.begin_attempt(pg_temp.due(a), 'card_page', c - interval '1 hour', a)->>'reference';
  perform pg_temp.answer(ref, 'pending', c - interval '50 minutes');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref, 'AUTH_u10a') || jsonb_build_object('paid_at', c + interval '2 hours'), c + interval '2 hours');
  perform pg_temp.eq('U10 paid 2 hours after the cutoff: refunded', r->>'action' || '/' || (r->>'reason'), 'refund/stale');
  perform pg_temp.eq('U10 ... and the plan ends', pg_temp.st(a, c + interval '2 hours', 'state'), 'ended');
exception when others then perform pg_temp.ok('U10 runs', false, sqlerrm);
end $$;

-- U7 Paystack still says processing 24 hours after the cutoff: apply_payment fails the page too
do $$
declare a uuid := pg_temp.acct('u7a'); pe timestamptz; c timestamptz; ref text;
begin
  pe := pg_temp.member(a, 'u7a', 990160701);
  c := pg_temp.cut(pe);
  perform pg_temp.job(a, pe, 'fail');
  ref := billing.begin_attempt(pg_temp.due(a), 'card_page', c - interval '1 hour', a)->>'reference';
  perform pg_temp.answer(ref, 'pending', c - interval '50 minutes');
  perform pg_temp.job(a, c + interval '6 hours');
  perform pg_temp.eq('U7 still processing the morning after: pending', pg_temp.answer(ref, 'pending', c + interval '6 hours')->>'action', 'pending');
  perform pg_temp.eq('U7 still processing a day after: failed', pg_temp.answer(ref, 'pending', c + interval '25 hours')->>'action', 'failed');
  perform pg_temp.ok('U7 ... as a timeout, no hold', (select gateway_response like 'timeout: %' from billing.payment_attempts where reference = ref)
    and pg_temp.st(a, c + interval '25 hours', 'renewal_in_flight') = 'false');
exception when others then perform pg_temp.ok('U7 runs', false, sqlerrm);
end $$;

-- U8 what may still be paid: the owner's own bill, open, while its plan runs
do $$
declare a uuid := pg_temp.acct('u8a'); b uuid := pg_temp.acct('u8b'); pe timestamptz; c timestamptz; inv uuid; ref text;
begin
  pe := pg_temp.member(a, 'u8a', 990160801);
  perform pg_temp.member(b, 'u8b', 990160802);
  c := pg_temp.cut(pe);
  perform pg_temp.job(a, pe, 'fail');
  inv := pg_temp.due(a);
  perform pg_temp.fails('U8 someone else''s bill: no such bill',
    format('select billing.begin_attempt(%L, ''card_page'', %L, %L)', inv, pe + interval '1 day', b), 'no such bill');
  perform pg_temp.fails('U8 after the cutoff, before the job: no longer due',
    format('select billing.begin_attempt(%L, ''card_page'', %L, %L)', inv, c + interval '1 hour', a), 'no longer due');
  ref := billing.begin_attempt(inv, 'card_page', pe + interval '1 day', a)->>'reference';
  perform pg_temp.answer(ref, 'ok', pe + interval '1 day', 'AUTH_u8a');
  perform pg_temp.fails('U8 paid: already made',
    format('select billing.begin_attempt(%L, ''card_page'', %L, %L)', inv, pe + interval '1 day', a), 'already been made');
  perform pg_temp.eq('U8 the paid bill names its plan for the paid message',
    public.billing_v2('attempt_user', jsonb_build_object('reference', ref))->>'plan_name', 'Home');
  perform pg_temp.eq('U8 ... and that the plan did not change', public.billing_v2('attempt_user', jsonb_build_object('reference', ref))->>'changed', 'false');
exception when others then perform pg_temp.ok('U8 runs', false, sqlerrm);
end $$;


-- ---------------------------------------------------------------------------
-- P4 phase 4 review fixes. Each block records its own failure (also an error), so a run
-- against the code before the fixes lists every one of them.
-- ---------------------------------------------------------------------------
-- 2: the edge functions read the chosen plants from the database (0252 dropped plant_users.paused)
do $$
declare a uuid := pg_temp.acct('p402'); u uuid;
begin
  u := (select user_id from billing.accounts where id = a);
  perform pg_temp.link(a, 'p402', '{990070201,990070202}', pg_temp.t(0));
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990070201}'), pg_temp.t(0));
  perform pg_temp.eq('P4-2 chosen plants once live: the open seats', public.chosen_plant_ids(u)::text, pg_temp.pids('{990070201}')::text);
  perform pg_temp.ok('P4-2 ... for the service role only', not has_function_privilege('authenticated', 'public.chosen_plant_ids(uuid)', 'execute')
    and has_function_privilege('service_role', 'public.chosen_plant_ids(uuid)', 'execute'));
exception when others then perform pg_temp.ok('P4-2 runs', false, sqlerrm);
end $$;

-- 4: a new card on the card page turns active after it is saved: card-changed email
do $$
declare a uuid := pg_temp.acct('p404'); inv uuid; ref text;
begin
  perform pg_temp.member(a, 'p404', 990070401);
  inv := (billing.start_card_check(a, pg_temp.t(2))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(2))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(2), 'AUTH_new4');
  perform pg_temp.eq('P4-4 a new card: card-changed email queued for it', (pg_temp.ob(a, 'card_changed')).ref,
    (billing.active_method(a)).id::text);
  perform pg_temp.eq('P4-4 ... and it sends', pg_temp.guard(a, 'card_changed', pg_temp.t(2.01)), 'send');
exception when others then perform pg_temp.ok('P4-4 runs', false, sqlerrm);
end $$;

-- 6: a login's email in another case is the same login
do $$
declare a uuid := pg_temp.acct('p406'); u uuid;
begin
  u := (select user_id from billing.accounts where id = a);
  perform pg_temp.link_login(a, 'sunsynk', 'P406@Mail.test', null, '[{"id":990070601}]', pg_temp.t(0));
  perform pg_temp.link_login(a, 'sunsynk', 'p406@mail.TEST', null, '[{"id":990070601},{"id":990070602}]', pg_temp.t(0.1));
  perform pg_temp.eq('P4-6 the same login in another case: still one login', (select count(*)::text from plants.logins where account = a), '1');
  perform pg_temp.ok('P4-6 ... and the state knows it', (public.billing_links('state',
    jsonb_build_object('user', u, 'username', 'P406@MAIL.TEST'))->>'login_known')::boolean);
exception when others then perform pg_temp.ok('P4-6 runs', false, sqlerrm);
end $$;

-- 7: an open card page can still take money: verified before a saved card is charged
do $$
declare a uuid := pg_temp.acct('p407'); pe timestamptz; inv uuid; ref text; r jsonb;
begin
  pe := pg_temp.member(a, 'p407', 990070701);
  inv := (billing.pay_now(a, pe + interval '1 minute')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe + interval '1 minute')->>'reference';
  r := billing.begin_attempt(inv, 'saved_card', pe + interval '2 minutes');
  perform pg_temp.ok('P4-7 an open card page: asked about first', r->'verify' @> to_jsonb(ref) and not r ? 'reference');
  perform pg_temp.eq('P4-7 ... the page is not let go', (select status from billing.payment_attempts where reference = ref), 'pending');
  perform pg_temp.answer(ref, 'abandoned', pe + interval '3 minutes');
  r := billing.begin_attempt(inv, 'saved_card', pe + interval '3 minutes');
  perform pg_temp.ok('P4-7 the page abandoned: the saved card is charged', r ? 'reference' and r->>'auth_ref' is not null);
exception when others then perform pg_temp.ok('P4-7 runs', false, sqlerrm);
end $$;

-- 8: a hard decline on an upgrade asks for no new card; the card email only while past due
do $$
declare a uuid := pg_temp.acct('p408'); inv uuid; ref text;
begin
  perform pg_temp.member(a, 'p408', 990070801);
  perform pg_temp.link_login(a, 'sunsynk', 'p408', null, '[{"id":990070801},{"id":990070802},{"id":990070803}]', pg_temp.t(1));
  inv := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990070801,990070802,990070803}'), pg_temp.t(5))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'saved_card', pg_temp.t(5))->>'reference';
  perform pg_temp.answer(ref, 'hard', pg_temp.t(5));
  perform pg_temp.ok('P4-8 a hard decline on an upgrade: no card email', not exists (select 1 from pg_temp.bo where account = a and key = 'card_update'));
  perform billing.outbox_put(a, 'card_update', inv, null, 'card_update:p408', pg_temp.t(5), null, pg_temp.t(5));
  perform pg_temp.eq('P4-8 the card email waits for an unpaid renewal', pg_temp.guard(a, 'card_update', pg_temp.t(5.01)), 'not past due');
exception when others then perform pg_temp.ok('P4-8 runs', false, sqlerrm);
end $$;

-- 9: a refund written as processed is emailed, naming the card the payment came from
do $$
declare a uuid := pg_temp.acct('p409'); inv uuid; ref text; att uuid; rid uuid; o pg_temp.bo; b jsonb;
begin
  perform pg_temp.member(a, 'p409', 990070901);
  att := (select pa.id from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
           where i.account = a and i.kind = 'purchase' and pa.status = 'success');
  inv := (billing.start_card_check(a, pg_temp.t(2))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(2))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(2), 'AUTH_new9');
  insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, created_at, updated_at)
  values (att, 'RREF_p409', a, 1000, 'ZAR', 'manual', 'processed', pg_temp.t(3), pg_temp.t(3)) returning id into rid;
  o := pg_temp.ob(a, 'refund');
  perform pg_temp.eq('P4-9 a refund written processed: emailed', o.ref, rid::text);
  select x into b from jsonb_array_elements(pg_temp.take(500, pg_temp.t(3.02))) x where (x->>'id')::bigint = o.id;  -- a hand refund's email waits 15 minutes (SOLAR-831)
  perform pg_temp.eq('P4-9 ... naming the paid card, not the new one', b->'refund'->>'last4', 'p409');
exception when others then perform pg_temp.ok('P4-9 runs', false, sqlerrm);
end $$;

-- 11: a bill keeps the plan's name it was made with
do $$
declare a uuid := pg_temp.acct('p411'); o pg_temp.bo; b jsonb;
begin
  perform pg_temp.link(a, 'p411', '{990071101}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990071101}'), pg_temp.t(0));
  update billing.plans set name = 'Home Plus' where code = 'home';
  perform pg_temp.eq('P4-11 Payments: the name the bill was made with', billing.screen_state(a, pg_temp.t(1))->'bills'->0->>'plan_name', 'Home');
  o := pg_temp.ob(a, 'receipt');
  select x into b from jsonb_array_elements(pg_temp.take(500, pg_temp.t(0.01))) x where (x->>'id')::bigint = o.id;
  perform pg_temp.eq('P4-11 the receipt too', b->'bill'->>'plan_name', 'Home');
  update billing.plans set name = 'Home' where code = 'home';
exception when others then perform pg_temp.ok('P4-11 runs', false, sqlerrm);
end $$;

-- 14: the cancel date only when a chosen plant's history goes with it; still there once booked
do $$
declare a uuid := pg_temp.acct('p414a'); b uuid := pg_temp.acct('p414b'); c uuid := pg_temp.acct('p414c'); pe timestamptz;
begin
  perform pg_temp.link(a, 'p414a', '{990071401}', pg_temp.t(0));
  perform pg_temp.link(b, 'p414b', '{990071401}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990071401}'), pg_temp.t(0), 'AUTH_p414b');
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990071401}'), pg_temp.t(0), 'AUTH_p414a');
  perform pg_temp.eq('P4-14 every chosen plant kept by another account: no delete date',
    billing.screen_state(a, pg_temp.t(1))->>'if_cancelled_delete_at', null);
  pe := pg_temp.member(c, 'p414c', 990071402);
  perform billing.cancel(c, pg_temp.t(2));
  perform pg_temp.eqt('P4-14 cancel booked: the delete date stays for the email',
    billing.screen_state(c, pg_temp.t(2.01))->>'if_cancelled_delete_at', pe + interval '30 days');
exception when others then perform pg_temp.ok('P4-14 runs', false, sqlerrm);
end $$;

-- 15: kept-until and the reminder read the chosen plants only, the earliest date
do $$
declare a uuid := pg_temp.acct('p415a'); b uuid := pg_temp.acct('p415b');
begin
  perform pg_temp.link(a, 'p415a', '{990071501,990071502}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990071501}'), pg_temp.t(0));                -- week ends day 7
  perform pg_temp.link(b, 'p415b', '{990071502}', pg_temp.t(3));
  perform pg_temp.choose(b, pg_temp.pids('{990071502}'), pg_temp.t(3));                -- week ends day 10: kept later
  perform pg_temp.eqt('P4-15 kept until: the chosen plant''s date', billing.screen_state(a, pg_temp.t(11))->>'history_kept_until',
    pg_temp.t(37));
  perform billing.outbox_sweep(pg_temp.t(21) + interval '1 hour');
  perform pg_temp.eqt('P4-15 the reminder names it', to_timestamp((pg_temp.ob(a, 'history_delete_soon')).ref::bigint)::text, pg_temp.t(37));
exception when others then perform pg_temp.ok('P4-15 runs', false, sqlerrm);
end $$;

-- 16: a week that ended long before the first sweep (the switch-over) gets no week-ended email
do $$
declare a uuid := pg_temp.acct('p416');
begin
  perform pg_temp.link(a, 'p416', '{990071601}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990071601}'), pg_temp.t(0));
  perform billing.outbox_sweep(pg_temp.t(20));
  perform pg_temp.ok('P4-16 week over 13 days ago: no week-ended email', (pg_temp.ob(a, 'trial_ended')).id is null);
exception when others then perform pg_temp.ok('P4-16 runs', false, sqlerrm);
end $$;

-- 17: a claimed plant keeps its name (no login lists it)
do $$
declare a uuid := pg_temp.acct('p417');
begin
  perform plants.claim(a, 'sunsynk', '990071701', 'Gran''s house', pg_temp.t(0));
  perform pg_temp.eq('P4-17 a claimed plant is named', pg_temp.pp(a, pg_temp.t(0.1), pg_temp.pid(990071701), 'name'), 'Gran''s house');
exception when others then perform pg_temp.ok('P4-17 runs', false, sqlerrm);
end $$;

-- 19: the delete job checks with one clock after its lock: a payment started after the job's
-- start holds the plant. Real time here (clock_timestamp), not the test's December clock.
do $$
declare a uuid := pg_temp.acct('p419'); t0 timestamptz := now() - interval '60 days'; inv uuid;
begin
  perform pg_temp.link(a, 'p419', '{990071901}', t0);
  perform pg_temp.choose(a, pg_temp.pids('{990071901}'), t0);                          -- kept until 23 days ago
  perform pg_temp.agg(pg_temp.pid(990071901), t0 + interval '1 day');
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990071901}'), clock_timestamp())->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page', clock_timestamp());
  perform billing.delete_due(now() - interval '1 hour');
  perform pg_temp.ok('P4-19 a payment after the job''s start: the history waits', pg_temp.has_agg(pg_temp.pid(990071901))
    and (pg_temp.purged(pg_temp.pid(990071901)) is null));
exception when others then perform pg_temp.ok('P4-19 runs', false, sqlerrm);
end $$;

-- 20: the login-check wrapper is not callable from the app
do $$
begin
  perform pg_temp.ok('P4-20 link_login_allowed: service role only',
    not has_function_privilege('authenticated', 'public.link_login_allowed(uuid, text)', 'execute')
    and not has_function_privilege('anon', 'public.link_login_allowed(uuid, text)', 'execute')
    and has_function_privilege('service_role', 'public.link_login_allowed(uuid, text)', 'execute'));
exception when others then perform pg_temp.ok('P4-20 runs', false, sqlerrm);
end $$;
-- ===========================================================================
-- Final review fixes (FR). Each block fails on ddd6e1c.
-- ===========================================================================
-- FR1 a replaced card page Paystack could still settle blocks a saved-card charge
do $$
declare a uuid := pg_temp.acct('fr1'); b uuid := pg_temp.acct('fr1b'); pe timestamptz; inv uuid; inv2 uuid; ref text; r jsonb;
begin
  perform pg_temp.member(a, 'fr1', 990090101);
  perform pg_temp.link_login(a, 'sunsynk', 'fr1', null, '[{"id":990090101},{"id":990090102},{"id":990090103}]', pg_temp.t(1));
  inv := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990090101,990090102}'), pg_temp.t(5))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(5))->>'reference';
  inv2 := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990090101,990090102,990090103}'), pg_temp.t(5) + interval '1 minute')->>'invoice')::uuid;
  perform pg_temp.ok('FR1 the old page is never handed back', inv2 <> inv
    and (select replaced_at is not null and status = 'pending' from billing.payment_attempts where reference = ref));
  r := billing.begin_attempt(inv2, 'saved_card', pg_temp.t(5) + interval '2 minutes');
  perform pg_temp.ok('FR1 a replaced page still payable: asked about first, nothing charged',
    r->'verify' @> to_jsonb(ref) and not r ? 'reference');
  perform pg_temp.answer(ref, 'pending', pg_temp.t(5) + interval '3 minutes');
  r := billing.begin_attempt(inv2, 'saved_card', pg_temp.t(5) + interval '3 minutes');
  perform pg_temp.ok('FR1 ... still payable after the verify: still waits', r ? 'verify' and not r ? 'reference');
  perform pg_temp.answer(ref, 'abandoned', pg_temp.t(5) + interval '4 minutes');
  r := billing.begin_attempt(inv2, 'saved_card', pg_temp.t(5) + interval '4 minutes');
  perform pg_temp.ok('FR1 Paystack says it cannot pay: the saved card is charged', r ? 'reference');

  -- the renewal job waits too
  pe := pg_temp.member(b, 'fr1b', 990090111);
  perform pg_temp.link_login(b, 'sunsynk', 'fr1b', null, '[{"id":990090111},{"id":990090112},{"id":990090113}]', pg_temp.t(1));
  inv := (billing.upgrade(b, 'family', 0, pg_temp.pids('{990090111,990090112}'), pe - interval '2 days')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe - interval '2 days')->>'reference';
  perform billing.upgrade(b, 'family', 0, pg_temp.pids('{990090111,990090112,990090113}'), pe - interval '2 days' + interval '1 minute');
  perform pg_temp.ok('FR1 renewal: a replaced page still payable holds the charge', pg_temp.job(b, pe) is null);
  perform pg_temp.answer(ref, 'abandoned', pe + interval '1 hour');
  perform pg_temp.ok('FR1 renewal: charged once Paystack says it cannot pay', pg_temp.job(b, pe + interval '1 hour') is not null);
exception when others then perform pg_temp.ok('FR1 runs', false, sqlerrm);
end $$;

-- FR2 a cancelled plan has no next billing date to switch
do $$
declare a uuid := pg_temp.acct('fr2');
begin
  perform pg_temp.member(a, 'fr2', 990090201);
  perform billing.cancel(a, pg_temp.t(2));
  perform pg_temp.fails('FR2 switch_interval refuses a cancelled plan',
    format('select billing.switch_interval(%L, ''year'', %L)', a, pg_temp.t(3)), 'cancelled');
exception when others then perform pg_temp.ok('FR2 runs', false, sqlerrm);
end $$;

-- FR3 the same login typed in another case updates the stored row
do $$
declare a uuid := pg_temp.acct('fr3'); u uuid; l1 uuid; l2 uuid;
begin
  u := (select user_id from billing.accounts where id = a);
  l1 := public.account_upsert(u, 'FR3@Mail.test', 'tok1', 1);
  l2 := public.account_upsert(u, 'fr3@mail.TEST', 'tok2', 2);
  perform pg_temp.ok('FR3 another case: the same stored login, updated in place', l1 = l2
    and (select count(*) = 1 from plants.logins where user_id = u)
    and (select access_token = 'tok2' from plants.logins where id = l1));
exception when others then perform pg_temp.ok('FR3 runs', false, sqlerrm);
end $$;

-- FR4 live linking is one transaction: a refused login leaves no row and no secret
do $$
declare a uuid := pg_temp.acct('fr4'); u uuid; l uuid; secrets bigint;
begin
  u := (select user_id from billing.accounts where id = a);
  l := public.link_login_live(u, 'fr4@mail.test', 'tok', 1, 'refresh-fr4', '[{"id":990090401,"name":"A"}]');
  perform pg_temp.ok('FR4 a new login: stored, its secret kept, in billing under the same id',
    exists (select 1 from plants.logins where id = l and account = a)
    and (select refresh_secret_id is not null from plants.logins where id = l));
  perform pg_temp.choose(a, pg_temp.pids('{990090401}'), now());                       -- the week starts: one login only
  secrets := (select count(*) from vault.secrets);
  perform pg_temp.fails('FR4 a second login in the week: refused',
    format('select public.link_login_live(%L, ''fr4-other@mail.test'', ''tok'', 1, ''refresh-x'', ''[{"id":990090402}]'')', u), 'one login');
  perform pg_temp.ok('FR4 ... no login row and no secret left behind',
    not exists (select 1 from plants.logins where user_id = u and username = 'fr4-other@mail.test')
    and (select count(*) from vault.secrets) = secrets);
exception when others then perform pg_temp.ok('FR4 runs', false, sqlerrm);
end $$;

-- FR5 a share claim: billing decides and the link row is written with it
-- FR6 the share removed in the inverter cloud releases the claim
do $$
declare a uuid := pg_temp.acct('fr5a'); b uuid := pg_temp.acct('fr5b'); c uuid := pg_temp.acct('fr5c');
        ua uuid; ub uuid; uc uuid; l uuid; sh uuid;
begin
  select user_id into ua from billing.accounts where id = a;
  select user_id into ub from billing.accounts where id = b;
  select user_id into uc from billing.accounts where id = c;
  sh := pg_temp.share_login();
  -- A reads plant 990090501 through A's own login
  l := pg_temp.link(a, 'fr5a', '{990090501}', pg_temp.t(0)); perform pg_temp.stored(l);
  perform pg_temp.eq('FR5 another user''s own-login row does not block the claim',
    pg_temp.share_claim_live(ub, sh, 990090501, 'Shared'), 'claimed');
  perform pg_temp.ok('FR5 ... billing and the link row agree',
    (select account = b from plants.claims where plant = pg_temp.pid(990090501))
    and exists (select 1 from plants.user_plants where plant_id = pg_temp.pid(990090501) and user_id = ub and via_share));
  perform pg_temp.fails('FR5 a second claimant: taken',
    format('select pg_temp.share_claim_live(%L, %L, 990090501, ''x'')', uc, sh), 'taken');
  perform pg_temp.ok('FR5 ... and no link row for it', not exists (select 1 from plants.user_plants where plant_id = pg_temp.pid(990090501) and user_id = uc));
  -- B's week over unpaid: ended. A claim B holds is repaired; a new plant is refused.
  update billing.accounts set trial_started_at = now() - interval '10 days', trial_ends_at = now() - interval '3 days' where id = b;
  delete from plants.login_plants where login = sh and plant = pg_temp.pid(990090501);
  perform pg_temp.eq('FR5 ended: the claim it holds is repaired', pg_temp.share_claim_live(ub, sh, 990090501, 'Shared'), 'claimed');
  perform pg_temp.fails('FR5 ended: a new plant is refused',
    format('select pg_temp.share_claim_live(%L, %L, 990090502, ''x'')', ub, sh), 'without a plan');

  -- FR6: gone from the share login's list for over 50 minutes
  update plants.login_plants set missing_since = now() - interval '1 hour' where login = sh and plant = pg_temp.pid(990090501);
  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.ok('FR6 the share removed: the billing claim goes', not exists (select 1 from plants.claims where plant = pg_temp.pid(990090501)));
  perform pg_temp.eq('FR6 ... and someone else may claim it', pg_temp.share_claim_live(uc, sh, 990090501, 'Shared'), 'claimed');
exception when others then perform pg_temp.ok('FR5 runs', false, sqlerrm);
end $$;

-- SH1 a share missing from the share login's list (from share-tests.sql, SOLAR-673): one
--     miss is forgiven and the plant is still read; a second miss an hour on stops it and
--     queues one share_removed; back in the list, it waits for its owner to claim it again
-- SH2 the share login in Logins lists only the caller's plants; removing it keeps the share
--     login, and a user with no claim on it may not remove it (42501)
-- SH3 a lapsed share claim is taken over by another user
do $$
declare a uuid := pg_temp.acct('sh1a'); b uuid := pg_temp.acct('sh1b'); ua uuid; ub uuid; sh uuid; err text;
begin
  select user_id into ua from billing.accounts where id = a;
  select user_id into ub from billing.accounts where id = b;
  sh := pg_temp.share_login();
  perform pg_temp.eq('SH1 claimed', pg_temp.share_claim_live(ub, sh, 990092001, 'Shared'), 'claimed');
  perform pg_temp.pay(b, 'home', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, pg_temp.pids('{990092001}'), now() - interval '1 day');
  perform pg_temp.eq('SH1 read through the share login', pg_temp.lane_of(pg_temp.pid(990092001), now()), sh::text);

  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.ok('SH1 first miss: noted', (select share_missing_at is not null and share_gone_at is null
                                                 from plants.user_plants where plant_id = pg_temp.pid(990092001) and user_id = ub));
  perform pg_temp.eq('SH1 ... and still read', pg_temp.lane_of(pg_temp.pid(990092001), now()), sh::text);
  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.ok('SH1 a second miss within the hour: still read', (select share_gone_at is null
                                                 from plants.user_plants where plant_id = pg_temp.pid(990092001) and user_id = ub));

  update plants.login_plants set missing_since = now() - interval '1 hour' where login = sh and plant = pg_temp.pid(990092001);
  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.ok('SH1 missing an hour: stopped (the claim is released, R8)', not exists (select 1
                                                 from plants.user_plants where plant_id = pg_temp.pid(990092001) and user_id = ub));
  perform pg_temp.eq('SH1 ... one share_removed queued',
    (select count(*)::text from public.email_queue where kind = 'share_removed' and plant_id = pg_temp.pid(990092001) and user_id = ub), '1');
  perform pg_temp.eq('SH1 ... and not read', pg_temp.lane_of(pg_temp.pid(990092001), now()), '<not read>');

  perform pg_temp.share_sync(sh, '{990092001}');
  perform pg_temp.ok('SH1 back in the list: waits for a claim', not exists (select 1
                                                 from plants.user_plants where plant_id = pg_temp.pid(990092001) and user_id = ub));
  perform pg_temp.eq('SH1 ... still not read', pg_temp.lane_of(pg_temp.pid(990092001), now()), '<not read>');
  perform pg_temp.eq('SH1 claimed again', pg_temp.share_claim_live(ub, sh, 990092001, 'Shared'), 'claimed');
  perform pg_temp.ok('SH1 ... live again', (select share_gone_at is null and share_missing_at is null
                                                 from plants.user_plants where plant_id = pg_temp.pid(990092001) and user_id = ub));
  perform pg_temp.eq('SH1 ... and read', pg_temp.lane_of(pg_temp.pid(990092001), now()), sh::text);
  perform pg_temp.eq('SH1 claiming it again while live: yours', pg_temp.share_claim_live(ub, sh, 990092001, 'Shared'), 'yours');

  -- SH2: A claims another plant on the same share login; B sees only B's
  perform pg_temp.eq('SH2 A claims another plant', pg_temp.share_claim_live(ua, sh, 990092002, 'Other'), 'claimed');
  perform set_config('request.jwt.claims', json_build_object('sub', ub, 'role', 'authenticated')::text, true);
  perform pg_temp.eq('SH2 B''s Logins: the share login, B''s plant only',
    (select l.kind || ':' || (select string_agg(x->>'plant_id', ',') from jsonb_array_elements(l.plants) x)
       from public.api_logins() l where l.account_id = sh), 'share:' || pg_temp.pid(990092001));
  perform public.api_link_remove(sh);
  perform pg_temp.eq('SH2 B removed it: B''s link row goes',
    (select count(*)::text from plants.user_plants where plant_id = pg_temp.pid(990092001)), '0');
  perform pg_temp.ok('SH2 ... the share login stays', exists (select 1 from plants.logins where id = sh));
  perform pg_temp.eq('SH2 ... A''s claim stays',
    (select count(*)::text from plants.user_plants where plant_id = pg_temp.pid(990092002) and user_id = ua), '1');
  -- B holds no claim on the share login now: removing it again is refused
  begin
    perform public.api_link_remove(sh);
    err := 'no error';
  exception when others then err := sqlstate;
  end;
  perform pg_temp.eq('SH2 no claim: removing the share login refused', err, '42501');
  perform set_config('request.jwt.claims', '', true);

  -- SH3 A's claim lapses (share removed); B takes it over: A's row goes, one live claim
  update plants.login_plants set missing_since = now() - interval '1 hour' where login = sh and plant = pg_temp.pid(990092002);
  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.ok('SH3 A''s claim lapsed (released, R8)', not exists (select 1 from plants.user_plants where plant_id = pg_temp.pid(990092002) and user_id = ua));
  perform pg_temp.eq('SH3 B claims the lapsed share', pg_temp.share_claim_live(ub, sh, 990092002, 'Other'), 'claimed');
  perform pg_temp.eq('SH3 ... A''s row goes', (select count(*)::text from plants.user_plants where plant_id = pg_temp.pid(990092002) and user_id = ua), '0');
  perform pg_temp.eq('SH3 ... one live claim', (select count(*)::text from plants.user_plants
                                                  where plant_id = pg_temp.pid(990092002) and via_share and share_gone_at is null), '1');
exception when others then perform set_config('request.jwt.claims', '', true); perform pg_temp.ok('SH1-SH3 runs', false, sqlerrm);
end $$;

-- FR7 removing a login or a claim deletes the history nothing keeps, at once
do $$
declare a uuid := pg_temp.acct('fr7'); b uuid := pg_temp.acct('fr7b'); l uuid;
begin
  l := pg_temp.link(a, 'fr7', '{990090701}', pg_temp.t(0));
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990090701}'), pg_temp.t(0));
  perform pg_temp.agg(pg_temp.pid(990090701), pg_temp.t(0));
  perform plants.remove_login(a, l, pg_temp.t(1));
  perform pg_temp.ok('FR7 remove_login: history deleted now', not pg_temp.has_agg(pg_temp.pid(990090701))
    and (pg_temp.purged(pg_temp.pid(990090701)) is not null));
  perform plants.claim(b, 'sunsynk', '990090702', 'Shared', pg_temp.t(0));
  perform pg_temp.pay(b, 'home', 'month', pg_temp.t(0));
  perform pg_temp.choose(b, pg_temp.pids('{990090702}'), pg_temp.t(0));
  perform pg_temp.agg(pg_temp.pid(990090702), pg_temp.t(0));
  perform plants.unclaim(b, pg_temp.pids('{990090702}'), pg_temp.t(1));
  perform pg_temp.ok('FR7 unclaim: history deleted now', not pg_temp.has_agg(pg_temp.pid(990090702))
    and (pg_temp.purged(pg_temp.pid(990090702)) is not null));
exception when others then perform pg_temp.ok('FR7 runs', false, sqlerrm);
end $$;

-- FR9 the cancel date compares the deadlines after the cancel, not who keeps the plant today
do $$
declare a uuid := pg_temp.acct('fr9a'); b uuid := pg_temp.acct('fr9b');
begin
  perform pg_temp.link(b, 'fr9b', '{990090901}', pg_temp.t(0));
  perform pg_temp.choose(b, pg_temp.pids('{990090901}'), pg_temp.t(0));                 -- b's free week, to day 7
  perform pg_temp.link(a, 'fr9a', '{990090901}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990090901}'), pg_temp.t(0), 'AUTH_fr9a');
  perform pg_temp.eqt('FR9 kept by a free week that ends first: this plan''s date decides',
    billing.screen_state(a, pg_temp.t(1))->>'if_cancelled_delete_at', (pg_temp.sub(a)).period_end + interval '30 days');
exception when others then perform pg_temp.ok('FR9 runs', false, sqlerrm);
end $$;

-- FR11 a card made active again gets its own card-changed email, timed by the activation
do $$
declare a uuid := pg_temp.acct('fr11'); c1 text; c2 text;
begin
  perform pg_temp.member(a, 'fr11', 990091101);                          -- card AUTH_fr11 on day 0
  perform billing.save_method(a, pg_temp.tx_ok('x', 'AUTH_fr11b'), pg_temp.t(3));
  perform billing.save_method(a, pg_temp.tx_ok('x', 'AUTH_fr11'), pg_temp.t(10));
  perform billing.save_method(a, pg_temp.tx_ok('x', 'AUTH_fr11b'), pg_temp.t(20));
  select id::text into c1 from billing.payment_methods where auth_ref = 'AUTH_fr11';
  select id::text into c2 from billing.payment_methods where auth_ref = 'AUTH_fr11b';
  perform pg_temp.ok('FR11 the old card again: emailed from its activation',
    exists (select 1 from pg_temp.bo where account = a and key = 'card_changed' and ref = c1
               and not_before = pg_temp.t(10) and expires_at = pg_temp.t(12)));
  perform pg_temp.eq('FR11 one email per activation', (select count(*)::text from pg_temp.bo
    where account = a and key = 'card_changed' and ref = c2), '2');
exception when others then perform pg_temp.ok('FR11 runs', false, sqlerrm);
end $$;

-- ===========================================================================
-- Verify review fixes (each block fails without its fix)
-- ===========================================================================
-- V1 a replaced card page Paystack still calls pending after 24 h stays pending and blocks
--    the saved-card charge (fix 1)
do $$
declare a uuid := pg_temp.acct('v1'); i1 uuid; i2 uuid; ref text; r jsonb;
begin
  perform pg_temp.link(a, 'v1', '{990100101,990100102,990100103}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990100101}'), pg_temp.t(0), 'AUTH_v1');
  i1 := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990100101,990100102}'), pg_temp.t(5))->>'invoice')::uuid;
  ref := billing.begin_attempt(i1, 'card_page', pg_temp.t(5))->>'reference';
  i2 := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990100101,990100102,990100103}'), pg_temp.t(5))->>'invoice')::uuid;
  perform pg_temp.answer(ref, 'pending', pg_temp.t(5) + interval '25 hours');
  perform pg_temp.eq('V1 a card page still pending after 24 h: pending, not failed',
    (select status from billing.payment_attempts where reference = ref), 'pending');
  r := billing.begin_attempt(i2, 'saved_card', pg_temp.t(5) + interval '25 hours');
  perform pg_temp.ok('V1 ... the saved card is not charged while it may still pay', r ? 'verify' and r->'verify' ? ref, r::text);
  perform pg_temp.answer(ref, 'abandoned', pg_temp.t(5) + interval '26 hours');
  perform pg_temp.ok('V1 Paystack says abandoned: the saved card is charged',
    billing.begin_attempt(i2, 'saved_card', pg_temp.t(5) + interval '26 hours') ? 'reference');
exception when others then perform pg_temp.ok('V1 runs', false, sqlerrm);
end $$;

-- V12 a share removed in the inverter cloud: reading stops, the seat and the history stay (fix 12)
do $$
declare b uuid := pg_temp.acct('v12'); ub uuid; sh uuid;
begin
  select user_id into ub from billing.accounts where id = b;
  sh := pg_temp.share_login();
  perform pg_temp.eq('V12 claimed', pg_temp.share_claim_live(ub, sh, 990101201, 'Shared'), 'claimed');
  perform pg_temp.pay(b, 'home', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, pg_temp.pids('{990101201}'), now() - interval '1 day');
  perform pg_temp.agg(pg_temp.pid(990101201), now() - interval '1 hour');
  update plants.login_plants set missing_since = now() - interval '1 hour' where login = sh and plant = pg_temp.pid(990101201);
  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.ok('V12 the claim goes', not exists (select 1 from plants.claims where plant = pg_temp.pid(990101201)));
  perform pg_temp.eq('V12 reading stops', pg_temp.pp(b, now(), pg_temp.pid(990101201), 'read_now'), 'false');
  perform pg_temp.ok('V12 the seat stays', exists (select 1 from billing.seats where account = b and plant = pg_temp.pid(990101201) and closed_at is null));
  perform pg_temp.ok('V12 the history stays', pg_temp.has_agg(pg_temp.pid(990101201))
    and (pg_temp.purged(pg_temp.pid(990101201)) is null));
  perform pg_temp.ok('V12 logged', exists (select 1 from billing.account_events where account = b and actor = 'share_gone' and kind = 'unclaim'));
exception when others then perform pg_temp.ok('V12 runs', false, sqlerrm);
end $$;

-- V13 a share claim on a plant the user reads through their own login: 'yours', no claim row (fix 13)
do $$
declare a uuid := pg_temp.acct('v13'); ua uuid; l uuid; sh uuid;
begin
  select user_id into ua from billing.accounts where id = a;
  sh := pg_temp.share_login();
  l := pg_temp.link(a, 'v13', '{990101301}', pg_temp.t(0)); perform pg_temp.stored(l);
  perform pg_temp.eq('V13 own login: yours', pg_temp.share_claim_live(ua, sh, 990101301, 'Mine'), 'yours');
  perform pg_temp.ok('V13 ... and no claim row without a share route', not exists (select 1 from plants.claims where plant = pg_temp.pid(990101301)));
exception when others then perform pg_temp.ok('V13 runs', false, sqlerrm);
end $$;

-- V15 a chosen plant whose history is already deleted does not give the cancel a date (fix 15)
do $$
declare a uuid := pg_temp.acct('v15');
begin
  perform pg_temp.member(a, 'v15', 990101501);
  insert into billing.plant_facts (plant, history_purged_at) values (pg_temp.pid(990101501), pg_temp.t(1)) on conflict (plant) do update set history_purged_at = excluded.history_purged_at;
  perform pg_temp.eq('V15 only a purged plant chosen: no cancel date',
    coalesce(billing.screen_state(a, pg_temp.t(2))->>'if_cancelled_delete_at', 'null'), 'null');
exception when others then perform pg_temp.ok('V15 runs', false, sqlerrm);
end $$;

-- V16 another account's booked drop keeps a plant to its billing date only; a grant-only
--     account to its grant's end (fix 16)
do $$
declare b uuid := pg_temp.acct('v16b'); c uuid := pg_temp.acct('v16c'); pe timestamptz;
begin
  pe := pg_temp.member(b, 'v16b', 990101601);
  update billing.seats set drop_at_period_end = true where account = b and plant = pg_temp.pid(990101601);
  perform pg_temp.eqt('V16 a booked drop: its billing date, no days after',
    billing.kept_by_others_until(gen_random_uuid(), pg_temp.pid(990101601), pg_temp.t(1))::text, pe);
  perform pg_temp.link(c, 'v16c', '{990101602}', pg_temp.t(0));
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (c, 5, 'comped', pg_temp.t(0), pg_temp.t(40));
  perform pg_temp.choose(c, pg_temp.pids('{990101602}'), pg_temp.t(0));
  perform pg_temp.eqt('V16 grant only: its end, then the days kept',
    billing.kept_by_others_until(gen_random_uuid(), pg_temp.pid(990101602), pg_temp.t(1))::text, pg_temp.t(70));
exception when others then perform pg_temp.ok('V16 runs', false, sqlerrm);
end $$;

-- V17 cards switched back and forth within the hour: one email, for the card active now (fix 17)
do $$
declare a uuid := pg_temp.acct('v17'); c2 text; o1 pg_temp.bo; o2 pg_temp.bo;
begin
  perform pg_temp.member(a, 'v17', 990101701);                            -- AUTH_v17 on day 0
  perform billing.save_method(a, pg_temp.tx_ok('x', 'AUTH_v17b'), pg_temp.t(3));
  perform billing.save_method(a, pg_temp.tx_ok('x', 'AUTH_v17'), pg_temp.t(3) + interval '1 hour');
  perform billing.save_method(a, pg_temp.tx_ok('x', 'AUTH_v17b'), pg_temp.t(3) + interval '2 hours');
  select id::text into c2 from billing.payment_methods where auth_ref = 'AUTH_v17b';
  select * into o1 from pg_temp.bo where account = a and key = 'card_changed' and ref = c2 and not_before = pg_temp.t(3);
  select * into o2 from pg_temp.bo where account = a and key = 'card_changed' and ref = c2 and not_before = pg_temp.t(3) + interval '2 hours';
  perform pg_temp.eq('V17 the card active again later: its first email dropped', billing.outbox_guard(pg_temp.mail(o1.id), pg_temp.t(3) + interval '3 hours'), 'card replaced');
  perform pg_temp.eq('V17 ... its latest one sent', coalesce(billing.outbox_guard(pg_temp.mail(o2.id), pg_temp.t(3) + interval '3 hours'), 'send'), 'send');
exception when others then perform pg_temp.ok('V17 runs', false, sqlerrm);
end $$;

-- ===========================================================================
-- Verify 2 fixes (each block fails without its fix)
-- ===========================================================================
-- W3 a share removed: the plant leaves what the user sees and what the emails read; it
--    comes back with the share (fix 3). W4 it keeps its name and may stay chosen (fix 4)
do $$
declare b uuid := pg_temp.acct('w3'); ub uuid; sh uuid; r jsonb;
begin
  select user_id into ub from billing.accounts where id = b;
  sh := pg_temp.share_login();
  perform pg_temp.share_claim_live(ub, sh, 990110301, 'Gran');
  perform pg_temp.pay(b, 'home', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, pg_temp.pids('{990110301}'), now() - interval '1 day');
  perform set_config('request.jwt.claims', json_build_object('sub', ub, 'role', 'authenticated')::text, true);
  perform pg_temp.ok('W3 shared and chosen: seen', pg_temp.pid(990110301) = any (public.chosen_plant_ids(ub))
    and exists (select 1 from public.my_plant_ids() x where x = pg_temp.pid(990110301)));
  update plants.login_plants set missing_since = now() - interval '1 hour' where login = sh and plant = pg_temp.pid(990110301);
  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.ok('W3 share removed: the emails no longer read it', not pg_temp.pid(990110301) = any (public.chosen_plant_ids(ub)));
  perform pg_temp.ok('W3 ... and the user no longer sees it', not exists (select 1 from public.my_plant_ids() x where x = pg_temp.pid(990110301)));
  perform pg_temp.eq('W4 ... it keeps its name', pg_temp.pp(b, now(), pg_temp.pid(990110301), 'name'), 'Gran');
  insert into plants.claims (plant, account, claimed_at, plant_name) values (pg_temp.pid(990110301), b, now(), 'Gran');
  perform pg_temp.ok('W3 the share back: seen again', pg_temp.pid(990110301) = any (public.chosen_plant_ids(ub))
    and exists (select 1 from public.my_plant_ids() x where x = pg_temp.pid(990110301)));
  perform set_config('request.jwt.claims', '', true);
exception when others then perform set_config('request.jwt.claims', '', true); perform pg_temp.ok('W3 runs', false, sqlerrm);
end $$;

do $$
declare b uuid := pg_temp.acct('w4'); ub uuid; sh uuid; r jsonb;
begin
  select user_id into ub from billing.accounts where id = b;
  sh := pg_temp.share_login();
  perform pg_temp.share_claim_live(ub, sh, 990110401, 'Gran');
  perform pg_temp.pay(b, 'home', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, pg_temp.pids('{990110401}'), now() - interval '1 day');
  update plants.login_plants set missing_since = now() - interval '1 hour' where login = sh and plant = pg_temp.pid(990110401);
  perform pg_temp.share_sync(sh, '{}');
  perform pg_temp.eq('W4 a share removed: it keeps its name', pg_temp.pp(b, now(), pg_temp.pid(990110401), 'name'), 'Gran');
  perform pg_temp.ok('W4 ... and an upgrade may keep it', billing.final_choice(b, pg_temp.pids('{990110401}'), 5) = pg_temp.pids('{990110401}'));
  perform pg_temp.fails('W4 a plant never chosen still needs a route',
    format('select billing.final_choice(%L, %L, 5)', b, pg_temp.pids('{990110499}')), 'not on this account');
  r := billing.set_chosen_plants(b, pg_temp.pids('{990110401}'), now());
  perform pg_temp.ok('W4 saving the pick with it still chosen is allowed',
    exists (select 1 from billing.seats where account = b and plant = pg_temp.pid(990110401) and closed_at is null));
exception when others then perform pg_temp.ok('W4 runs', false, sqlerrm);
end $$;

-- W5 a cancelled plan is not upgraded: Keep first (fix 5)
do $$
declare a uuid := pg_temp.acct('w5');
begin
  perform pg_temp.member(a, 'w5', 990110501);
  perform billing.cancel(a, pg_temp.t(2));
  perform pg_temp.fails('W5 upgrade on a cancelled plan refused',
    format('select billing.upgrade(%L, %L, 0, %L, %L)', a, 'family', pg_temp.pids('{990110501}'), pg_temp.t(3)), 'the plan is cancelled');
exception when others then perform pg_temp.ok('W5 runs', false, sqlerrm);
end $$;

-- W11 a booked interval switch undone: the email says undone, not booked (fix 11)
do $$
declare a uuid := pg_temp.acct('w11'); e2 bigint;
begin
  perform pg_temp.member(a, 'w11', 990111101);
  perform pg_temp.old_yearly(a, pg_temp.t(2));
  perform billing.switch_interval(a, 'month', pg_temp.t(2) + interval '1 minute');
  select id into e2 from billing.account_events where account = a and kind = 'switch_interval' order by at desc, id desc limit 1;
  perform pg_temp.eq('W11 the switch: booked', (select key from pg_temp.bo where account = a and ref <> e2::text
    and key in ('change_booked', 'change_undone')), 'change_booked');
  perform pg_temp.eq('W11 its undo: undone', (select key from pg_temp.bo where account = a and ref = e2::text), 'change_undone');
exception when others then perform pg_temp.ok('W11 runs', false, sqlerrm);
end $$;

-- W12 new readings on a deleted plant: it has history again (fix 12)
do $$
declare a uuid := pg_temp.acct('w12'); l uuid; r jsonb;
begin
  l := pg_temp.link(a, 'w12', '{990111201}', pg_temp.t(0));
  perform pg_temp.stored(l);
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990111201}'), pg_temp.t(0), 'AUTH_w12');
  insert into billing.plant_facts (plant, history_purged_at) values (pg_temp.pid(990111201), pg_temp.t(1)) on conflict (plant) do update set history_purged_at = excluded.history_purged_at;
  r := public.poll_commit_v2(jsonb_build_object(pg_temp.pid(990111201)::text, pg_temp.ver(pg_temp.pid(990111201))), l, extract(epoch from pg_temp.t(2))::bigint,
         jsonb_build_array(jsonb_build_object('plant_id', pg_temp.pid(990111201), 'ts', extract(epoch from pg_temp.t(2))::bigint, 'sn', 'W12', 'carried', false, 'pv_w', 5)),
         '[]', '[]', '[]', '[]', null, null, pg_temp.t(2));
  perform pg_temp.ok('W12 written', r->>'refused' = '[]' and pg_temp.has_agg(pg_temp.pid(990111201)), r::text);
  perform pg_temp.ok('W12 no longer marked deleted', (pg_temp.purged(pg_temp.pid(990111201)) is null));
exception when others then perform pg_temp.ok('W12 runs', false, sqlerrm);
end $$;

-- W13 a plan from us ended: the screens know it was not the free week (fix 13)
do $$
declare c uuid := pg_temp.acct('w13');
begin
  perform pg_temp.link(c, 'w13', '{990111301}', pg_temp.t(0));
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (c, 2, 'comped', pg_temp.t(0), pg_temp.t(10));
  perform pg_temp.choose(c, pg_temp.pids('{990111301}'), pg_temp.t(0));
  perform pg_temp.eq('W13 grant ended', billing.screen_state(c, pg_temp.t(12))->>'grant_ended', 'true');
  perform pg_temp.eq('W13 ... while it runs: not ended', billing.screen_state(c, pg_temp.t(5))->>'grant_ended', 'false');
exception when others then perform pg_temp.ok('W13 runs', false, sqlerrm);
end $$;

-- X1 a plant another account holds, or one with a payment on its way, keeps its history through a
--    share release and a relink (verify 3 fix 1).
--    The direct releases run in a block that is rolled back; then the owners remove the share
--    through the app (api_link_remove): their seats close and the history still stays.
do $$
declare a uuid := pg_temp.acct('x1a'); b uuid := pg_temp.acct('x1b'); c uuid := pg_temp.acct('x1c');
        ua uuid; uc uuid; sh uuid; lb uuid; inv uuid; res jsonb := '[]'; x jsonb;
begin
  select user_id into ua from billing.accounts where id = a;
  select user_id into uc from billing.accounts where id = c;
  sh := pg_temp.share_login();
  -- 990120101: shared to A, who chooses it; B holds it through its own login and plan (no plant_users row of B's)
  perform pg_temp.share_claim_live(ua, sh, 990120101, 'Gran');
  perform pg_temp.choose(a, pg_temp.pids('{990120101}'), now() - interval '2 days');
  lb := pg_temp.link(b, 'x1b', '{990120101}', now() - interval '2 days');
  perform pg_temp.stored(lb);
  perform pg_temp.pay(b, 'home', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, pg_temp.pids('{990120101}'), now() - interval '1 day');
  perform pg_temp.agg(pg_temp.pid(990120101), now() - interval '1 hour');
  -- 990120102: shared to C, who chooses it and is paying for it now (card page open)
  perform pg_temp.share_claim_live(uc, sh, 990120102, 'Aunt');
  perform pg_temp.choose(c, pg_temp.pids('{990120102}'), now() - interval '2 days');
  perform pg_temp.agg(pg_temp.pid(990120102), now() - interval '1 hour');
  inv := (billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990120102}'), now())->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page', now());
  perform pg_temp.ok('X1 A and C each hold a seat on their shared plant', (select count(*) = 2 from billing.seats
    where (account, plant) in ((a, pg_temp.pid(990120101)), (c, pg_temp.pid(990120102))) and closed_at is null));

  begin
    perform plants.unclaim(a, array[pg_temp.pid(990120101)]);
    perform plants.unclaim(c, array[pg_temp.pid(990120102)]);
    perform plants.list_seen(lb, '[{"id": 990120101, "name": "Gran"}, {"id": 990120102, "name": "Aunt"}]', now(), 'relink');
    res := res || jsonb_build_object('l', 'X1 relink: B''s plant keeps its history', 'p', pg_temp.has_agg(pg_temp.pid(990120101)));
    res := res || jsonb_build_object('l', 'X1 relink: the plant being paid for keeps its history', 'p', pg_temp.has_agg(pg_temp.pid(990120102)));
    raise exception 'x1 undo';
  exception when others then
    if sqlerrm <> 'x1 undo' then res := res || jsonb_build_object('l', 'X1 direct releases run', 'p', false, 'd', sqlerrm); end if;
  end;
  for x in select * from jsonb_array_elements(res) loop
    perform pg_temp.ok(x->>'l', (x->>'p')::boolean, x->>'d');
  end loop;

  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform public.api_link_remove(sh);
  perform set_config('request.jwt.claims', json_build_object('sub', uc, 'role', 'authenticated')::text, true);
  perform public.api_link_remove(sh);
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.ok('X1 removed in the app: both seats closed as login_removed', (select count(*) = 2 from billing.seats
    where (account, plant) in ((a, pg_temp.pid(990120101)), (c, pg_temp.pid(990120102))) and close_reason = 'login_removed' and closed_at is not null));
  perform pg_temp.ok('X1 ... B''s plant is still protected, by B alone', (billing.plant_state(pg_temp.pid(990120101), now())->>'protected')::boolean);
  perform pg_temp.ok('X1 ... B''s plant keeps its history', pg_temp.has_agg(pg_temp.pid(990120101)));
  perform pg_temp.ok('X1 ... the plant being paid for keeps its history', pg_temp.has_agg(pg_temp.pid(990120102)));
  perform plants.list_seen(lb, '[{"id": 990120101, "name": "Gran"}, {"id": 990120102, "name": "Aunt"}]', now(), 'relink');
  perform pg_temp.ok('X1 ... B relinks both plants', (select count(*) = 2 from plants.user_plants where account_id = lb
    and user_id = (select user_id from billing.accounts where id = b) and plant_id in (pg_temp.pid(990120101), pg_temp.pid(990120102))));
  perform pg_temp.ok('X1 ... and both keep their history', pg_temp.has_agg(pg_temp.pid(990120101)) and pg_temp.has_agg(pg_temp.pid(990120102)));
exception when others then perform set_config('request.jwt.claims', '', true); perform pg_temp.ok('X1 runs', false, sqlerrm);
end $$;

-- X3 a report on a plant the account no longer reaches (share removed) is not queued; one it
--    reaches is (verify 3 fix 3).
create function pg_temp.x3(p_tag text) returns text language plpgsql as $$
declare b uuid := pg_temp.acct('x3' || p_tag); ub uuid; sh uuid; p bigint := pg_temp.pid(990120300 + length(p_tag)); out text := '';
begin
  select user_id into ub from billing.accounts where id = b;
  sh := pg_temp.share_login();
  perform pg_temp.share_claim_live(ub, sh, (select vendor_id::bigint from plants.plants where id = p), 'Gran');
  perform pg_temp.pay(b, 'home', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, array[p], now() - interval '1 day');
  insert into public.email_queue (user_id, plant_id, kind, key) values (ub, p, 'report_week', 'report_week:x3a' || p_tag);
  if not exists (select 1 from public.email_queue where key = 'report_week:x3a' || p_tag) then out := out || 'reachable plant: no report; '; end if;
  update plants.login_plants set missing_since = now() - interval '1 hour' where login = sh and plant = p;
  perform pg_temp.share_sync(sh, '{}');
  insert into public.email_queue (user_id, plant_id, kind, key) values (ub, p, 'report_week', 'report_week:x3b' || p_tag);
  if exists (select 1 from public.email_queue where key = 'report_week:x3b' || p_tag) then out := out || 'share removed: report queued; '; end if;
  return nullif(out, '');
end $$;
do $$
declare e text;
begin
  e := pg_temp.x3('');
  perform pg_temp.ok('X3 report only on a plant the account reaches', e is null, e);
exception when others then perform pg_temp.ok('X3 runs', false, sqlerrm);
end $$;

-- X8 the interval it already has, nothing booked: no write, no event, no email (verify 3 fix 8);
--    a repeat click on a booked switch: no version bump, no new event, the first email stays (verify 4 fix 4)
do $$
declare a uuid := pg_temp.acct('x8'); v bigint; sv bigint; n int;
begin
  perform pg_temp.member(a, 'x8', 990120801);
  select version into v from billing.accounts where id = a;
  perform billing.switch_interval(a, 'month', pg_temp.t(2));
  perform pg_temp.ok('X8 nothing changed: no event, no version bump',
    not exists (select 1 from billing.account_events where account = a and kind = 'switch_interval')
    and (select version from billing.accounts where id = a) = v);
  perform pg_temp.eq('X8 nothing changed: no email', (select string_agg(key, ',') from pg_temp.bo where account = a
    and key like 'change%'), null);
  perform pg_temp.old_yearly(a, pg_temp.t(2));
  select a2.version, (pg_temp.sub(a)).version, (select count(*) from pg_temp.bo o where o.account = a)
    into v, sv, n from billing.accounts a2 where a2.id = a;
  perform billing.switch_interval(a, 'year', pg_temp.t(2) + interval '1 minute');
  perform pg_temp.ok('X8 repeat click: no version bump, one event',
    (select version from billing.accounts where id = a) = v and (pg_temp.sub(a)).version = sv
    and (select count(*) from billing.account_events where account = a and kind = 'switch_interval') = 1,
    format('versions %s/%s', (select version from billing.accounts where id = a), v));
  perform pg_temp.ok('X8 repeat click: the first email stays',
    (select count(*) from pg_temp.bo o where o.account = a) = n and n > 0
    and exists (select 1 from pg_temp.bo o where o.account = a and o.key = 'change_booked' and o.status = 'queued'),
    (select string_agg(key, ',') from pg_temp.bo where account = a));
exception when others then perform pg_temp.ok('X8 runs', false, sqlerrm);
end $$;

-- X9 a plant gone from login L1 shows under L1 (its Remove deletes it); a plant that came
--    through the share is marked shared, one from a login is not (verify 3 fix 9)
do $$
declare b uuid := pg_temp.acct('x9'); ub uuid; sh uuid; l uuid; ss jsonb;
begin
  select user_id into ub from billing.accounts where id = b;
  sh := pg_temp.share_login();
  l := pg_temp.link(b, 'x9', '{990120901,990120902}', now() - interval '2 days');
  perform pg_temp.share_claim_live(ub, sh, 990120903, 'Gran');
  perform pg_temp.pay(b, 'family', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, pg_temp.pids('{990120901,990120902,990120903}'), now() - interval '1 day');
  update plants.login_plants set gone_at = now() - interval '1 hour' where login = l and plant = pg_temp.pid(990120902);
  ss := billing.screen_state(b, now());
  perform pg_temp.eq('X9 gone from L1: shown under L1', (select e->>'gone_logins' from jsonb_array_elements(ss->'plants') e
    where (e->>'plant')::bigint = pg_temp.pid(990120902)), jsonb_build_array(l)::text);
  perform pg_temp.eq('X9 claimed plant: shared', pg_temp.pp(b, now(), pg_temp.pid(990120903), 'name') || ' ' || (select e->>'shared'
    from jsonb_array_elements(ss->'plants') e where (e->>'plant')::bigint = pg_temp.pid(990120903)), 'Gran true');
  perform pg_temp.eq('X9 a login''s plant: not shared', (select e->>'shared' from jsonb_array_elements(ss->'plants') e
    where (e->>'plant')::bigint = pg_temp.pid(990120901)), 'false');
exception when others then perform pg_temp.ok('X9 runs', false, sqlerrm);
end $$;

-- the sender's drops for these keys, as key=reason
create function pg_temp.dropped(p_user uuid, p_keys text[]) returns text language sql as $$
  select string_agg(q.key || '=' || o.drop_reason, ',' order by q.key) from msg.outbox o join public.email_queue q on q.id = o.event_id
   where q.user_id = p_user and q.key = any (p_keys) and o.status = 'dropped'
$$;

-- Y2 a queued report is checked again when sent (msg_email_take, bulk lane): a plant let go, a
--    plant gone from its login, then the plan ended: those reports are dropped with a reason, the
--    rest go (verify 4 fix 2). Fresh rows for each take: a taken row is leased, so a second take
--    would miss it either way.
do $$
declare b uuid := pg_temp.acct('y2'); ub uuid; l uuid; got text;
begin
  select user_id into ub from billing.accounts where id = b;
  l := pg_temp.link(b, 'y2', '{990130201,990130202,990130203}', now() - interval '2 days');
  perform pg_temp.pay(b, 'family', 'month', now() - interval '1 day');
  perform pg_temp.choose(b, pg_temp.pids('{990130201,990130202,990130203}'), now() - interval '1 day');
  insert into public.email_queue (user_id, plant_id, kind, key) values
    (ub, pg_temp.pid(990130201), 'report_week', 'report_week:y2a'), (ub, pg_temp.pid(990130202), 'report_week', 'report_week:y2b'),
    (ub, pg_temp.pid(990130203), 'report_week', 'report_week:y2c'), (ub, null, 'report_month', 'report_month:y2');
  perform pg_temp.eq('Y2 the reports wait in the bulk lane', (select count(*)::text from msg.outbox o join public.email_queue q
    on q.id = o.event_id where q.user_id = ub and o.lane = 'bulk' and o.status = 'queued' and o.not_before <= now()), '4');
  update billing.seats set closed_at = now(), close_reason = 'switched' where account = b and plant = pg_temp.pid(990130202);
  update plants.login_plants set gone_at = now() where login = l and plant = pg_temp.pid(990130203);
  select string_agg(t.key, ',' order by t.key) into got from public.msg_email_take(100000, 'bulk') t where t.user_id = ub;
  perform pg_temp.eq('Y2 let go and gone from its login: dropped when sent', got, 'report_month:y2,report_week:y2a');
  perform pg_temp.eq('Y2 ... each with its reason', pg_temp.dropped(ub, '{report_week:y2b,report_week:y2c}'),
    'report_week:y2b=report not wanted,report_week:y2c=report not wanted');
  insert into public.email_queue (user_id, plant_id, kind, key) values
    (ub, pg_temp.pid(990130201), 'report_week', 'report_week:y2d'), (ub, null, 'report_month', 'report_month:y2e');
  perform billing.end_sub((pg_temp.sub(b)).id, now(), 'test', now(), 'test');
  select string_agg(t.key, ',' order by t.key) into got from public.msg_email_take(100000, 'bulk') t where t.user_id = ub;
  perform pg_temp.eq('Y2 plan ended: no report sent', got, null);
  perform pg_temp.eq('Y2 ... both dropped as not wanted', pg_temp.dropped(ub, '{report_month:y2e,report_week:y2d}'),
    'report_month:y2e=report not wanted,report_week:y2d=report not wanted');
exception when others then perform pg_temp.ok('Y2 runs', false, sqlerrm);
end $$;

-- Y3 screen_state: logins lists only the logins that list the plant now, gone_logins the
--    ones it went from; a plant gone from two logins, and one gone from a login then
--    claimed through the share; remove_login closes what the pop-up names (verify 4 fix 3)
do $$
declare b uuid := pg_temp.acct('y3'); ub uuid; sh uuid; l1 uuid; l2 uuid; ss jsonb; r jsonb;
begin
  select user_id into ub from billing.accounts where id = b;
  sh := pg_temp.share_login();
  perform pg_temp.pay(b, 'family', 'month', now() - interval '2 days');
  l1 := pg_temp.link(b, 'y3a', '{990130301,990130302}', now() - interval '2 days');
  l2 := pg_temp.link(b, 'y3b', '{990130301}', now() - interval '2 days' + interval '1 second');
  perform pg_temp.choose(b, pg_temp.pids('{990130301,990130302}'), now() - interval '1 day');
  update plants.login_plants set gone_at = now() - interval '1 hour' where plant in (pg_temp.pid(990130301), pg_temp.pid(990130302));
  -- the link row of a plant gone from the user's own login (gone_at set above) stays in plants.login_plants
  perform pg_temp.eq('Y3 a plant gone from the own login can be claimed', pg_temp.share_claim_live(ub, sh, 990130302, 'Gran'), 'claimed');
  ss := billing.screen_state(b, now());
  perform pg_temp.eq('Y3 gone from two logins: no live login, both gone',
    (select (e->'logins')::text || ' ' || (e->'gone_logins')::text from jsonb_array_elements(ss->'plants') e
      where (e->>'plant')::bigint = pg_temp.pid(990130301)), '[] ' || jsonb_build_array(l1, l2)::text);
  perform pg_temp.eq('Y3 gone from a login, then claimed: no live login, claimed',
    (select (e->'logins')::text || ' ' || (e->'gone_logins')::text || ' ' || (e->>'claimed') from jsonb_array_elements(ss->'plants') e
      where (e->>'plant')::bigint = pg_temp.pid(990130302)), '[] ' || jsonb_build_array(l1)::text || ' true');
  begin
    r := plants.remove_login(b, l1, now());
    perform pg_temp.eq('Y3 removing L1 closes the plant gone from both, not the claimed one',
      (select string_agg(plant::text, ',' order by plant) from billing.seats where account = b and close_reason = 'login_removed'), '990130301');
    raise exception 'y3 undo';
  exception when others then if sqlerrm <> 'y3 undo' then raise; end if;
  end;
exception when others then perform pg_temp.ok('Y3 runs', false, sqlerrm);
end $$;

-- Y8 undoing a booked downgrade on Family with extra places keeps them (no extras sent: the
--    ones it has) (verify 4 fix 8)
do $$
declare a uuid := pg_temp.acct('y8');
begin
  perform pg_temp.member(a, 'y8', 990130801, 'family');
  update billing.subscriptions set extra_places = 2 where id = (pg_temp.sub(a)).id;
  perform billing.downgrade(a, 'home', null, '{}', pg_temp.t(2));
  perform pg_temp.ok('Y8 Home booked', (pg_temp.sub(a)).next_extra_places = 0 and (pg_temp.sub(a)).next_price is not null);
  perform billing.downgrade(a, 'family', null, '{}', pg_temp.t(3));
  perform pg_temp.ok('Y8 undo keeps the extra places',
    (pg_temp.sub(a)).extra_places = 2 and (pg_temp.sub(a)).next_extra_places is null and (pg_temp.sub(a)).next_price is null,
    format('extra %s, next extra %s, next price %s', (pg_temp.sub(a)).extra_places, (pg_temp.sub(a)).next_extra_places, (pg_temp.sub(a)).next_price));
exception when others then perform pg_temp.ok('Y8 runs', false, sqlerrm);
end $$;

-- Z2 a report goes without its free-week line: stored with it, sent without it (verify 5 fix 2)
do $$
declare b uuid := pg_temp.acct('z2'); ub uuid; q bigint; d jsonb;
begin
  select user_id into ub from billing.accounts where id = b;
  perform pg_temp.pay(b, 'home', 'month', now() - interval '1 day');
  insert into public.email_queue (user_id, kind, key, data) values (ub, 'report_month', 'report_month:z2', '{"freeWeekEnds": true, "month": "z2"}')
  returning id into q;
  perform pg_temp.ok('Z2 the stored report has its free-week line', (select data ? 'freeWeekEnds' from public.email_queue where id = q));
  select t.data into d from public.msg_email_take(100000, 'bulk') t where t.event_id = q;
  perform pg_temp.eq('Z2 ... sent without it, the rest as stored', (d - 'brandName')::text, '{"month": "z2"}');
exception when others then perform pg_temp.ok('Z2 runs', false, sqlerrm);
end $$;

-- Z6 the screen state carries a payment on its way per plant (verify 5 fix 6)
do $$
declare a uuid := pg_temp.acct('z6'); inv uuid; ss jsonb;
begin
  perform pg_temp.link(a, 'z6', '{990130601}', now() - interval '1 hour');
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990130601}'), now())->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page', now());
  ss := billing.screen_state(a, now());
  perform pg_temp.eq('Z6 a plant with a payment on its way: payment_hold',
    (select e->>'payment_hold' from jsonb_array_elements(ss->'plants') e where (e->>'plant')::bigint = pg_temp.pid(990130601)), 'true');
exception when others then perform pg_temp.ok('Z6 runs', false, sqlerrm);
end $$;

-- Z7 a card saved from Paystack's answer: the brand without Paystack's trailing space, so
-- "Visa •••• 4081" has one space and the Visa logo shows (seen in a test-key payment, 2026-11-23)
do $$
declare a uuid := pg_temp.acct('z7'); pm uuid;
begin
  pm := billing.save_method(a, ('{"customer":{"email":"z7@state.test"},"authorization":{"authorization_code":"AUTH_z7","reusable":true,"card_type":"visa ","last4":"4081","exp_month":"12","exp_year":"' || (pg_temp.y() + 4) || '"}}')::jsonb, now());
  perform pg_temp.eq('Z7 saved card brand trimmed', (select card_type from billing.payment_methods where id = pm), 'visa');
exception when others then perform pg_temp.ok('Z7 runs', false, sqlerrm);
end $$;

-- Z8 an ended account still holding a seat on a plant another account pays for: it no
-- longer sees that plant (its seat never closes, so it would see the payer's readings and
-- edit its settings for good); its own plant stays visible for its 30 days (final review, Neon)
do $$
declare a uuid := pg_temp.acct('z8a'); b uuid := pg_temp.acct('z8b'); ua uuid; ub uuid;
begin
  select user_id into ua from billing.accounts where id = a;
  select user_id into ub from billing.accounts where id = b;
  perform pg_temp.link(b, 'z8b', '{990140001,990140002}', now() - interval '50 days');
  perform pg_temp.pay(b, 'home', 'month', now() - interval '41 days');
  perform pg_temp.choose(b, pg_temp.pids('{990140001,990140002}'), now() - interval '41 days');
  -- cancelled: the job ends the plan at its date, 10 days ago
  update billing.subscriptions set cancel_at_period_end = true where account = b;
  perform billing.run_one((select id from billing.subscriptions where account = b), now());
  perform pg_temp.link(a, 'z8a', '{990140001}', now() - interval '2 days');
  perform pg_temp.pay(a, 'home', 'month', now() - interval '1 day');
  perform pg_temp.choose(a, pg_temp.pids('{990140001}'), now() - interval '1 day');
  perform pg_temp.eq('Z8 b has ended', pg_temp.st(b, now(), 'state'), 'ended');
  perform set_config('request.jwt.claims', json_build_object('sub', ub, 'role', 'authenticated')::text, true);
  perform pg_temp.ok('Z8 ended: the plant another account pays for is not seen',
    not exists (select 1 from public.my_plant_ids() x where x = pg_temp.pid(990140001)));
  perform pg_temp.ok('Z8 ended: its own plant is seen while its history is kept',
    exists (select 1 from public.my_plant_ids() x where x = pg_temp.pid(990140002)));
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform pg_temp.ok('Z8 the payer sees it', exists (select 1 from public.my_plant_ids() x where x = pg_temp.pid(990140001)));
  perform set_config('request.jwt.claims', '', true);
exception when others then perform set_config('request.jwt.claims', '', true); perform pg_temp.ok('Z8 runs', false, sqlerrm);
end $$;

-- Z9 a reminder for a user with no email settings row yet: it carries an unsubscribe token,
-- so the email has its unsubscribe link and header (final review, Neon)
do $$
declare a uuid := pg_temp.acct('z9'); x jsonb;
begin
  perform pg_temp.link(a, 'z9', '{990140101}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990140101}'), pg_temp.t(0));
  delete from public.email_prefs where user_id = (select user_id from billing.accounts where id = a);
  perform billing.outbox_sweep(pg_temp.t(7.1));
  select e into x from jsonb_array_elements(pg_temp.take(5000, pg_temp.t(7.1))) e
   where e->>'key' = 'trial_ended' and e->>'user' = (select user_id::text from billing.accounts where id = a);
  perform pg_temp.ok('Z9 reminder handed out', x is not null, 'none');
  perform pg_temp.ok('Z9 ... with an unsubscribe token', x->>'unsub_token' is not null, coalesce(x::text, 'none'));
exception when others then perform pg_temp.ok('Z9 runs', false, sqlerrm);
end $$;

-- Z10 the payments pause (billing.payments_pause, go-live review): while it is set the daily run
--    charges nothing and no try, Paystack notice or payment goes through, so they come again later
do $$
begin
  -- a try under way holds the pause's share lock from before its check, so a pause waits for it
  -- (go-live review, Astra)
  perform pg_temp.ok('Z10 begin_attempt and run lock the pause before reading it', (
    select bool_and(strpos(prosrc, 'lock table billing.payments_pause in share mode') between 1
                    and strpos(prosrc, 'exists (select 1 from billing.payments_pause)'))
      from pg_proc where oid in ('billing.begin_attempt(uuid,text,timestamptz,uuid)'::regprocedure, 'billing.run_batch(timestamptz,boolean)'::regprocedure)));
  insert into billing.payments_pause default values;
  perform pg_temp.eq('Z10 paused: the follow-up does nothing', public.billing_v2('follow_up')->>'busy', 'true');
  perform pg_temp.eq('Z10 paused: the daily run charges nothing', billing.run()->>'busy', 'true');
  perform pg_temp.fails('Z10 paused: no new try starts', $q$select billing.begin_attempt(
    (select id from billing.invoices where status = 'open' limit 1), 'card_page')$q$, 'on hold');
  perform pg_temp.fails('Z10 paused: a Paystack notice is refused', $q$select billing.event_begin('paystack', 'charge.success', 'psh_z10', 'success', '{}')$q$, 'on hold');
  perform pg_temp.fails('Z10 paused: a payment is not applied', $q$select billing.apply_payment('psh_z10', '{"status": "success"}')$q$, 'on hold');
  delete from billing.payments_pause;
exception when others then perform pg_temp.ok('Z10 runs', false, sqlerrm);
end $$;

-- Z11 the account delete takes the writers' locks in their order before the account (final
--     review, Astra; billing-lock-test.mjs races it): read from the function the database runs
do $$
declare body text := pg_get_functiondef('public.api_account_delete()'::regprocedure); at int[]; l text;
begin
  foreach l in array array['pg_advisory_xact_lock_shared(3, 0)', 'union select account_id from plants.user_plants',
    'pg_advisory_xact_lock(1, hashtext(acc.id::text))', 'where l.user_id = uid order by lp.login, lp.plant for update of lp', 'billing.delete_account('] loop
    at := at || strpos(body, l);
  end loop;
  perform pg_temp.ok('Z11 api_account_delete takes each lock, in order, before the account',
    0 <> all (at) and at = (select array_agg(x order by x) from unnest(at) x), at::text);
end $$;

-- Z12 the website's prices (api_offer, anon): the launch offer and the list prices (final fix 13)
do $$
declare o jsonb;
begin
  update billing.offers set max_members = null where code = 'launch';
  o := public.api_offer();
  perform pg_temp.ok('Z12 the website may read the prices', has_function_privilege('anon', 'public.api_offer()', 'execute'));
  perform pg_temp.eq('Z12 the launch offer', o->'offer'->>'id', 'launch');
  perform pg_temp.eq('Z12 Home monthly at launch', (o->'prices'->'monthly'->>'home')::numeric::text, '49');
  perform pg_temp.eq('Z12 Home monthly list', (o->'listPrices'->'monthly'->>'home')::numeric::text, '99');
  perform pg_temp.eq('Z12 Family yearly at launch', (o->'prices'->'yearly'->>'family')::numeric::text, '990');
  perform pg_temp.eq('Z12 Family yearly list', (o->'listPrices'->'yearly'->>'family')::numeric::text, '1990');
exception when others then perform pg_temp.ok('Z12 runs', false, sqlerrm);
end $$;

-- ---------------------------------------------------------------------------
-- R the reminder 3 days before an unpaid plan ends (0276, SOLAR-654): from 08:00 local on the
-- third day before the pay-by day, once per bill, only with no try left and no other payment
-- email for the bill in the last 3 days; waits while a payment may land or another email is
-- queued. Each block records its own failure.
-- ---------------------------------------------------------------------------
-- from when it may go: 08:00 local, 3 days before the pay-by day
create function pg_temp.rem_from(pe timestamptz) returns timestamptz language sql immutable as $$
  select (((pg_temp.cut(pe) at time zone 'Africa/Johannesburg')::date - 3) + time '08:00') at time zone 'Africa/Johannesburg'
$$;
create function pg_temp.rem(p_acc uuid, p_at timestamptz) returns text language sql as $$
  select coalesce(c.stop, c.wait, 'go') from billing.payment_reminder_check(p_acc, pg_temp.due(p_acc), p_at) c
$$;
create function pg_temp.sent(p_acc uuid, p_key text, p_at timestamptz) returns void language sql as $$
  select pg_temp.done(b.id, p_at) from pg_temp.bo b where b.account = p_acc and b.key = p_key
$$;

-- R1 refused card: queued once from 08:00 local, held while a card page is open, dropped once paid
do $$
declare a uuid := pg_temp.acct('r1a'); pe timestamptz; w timestamptz; o pg_temp.bo; pref text;
begin
  pe := pg_temp.member(a, 'r1a', 990170101);
  perform pg_temp.job(a, pe, 'hard');
  perform pg_temp.sent(a, 'card_update', pe + interval '1 minute');
  w := pg_temp.rem_from(pe);
  perform pg_temp.eqt('R1 from 08:00 local, 3 days before the pay-by day', w::text, pg_temp.cut(pe) - interval '3 days' - interval '16 hours' + interval '1 millisecond');
  perform pg_temp.eq('R1 a minute before: too early', pg_temp.rem(a, w - interval '1 minute'), 'too early');
  perform billing.outbox_sweep(w - interval '1 minute');
  perform pg_temp.ok('R1 ... nothing queued', pg_temp.ob(a, 'payment_reminder') is null);
  perform billing.outbox_sweep(w);
  o := pg_temp.ob(a, 'payment_reminder');
  perform pg_temp.ok('R1 queued at 08:00 for the open renewal bill', o.invoice = pg_temp.due(a) and o.not_before = w and o.status = 'queued');
  perform pg_temp.ok('R1 ... no stored expiry: the check reads the cutoff at send time', o.expires_at is null);
  perform pg_temp.eq('R1 ... dropped once past the cutoff', pg_temp.guard(a, 'payment_reminder', pg_temp.cut(pe)), 'not past due');
  perform pg_temp.ok('R1 ... always sent (not a reminders-setting email)', not (select reminder from billing.outbox_kinds where key = 'payment_reminder'));
  perform billing.outbox_sweep(w + interval '1 hour');
  perform pg_temp.eq('R1 queued once per bill', (select count(*)::text from pg_temp.bo where account = a and key = 'payment_reminder'), '1');
  perform pg_temp.eq('R1 sends', pg_temp.guard(a, 'payment_reminder', w), 'send');
  perform pg_temp.ok('R1 taken', o.id = any (pg_temp.taken(w)));
  pref := billing.begin_attempt(pg_temp.due(a), 'card_page', w + interval '10 minutes', a)->>'reference';
  perform pg_temp.eq('R1 a card page open: waits', pg_temp.rem(a, w + interval '15 minutes'), 'payment under way');
  perform pg_temp.ok('R1 ... held, not taken, not dropped', not o.id = any (pg_temp.taken(w + interval '15 minutes'))
    and (pg_temp.ob(a, 'payment_reminder')).status = 'queued');
  perform pg_temp.answer(pref, 'fail', w + interval '20 minutes');
  perform pg_temp.ok('R1 the page failed: taken again', o.id = any (pg_temp.taken(w + interval '25 minutes')));
  pref := billing.begin_attempt(pg_temp.due(a), 'card_page', w + interval '30 minutes', a)->>'reference';
  perform pg_temp.answer(pref, 'ok', w + interval '31 minutes');
  perform pg_temp.eq('R1 paid: dropped', pg_temp.guard(a, 'payment_reminder', w + interval '32 minutes'), 'bill settled');
  perform pg_temp.ok('R1 not callable by signed-in users',
    not has_function_privilege('authenticated', 'billing.payment_reminder_check(uuid, uuid, timestamptz)', 'execute'));
exception when others then perform pg_temp.ok('R1 runs', false, sqlerrm);
end $$;

-- R2 no card: waits while the due email is queued; goes once that email failed. Sent: none for 3 days
do $$
declare a uuid := pg_temp.acct('r2a'); b uuid := pg_temp.acct('r2b'); pe timestamptz; w timestamptz;
begin
  pe := pg_temp.member(a, 'r2a', 990170201);
  update billing.payment_methods set active = false, disabled_reason = 'replaced' where account = a;
  perform pg_temp.job(a, pe);
  w := pg_temp.rem_from(pe);
  perform pg_temp.eq('R2 the due email still queued: waits', pg_temp.rem(a, w), 'payment email waiting');
  perform billing.outbox_sweep(w);
  perform pg_temp.ok('R2 ... nothing queued', pg_temp.ob(a, 'payment_reminder') is null);
  update msg.outbox set status = 'failed', done_at = now() where channel = 'email' and event_id in (select id from pg_temp.bo where account = a and key = 'payment_due');
  perform billing.outbox_sweep(w + interval '1 minute');
  perform pg_temp.ok('R2 the due email failed: queued', (pg_temp.ob(a, 'payment_reminder')).status = 'queued');

  pe := pg_temp.member(b, 'r2b', 990170202);
  update billing.payment_methods set active = false, disabled_reason = 'replaced' where account = b;
  perform pg_temp.job(b, pe);
  w := pg_temp.rem_from(pe);
  perform pg_temp.sent(b, 'payment_due', w - interval '1 day');
  perform pg_temp.eq('R2 a payment email sent a day before: not sent', pg_temp.rem(b, w), 'payment email sent');
  perform pg_temp.eq('R2 ... 3 days after it: goes', pg_temp.rem(b, w + interval '2 days 1 minute'), 'go');
exception when others then perform pg_temp.ok('R2 runs', false, sqlerrm);
end $$;

-- R3 soft decline: a try is coming, so no reminder; after the last try its own email covers it
do $$
declare a uuid := pg_temp.acct('r3a'); pe timestamptz; w timestamptz; last timestamptz;
begin
  pe := pg_temp.member(a, 'r3a', 990170301);
  perform pg_temp.job(a, pe, 'fail');
  perform pg_temp.job(a, billing.next_run_at(pe + interval '3 days'), 'fail');
  perform pg_temp.job(a, billing.next_run_at(pe + interval '7 days'), 'fail');
  w := pg_temp.rem_from(pe);
  perform pg_temp.eq('R3 retrying: a try is coming', pg_temp.rem(a, w), 'a try is coming');
  perform billing.outbox_sweep(w);
  perform pg_temp.ok('R3 ... nothing queued', pg_temp.ob(a, 'payment_reminder') is null);
  last := billing.next_run_at(pe + interval '14 days');
  perform pg_temp.job(a, last, 'fail');
  update msg.outbox set status = 'failed', done_at = now() where channel = 'email' and event_id in (select id from pg_temp.bo where account = a and key = 'payment_failed');
  perform pg_temp.eq('R3 last try failed, card kept, its email failed: waits out the billing run',
    pg_temp.rem(a, ((last at time zone 'UTC')::date + time '06:02') at time zone 'UTC'), 'billing run');
  perform pg_temp.eq('R3 ... then goes', pg_temp.rem(a, ((last at time zone 'UTC')::date + time '06:06') at time zone 'UTC'), 'go');
  perform pg_temp.sent(a, 'payment_failed', last + interval '1 minute');
  perform pg_temp.eq('R3 the last try failed and its email went: not sent', pg_temp.rem(a, last + interval '3 hours'), 'payment email sent');
  perform pg_temp.eq('R3 after the cutoff: never', pg_temp.rem(a, pg_temp.cut(pe) + interval '1 minute'), 'not past due');
exception when others then perform pg_temp.ok('R3 runs', false, sqlerrm);
end $$;

-- ===========================================================================
-- SOLAR-659 (0277): a removed plant waits on the delete list
-- ===========================================================================
do $$
declare a uuid := pg_temp.acct('h659'); u uuid; l uuid; r jsonb;
begin
  alter table private.history_delete_queue disable trigger t659_drain;
  select user_id into u from billing.accounts where id = a;
  l := pg_temp.link(a, 'h659', '{990065901,990065902}', pg_temp.t(40)); perform pg_temp.stored(l);
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(40));
  perform pg_temp.choose(a, pg_temp.pids('{990065901}'), pg_temp.t(40));
  perform pg_temp.agg(pg_temp.pid(990065901), pg_temp.t(40));
  perform pg_temp.ok('H1 read before', (billing.plant_state(pg_temp.pid(990065901), pg_temp.t(40))->>'read_now')::boolean);
  r := pg_temp.choose(a, pg_temp.pids('{990065902}'), pg_temp.t(40.1));
  perform pg_temp.ok('H1 switched out: listed, rows not gone in the request',
    private.history_deleting(pg_temp.pid(990065901)) and pg_temp.has_agg(pg_temp.pid(990065901)));
  perform pg_temp.ok('H1 ... marked deleted at once', (pg_temp.purged(pg_temp.pid(990065901)) is not null));
  perform pg_temp.eq('H1 ... the account state says deleting',
    (select x->>'deleting' from jsonb_array_elements(r->'plants') x where (x->>'plant')::bigint = pg_temp.pid(990065901)), 'true');
  perform pg_temp.fails('H2 switching straight back: refused',
    format('select billing.set_chosen_plants(%L, pg_temp.pids(''{990065901}''), %L)', a, pg_temp.t(40.2)), 'still being deleted');
  perform pg_temp.fails('H2 picking it for a bill: refused',
    format('select billing.final_choice(%L, pg_temp.pids(''{990065901}''), 2)', a), 'still being deleted');
  -- a paid restart reopens the seat (write_seats): not refused, but not read, written or shown
  insert into billing.seats (account, plant, chosen_at) values (a, pg_temp.pid(990065901), pg_temp.t(40.3));
  insert into billing.plant_facts (plant, history_purged_at) values (pg_temp.pid(990065901), null) on conflict (plant) do update set history_purged_at = excluded.history_purged_at;
  perform pg_temp.ok('H3 seat open while listed: not read', not (billing.plant_state(pg_temp.pid(990065901), pg_temp.t(40.4))->>'read_now')::boolean);
  perform pg_temp.ok('H3 ... no history fetch step', not billing.reads_plant(a, pg_temp.pid(990065901), pg_temp.t(40.4)));
  perform pg_temp.ok('H3 ... a poll write refused', cardinality(billing.write_allowed_set(
    jsonb_build_object(pg_temp.pid(990065901)::text, (select version from plants.plants where id = pg_temp.pid(990065901))), pg_temp.t(40.4))) = 0);
  perform pg_temp.ok('H3 ... not read by the poller', not exists (select 1 from billing.plants_read_now(pg_temp.pids('{990065901}'), pg_temp.t(40.4))));
  perform pg_temp.ok('H3 ... the inverter prune skips it', public.q_prune_inverter_history(pg_temp.pid(990065901)) = 0);
  perform set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  perform pg_temp.ok('H3 ... its old rows not shown', pg_temp.pid(990065901) not in (select public.my_plant_ids()));
  -- the run finishes
  perform private.t659_rows(pg_temp.pid(990065901));
  delete from private.history_delete_queue where plant_id = pg_temp.pid(990065901);
  perform pg_temp.ok('H4 off the list: read again', (billing.plant_state(pg_temp.pid(990065901), pg_temp.t(40.5))->>'read_now')::boolean);
  perform pg_temp.ok('H4 ... shown again', pg_temp.pid(990065901) in (select public.my_plant_ids()));
  perform set_config('request.jwt.claims', '', true);
  alter table private.history_delete_queue enable trigger t659_drain;
exception when others then perform pg_temp.ok('H runs', false, sqlerrm);
end $$;

-- Z11 receipts of a move with an interval (SOLAR-675): monthly to yearly says the year it
--     bought; yearly to monthly names the monthly amount as the next payment. Last, as it
--     takes the whole outbox.
do $$
declare a uuid := pg_temp.acct('z11'); b uuid := pg_temp.acct('z11b'); c uuid := pg_temp.acct('z11c'); r jsonb; ref text; x jsonb;
begin
  perform pg_temp.link(a, 'z11', '{990141101,990141102,990141103}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990141101,990141102}'), pg_temp.t(0), 'AUTH_z11');
  r := billing.upgrade(a, 'family', 0, pg_temp.pids('{990141101,990141102,990141103}'), pg_temp.t(10), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_z11');
  select e into x from jsonb_array_elements(pg_temp.take(5000, pg_temp.t(10.01))) e
   where e->>'key' = 'receipt' and e->'bill'->>'kind' = 'upgrade' and e->>'user' = (select user_id::text from billing.accounts where id = a);
  perform pg_temp.ok('Z11 monthly to yearly receipt: a new year, R990 next', (x->'bill'->>'starts_now')::boolean
    and (x->'bill'->>'next_amount_minor')::int = 99000 and (x->'bill'->>'period_start')::timestamptz = pg_temp.t(10),
    coalesce(x->>'bill', 'none'));
  perform pg_temp.link(b, 'z11b', '{990141111,990141112,990141113}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'year', pg_temp.pids('{990141111,990141112}'), pg_temp.t(0), 'AUTH_z11b');
  r := billing.upgrade(b, 'family', 0, pg_temp.pids('{990141111,990141112,990141113}'), pg_temp.t(100), p_interval => 'month');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(100))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(100), 'AUTH_z11b');
  select e into x from jsonb_array_elements(pg_temp.take(5000, pg_temp.t(100.01))) e
   where e->>'key' = 'receipt' and e->'bill'->>'kind' = 'upgrade' and e->>'user' = (select user_id::text from billing.accounts where id = b);
  perform pg_temp.ok('Z11 yearly to monthly receipt: the days left, R99 next', not (x->'bill'->>'starts_now')::boolean
    and (x->'bill'->>'next_amount_minor')::int = 9900, coalesce(x->>'bill', 'none'));
  -- the same plan yearly (SOLAR-761): the same receipt, no change-booked email
  perform pg_temp.link(c, 'z11c', '{990141121}', pg_temp.t(0));
  perform pg_temp.buy(c, 'home', 'month', pg_temp.pids('{990141121}'), pg_temp.t(0), 'AUTH_z11c');
  r := billing.upgrade(c, 'home', null, null, pg_temp.t(10), p_interval => 'year');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'saved_card', pg_temp.t(10))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(10), 'AUTH_z11c');
  select e into x from jsonb_array_elements(pg_temp.take(5000, pg_temp.t(10.01))) e
   where e->>'key' = 'receipt' and e->'bill'->>'kind' = 'upgrade' and e->>'user' = (select user_id::text from billing.accounts where id = c);
  perform pg_temp.ok('Z11 same plan yearly receipt: a new year, R490 next', (x->'bill'->>'starts_now')::boolean
    and (x->'bill'->>'next_amount_minor')::int = 49000 and (x->'bill'->>'period_start')::timestamptz = pg_temp.t(10)
    and not exists (select 1 from pg_temp.bo where account = c and key like 'change%'), coalesce(x->>'bill', 'none'));
exception when others then perform pg_temp.ok('Z11 runs', false, sqlerrm);
end $$;

-- ---------------------------------------------------------------------------
-- SOLAR-686 History (reports/rework-step-3-history.md): one queue for every past day
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.acct('h3a'); b uuid := pg_temp.acct('h3b'); la uuid; lb uuid; p bigint; i bigint; w jsonb;
        f pg_temp.fetch; s jsonb; n int; d date; v bigint; refused boolean;
begin
  -- H3: two accounts on one plant; both switch it in: one import, both on it
  la := pg_temp.link(a, 'h3a', '{990068601}', pg_temp.t(50)); perform pg_temp.stored(la);
  lb := pg_temp.link(b, 'h3b', '{990068601}', pg_temp.t(50)); perform pg_temp.stored(lb);
  p := pg_temp.pid(990068601);
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(50)); perform pg_temp.pay(b, 'home', 'month', pg_temp.t(50));
  perform pg_temp.choose(a, array[p], pg_temp.t(50)); perform pg_temp.choose(b, array[p], pg_temp.t(50));
  select count(*) into n from history.imports where plant = p and status = 'open';
  perform pg_temp.eq('H3 two accounts, one plant: one import', n::text, '1');
  i := (select id from history.imports where plant = p and status = 'open');
  perform pg_temp.eq('H3 ... both accounts on it', (select count(*)::text from history.import_accounts where import = i and left_at is null), '2');
  -- H1, H5: 60 days, newest first, one day step each (temperatures come with it, SOLAR-790); HISTORY_DAYS is the setting
  perform pg_temp.eq('H5 60 days, one day step each', (select string_agg(kind || ' ' || c, ', ' order by kind) from
    (select kind, count(*) c from history.days where import = i group by kind) x), 'minutes 60');
  perform pg_temp.eq('H5 newest day is yesterday, in the plant''s zone',
    (select max(day)::text from history.days where import = i), ((pg_temp.t(50) at time zone plants.tz(p))::date - 1)::text);
  -- H1: a gap on a day the import holds joins nothing new: one open row per plant, day and kind
  d := (pg_temp.t(50) at time zone plants.tz(p))::date - 3;
  perform history.gap_queue(p, extract(epoch from (d::timestamp at time zone plants.tz(p)))::bigint + 3600,
                               extract(epoch from (d::timestamp at time zone plants.tz(p)))::bigint + 7200, pg_temp.t(50));
  perform pg_temp.eq('H1 a gap on an import day: still one open row',
    (select count(*)::text from history.days where plant = p and day = d and kind = 'minutes' and status = 'queued'), '1');
  -- H3: the faster pace wins; one account leaving keeps the import for the other
  update history.import_accounts set pace_s = 86400 where import = i and account = a;
  update history.import_accounts set pace_s = 0 where import = i and account = b;
  delete from history.totals where plant = p;
  w := history.take(0, 1, pg_temp.t(50.01));
  f := pg_temp.fetch_row(b, p);
  s := pg_temp.done(f, 'ok', pg_temp.t(50.01));
  perform pg_temp.ok('H3 the co-owner''s pace, not the slow one''s', (pg_temp.fetch_row(b, p)).next_at <= pg_temp.t(50.01) + interval '1 second');
  perform pg_temp.choose(a, '{}'::bigint[], pg_temp.t(50.02));
  perform pg_temp.ok('H3 A switched out: the import goes on for B', (select status = 'open' from history.imports where id = i)
    and (pg_temp.fetch_row(b, p)).status = 'running');
  w := history.take(0, 1, pg_temp.t(50.03));
  perform pg_temp.ok('H3 ... through B''s login', exists (select 1 from jsonb_array_elements(w) x
    where (x->>'plant')::bigint = p and x->'login'->>'id' = lb::text));
  -- H7: a failed day is tried 3 times, a minute apart, then given up; the import moves on
  f := pg_temp.fetch_row(b, p);
  s := pg_temp.done(f, 'failed', pg_temp.t(50.03));
  perform pg_temp.eq('H7 failed once: a minute later, try 1', (select tries || ' ' || (due_at = pg_temp.t(50.03) + interval '1 minute')
    from history.days where id = f.step), '1 true');
  update history.days set tries = 2 where id = f.step;
  w := history.take(0, 1, pg_temp.t(50.03) + interval '61 seconds');
  f := pg_temp.fetch_row(b, p);
  s := pg_temp.done(f, 'failed', pg_temp.t(50.03) + interval '62 seconds');
  perform pg_temp.eq('H7 the third failure: given up', (select status from history.days where id = f.step), 'given_up');
  -- H7: no inverter serials yet: handed back, no try spent
  w := history.take(0, 1, pg_temp.t(50.04));
  f := pg_temp.fetch_row(b, p);
  s := pg_temp.done(f, 'wait', pg_temp.t(50.04));
  perform pg_temp.eq('H7 wait: no try spent, 5 minutes', (select tries || ' ' || (due_at = pg_temp.t(50.04) + interval '5 minutes')
    from history.days where id = f.step), '0 true');
  update history.days set due_at = pg_temp.t(50.05), claim = null, claimed_until = null where import = i and status = 'queued';
  -- H9: the reader's 429 on a login: no import step for 2 minutes
  update history.days set due_at = pg_temp.t(50.06) where import = i and status = 'queued';
  update plants.logins set throttled_at = pg_temp.t(50.06) - interval '1 minute' where id = lb;
  perform pg_temp.ok('H9 reader 429 a minute ago: nothing handed out', not pg_temp.handed(history.take(0, 1, pg_temp.t(50.06)), p));
  perform pg_temp.ok('H9 ... after 2 minutes: handed out', pg_temp.handed(history.take(0, 1, pg_temp.t(50.06) + interval '2 minutes'), p));
  update plants.logins set throttled_at = null where id = lb;
  -- H8: a write after the switch-out is refused; nothing more is handed out
  f := pg_temp.fetch_row(b, p);
  perform pg_temp.choose(b, '{}'::bigint[], pg_temp.t(50.07));
  perform pg_temp.ok('H3 the last account leaves: stopped', (select status = 'stopped' and stop_reason = 'switched_out' from history.imports where id = i));
  perform pg_temp.fails('H8 a write after the switch-out is refused',
    format('select history.bank_extras(%L, %s, %L, %L, %L, %L)', 'day', f.step, f.claim, 'SN1',
           jsonb_build_array(jsonb_build_object('ts', extract(epoch from pg_temp.t(49))::bigint, 'ac', 40)), pg_temp.t(50.07)),
    'is not read now');
  -- H25: the browser cannot reach history.*
  perform pg_temp.ok('H25 authenticated and anon cannot read history.days',
    not has_table_privilege('authenticated', 'history.days', 'select') and not has_table_privilege('anon', 'history.days', 'select'));
  perform pg_temp.ok('H25 ... nor call the front door or the edge''s door',
    not has_function_privilege('authenticated', 'history.start(bigint, uuid, text, integer, integer, timestamptz)', 'execute')
    and not has_function_privilege('anon', 'history.stop(bigint, text, timestamptz)', 'execute')
    and not has_function_privilege('authenticated', 'public.history_jobs(text, jsonb)', 'execute')
    and not has_schema_privilege('authenticated', 'history', 'usage'));
exception when others then perform pg_temp.ok('H3-H9 runs', false, sqlerrm);
end $$;

do $$
declare a uuid := pg_temp.acct('h8'); l uuid; p bigint; i bigint; f pg_temp.fetch; w jsonb; s jsonb; uid uuid; n int;
begin
  -- H8: a paused or unread plant queues nothing
  l := pg_temp.link(a, 'h8', '{990068801,990068802}', pg_temp.t(55)); perform pg_temp.stored(l);
  perform pg_temp.ok('H8 a plant nobody reads: nothing queued', history.start(pg_temp.pid(990068802), null, 'link', 0, 0, pg_temp.t(55)) is null);
  -- H17: an import done sends the history-ready mail; a second import done sends none
  p := pg_temp.pid(990068801);
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(55));
  perform pg_temp.choose(a, array[p], pg_temp.t(55));
  i := (select id from history.imports where plant = p and status = 'open');
  uid := (select user_id from billing.accounts where id = a);
  perform pg_temp.finish(i, pg_temp.t(55.1));
  perform pg_temp.eq('H17 import done: one history mail', (select count(*)::text from public.email_queue
    where user_id = uid and kind = 'history' and key = 'history:' || p), '1');
  perform pg_temp.ok('H16 progress after it: not fetching', not (history.progress(p)->>'fetching')::boolean);
  perform history.start(p, a, 'restart', 0, 0, pg_temp.t(56));
  perform pg_temp.ok('H16 progress during a restart: fetching, from 0', (history.progress(p)->>'fetching')::boolean
    and (history.progress(p)->>'percent')::int = 0 and history.progress(p)->>'minutesTo' is not null);
  perform pg_temp.finish((select id from history.imports where plant = p and status = 'open'), pg_temp.t(56.1));
  perform pg_temp.eq('H17 a second import done: no second mail (choice 1A)', (select count(*)::text from public.email_queue
    where user_id = uid and kind = 'history' and key = 'history:' || p), '1');
  -- H8, H15: the plant's history deleted: its import stops, nothing queued
  perform history.start(p, a, 'restart', 0, 0, pg_temp.t(57));
  perform history.gap_queue(p, extract(epoch from pg_temp.t(57))::bigint - 7200, extract(epoch from pg_temp.t(57))::bigint, pg_temp.t(57));
  perform history.stop(p, 'deleted', pg_temp.t(57.01));
  perform pg_temp.eq('H8 deleted: no open import, no queued day', (select count(*)::text from history.days where plant = p and status = 'queued')
    || ' ' || (select count(*)::text from history.imports where plant = p and status = 'open'), '0 0');
  -- H10: closed rows go after 7 days; the stuck alert counts open days due over 30 minutes
  perform history.clean(pg_temp.t(65));
  perform pg_temp.eq('H10 closed rows cleared after 7 days', (select count(*)::text from history.days where plant = p), '0');
exception when others then perform pg_temp.ok('H8-H17 runs', false, sqlerrm);
end $$;

-- Review fixes (2026-11-27): a trial over keeps the import; an expired claim ends nothing;
-- holes and totals take turns with an import; each group spends its share of the cap
do $$
declare a uuid := pg_temp.acct('hrv'); l uuid; p bigint; i bigint; w jsonb; f pg_temp.fetch; s jsonb; d date; n bigint; k text;
begin
  l := pg_temp.link(a, 'hrv', '{990068901}', pg_temp.t(60)); perform pg_temp.stored(l);
  p := pg_temp.pid(990068901);
  perform pg_temp.choose(a, array[p], pg_temp.t(60));      -- the free week
  i := (select id from history.imports where plant = p and status = 'open');
  -- H8: the week ends unpaid: the seat stays, the import waits with its days
  perform history.tidy(pg_temp.t(70));
  perform pg_temp.ok('H8 a trial over: the import waits, days kept', (select status = 'open' from history.imports where id = i)
    and (select count(*) from history.days where import = i and status = 'queued') = 60);
  perform pg_temp.ok('H8 ... nothing handed out while it is not read', not pg_temp.handed(history.take(0, 1, pg_temp.t(70)), p));
  perform pg_temp.pay(a, 'home', 'month', pg_temp.t(70.1));
  -- H6: an expired claim ends nothing
  w := history.take(0, 1, pg_temp.t(70.2));
  select (x->>'id')::bigint, x->>'step' into n, k from jsonb_array_elements(w) x where (x->>'plant')::bigint = p;
  perform pg_temp.eq('H2 the kWh totals go first on a new import (due first)', k, 'totals');
  perform pg_temp.eq('H6 a step ended after its claim ran out: not yours',
    history.step_done('totals', p, (select claim from history.totals where plant = p), 'ok', null, pg_temp.t(70.2) + interval '91 seconds')->>'status',
    'not_yours');
  delete from history.totals where plant = p;
  -- H11/H9 fairness: a hole due later than the import's next step waits its turn; one due earlier goes first
  w := history.take(0, 1, pg_temp.t(70.3));
  f := pg_temp.fetch_row(a, p);
  s := pg_temp.done(f, 'ok', pg_temp.t(70.3) + interval '5 seconds');
  d := (pg_temp.t(70.3) at time zone plants.tz(p))::date;
  perform history.gap_queue(p, extract(epoch from pg_temp.t(70.3))::bigint - 3600, extract(epoch from pg_temp.t(70.3))::bigint - 1800,
                            pg_temp.t(70.3) + interval '10 seconds');
  w := history.take(0, 1, pg_temp.t(70.3) + interval '20 seconds');
  perform pg_temp.eq('H11 the import''s next day (due first) before the hole', (select x->>'why' from jsonb_array_elements(w) x
    where (x->>'plant')::bigint = p), 'import');
  s := pg_temp.done(pg_temp.fetch_row(a, p), 'ok', pg_temp.t(70.3) + interval '25 seconds');
  w := history.take(0, 1, pg_temp.t(70.3) + interval '30 seconds');
  perform pg_temp.eq('H11 ... then the hole, so neither starves', (select x->>'why' from jsonb_array_elements(w) x
    where (x->>'plant')::bigint = p), 'gap');
  -- H9: what a step really spent is counted, over what was reserved
  select (x->>'id')::bigint into n from jsonb_array_elements(w) x where (x->>'plant')::bigint = p;
  perform history.step_done('day', n, (select claim from history.days where id = n), 'ok', null,
                            pg_temp.t(70.3) + interval '35 seconds', (select calls from history.days where id = n) + 3);
  perform pg_temp.ok('H9 calls spent over the reservation are counted', (select calls from history.calls
    where minute = date_trunc('minute', pg_temp.t(70.3) + interval '35 seconds') and shard = 0) >= 3);
  -- H9: each of 4 groups spends a quarter of the cap
  update public.app_config set value = 8 where key = 'HISTORY_CALLS_PER_MINUTE';
  perform pg_temp.ok('H9 a group''s share of the cap: 8 calls over 4 groups is 2', ceil(8::numeric / 4) = 2
    and (select count(*) from jsonb_array_elements(history.take(0, 4, pg_temp.t(71)))) <= 1);
  update public.app_config set value = 600 where key = 'HISTORY_CALLS_PER_MINUTE';
  -- H12: a day with AC temperatures (the web host's, which has no DC TEMP) holds its temperatures (SOLAR-790)
  insert into private.inverters (sn, plant_id, account_id) values ('SNX', p, l) on conflict do nothing;
  perform set_config('billing.guarded', 'on', true);
  insert into public.inverter_history (plant_id, sn, ts, ac_c)
  select p, 'SNX', public.day_start_epoch_tz(d - 5, plants.tz(p)) + g * 300, 40 from generate_series(0, 287) g;
  perform set_config('billing.guarded', 'off', true);
  perform pg_temp.ok('H12 AC only for most of the day: held', history.has_extras(p, d - 5));
  perform pg_temp.ok('H12 a day with no temperatures: not held', not history.has_extras(p, d - 6));
  update public.inverter_history set dc_c = 30 where plant_id = p and sn = 'SNX';
  perform pg_temp.ok('H12 AC and DC for most of the day: held', history.has_extras(p, d - 5));
exception when others then perform pg_temp.ok('review fixes run', false, sqlerrm);
end $$;

-- 0289: an idle worker looks again only for work it can hand out (a plant nobody reads waits)
do $$
declare a uuid := pg_temp.acct('hidle'); l uuid; p bigint;
begin
  l := pg_temp.link(a, 'hidle', '{990068991}', pg_temp.t(80)); perform pg_temp.stored(l);
  p := pg_temp.pid(990068991);
  delete from history.days where status = 'queued';
  delete from history.totals;
  update history.imports set status = 'stopped', finished_at = pg_temp.t(80) where status = 'open';
  -- due work on a plant nobody reads (linked, no seat): nothing to look again for
  insert into history.days (plant, day, kind, why, due_at) values (p, '2030-01-01', 'extras', 'check', pg_temp.t(80));
  perform pg_temp.ok('0289 due work on an unread plant: no next look', history.next_due(pg_temp.t(80)) is null,
    format('next %s; read %s; imports %s; days %s; totals %s', history.next_due(pg_temp.t(80)),
      exists (select 1 from billing.reading_routes(pg_temp.t(80)) r where r.plant = p),
      (select count(*) from history.imports i where i.status = 'open' and i.started_at is not null),
      (select count(*) from history.days d where d.status = 'queued' and d.import is null),
      (select count(*) from history.totals)));
  perform pg_temp.choose(a, array[p], pg_temp.t(80));    -- the free week: read now
  perform pg_temp.ok('0289 ... once it is read: due now', history.next_due(pg_temp.t(80) + interval '1 second') = 0);
  delete from history.days where status = 'queued';
  delete from history.totals;
  update history.imports set status = 'stopped', finished_at = pg_temp.t(80) where status = 'open';
  perform pg_temp.ok('0289 nothing due: null, not 0 (0 kept the worker looking)', history.next_due(pg_temp.t(80)) is null);
exception when others then perform pg_temp.ok('0289 runs', false, sqlerrm);
end $$;

-- H11, H20: a hole over midnight fills both days; the missing minutes of a day the clocks change
do $$
declare p bigint := plants.plant_for('mock', 'h20-london'); m int; lo bigint; d1 date; id1 bigint;
begin
  update plants.plants set time_zone = 'Europe/London' where id = p;
  -- 23:50 to 00:20 local
  lo := extract(epoch from ('2030-06-10 23:50'::timestamp at time zone 'Europe/London'))::bigint;
  perform history.gap_queue(p, lo, lo + 1800, now());
  perform pg_temp.eq('H11 a hole over midnight: both local days', (select string_agg(day::text, ' ' order by day) from history.days
    where plant = p and why = 'gap'), '2030-06-10 2030-06-11');
  -- import rows count the whole day: 1500 minutes the day the clocks go back, 1380 when they go forward
  insert into history.imports (plant, reason, requested_at, floor_day, top_day) values (p, 'link', now(), '2030-03-31', '2030-10-27')
  returning id into id1;
  insert into history.days (plant, import, day, kind, why, due_at) values (p, id1, '2030-10-27', 'minutes', 'import', now()),
    (p, id1, '2030-03-31', 'minutes', 'import', now());
  select count(*) into m from history.missing((select id from history.days where plant = p and day = '2030-10-27'), '2031-01-01');
  perform pg_temp.eq('H20 clocks back (London, 27 Oct 2030): 1500 minutes', m::text, '1500');
  select count(*) into m from history.missing((select id from history.days where plant = p and day = '2030-03-31'), '2031-01-01');
  perform pg_temp.eq('H20 clocks forward (London, 31 Mar 2030): 1380 minutes', m::text, '1380');
  -- H11: a 5-minute slot with a block of any inverter (or the plant's own) is never asked for, one
  -- with an empty block is; the last 10 minutes are the reader's (SOLAR-790 plan 3b)
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s) values
    (p, extract(epoch from ('2030-10-27 08:00'::timestamp at time zone 'Europe/London'))::bigint, 'H11', 60, 60, 0, 0),
    (p, extract(epoch from ('2030-10-27 08:05'::timestamp at time zone 'Europe/London'))::bigint, '', 300, 0, 0, 0),
    (p, extract(epoch from ('2030-10-27 08:10'::timestamp at time zone 'Europe/London'))::bigint, 'H11', 0, 0, 0, 0);
  select count(*) into m from history.missing((select id from history.days where plant = p and day = '2030-10-27'), '2031-01-01');
  perform pg_temp.eq('H11 a slot with a block is not asked for, one with an empty block is', m::text, '1490');
  select count(*) into m from history.missing((select id from history.days where plant = p and day = '2030-10-27'),
    '2030-10-27 12:00'::timestamp at time zone 'Europe/London');
  perform pg_temp.eq('H11 the last 10 minutes are the reader''s (noon: 13 h less 10 min, two slots held)',
    m::text, (13 * 60 - 10 - 10)::text);
exception when others then perform pg_temp.ok('H11-H20 runs', false, sqlerrm);
end $$;

-- ---------------------------------------------------------------------------
-- SOLAR-683 live holes (reviews of the step 5 draft): each block failed before its fix
-- ---------------------------------------------------------------------------
-- LHa extra places are never sold through the app: billing_v2 drops a customer's extras
do $$
declare u uuid := gen_random_uuid(); acc uuid; r jsonb;
begin
  insert into auth.users (id, email, created_at) values (u, 'lha@state.test', now());
  acc := ((public.billing_v2('account_state', jsonb_build_object('user', u)))->>'account')::uuid;
  acc := (select id from billing.accounts where user_id = u);
  perform pg_temp.link(acc, 'lha', '{990068301}', now());
  r := public.billing_v2('start_checkout', jsonb_build_object('user', u, 'plan', 'family', 'interval', 'month', 'extras', 3,
         'plants', ('[' || pg_temp.pid(990068301) || ']')::jsonb));
  perform pg_temp.ok('LHa extras sent to the door are dropped',
    (select i.extra_places = 0 and i.amount_minor = pr.amount_minor from billing.invoices i join billing.prices pr on pr.id = i.price
      where i.id = (r->>'invoice')::uuid));
exception when others then perform pg_temp.ok('LHa runs', false, sqlerrm);
end $$;

-- LHe1 a reversal heard before the success is final: the late success grants nothing
-- LHe2 a hand refund heard before the success does not stop the plan (a hand refund keeps it)
do $$
declare a uuid := pg_temp.acct('lhe1'); b uuid := pg_temp.acct('lhe2'); inv uuid; ref text; r jsonb;
begin
  perform pg_temp.link(a, 'lhe1', '{990068311}', pg_temp.t(0));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990068311}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform billing.apply_payment(ref, jsonb_build_object('status', 'reversed', 'reference', ref), pg_temp.t(0) + interval '1 minute');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '2 minutes');
  perform pg_temp.ok('LHe1 success after a reversal: not applied', r->>'action' <> 'applied');
  perform pg_temp.ok('LHe1 no plan', pg_temp.st(a, pg_temp.t(0) + interval '3 minutes', 'state') <> 'active');

  perform pg_temp.link(b, 'lhe2', '{990068312}', pg_temp.t(0));
  inv := (billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990068312}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform billing.record_refund_event(ref, 'processed', 'RF_lhe2', 1000, null, pg_temp.t(0) + interval '1 minute');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(0) + interval '2 minutes');
  perform pg_temp.eq('LHe2 success after a part hand refund: applied', r->>'action', 'applied');
  perform pg_temp.eq('LHe2 the plan runs', pg_temp.st(b, pg_temp.t(0) + interval '3 minutes', 'state'), 'active');
exception when others then perform pg_temp.ok('LHe runs', false, sqlerrm);
end $$;

-- LHf a card page left open on an upgrade does not hold the renewal's unpaid window shut
do $$
declare a uuid := pg_temp.acct('lhf'); pe timestamptz; inv uuid; ref text;
begin
  pe := pg_temp.member(a, 'lhf', 990068321);
  perform pg_temp.link(a, 'lhf2', '{990068322}', pe - interval '4 days');
  inv := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990068321,990068322}'), pe - interval '3 days')->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pe - interval '3 days')->>'reference';
  perform pg_temp.answer(ref, 'pending', pe - interval '3 days');
  perform billing.run(pe);
  perform pg_temp.eq('LHf day 0: a page is open, nothing charged yet', (pg_temp.sub(a)).status, 'active');
  perform billing.run(pe + interval '2 days');
  perform pg_temp.eq('LHf still blocked a day later: the window starts', (pg_temp.sub(a)).status, 'past_due');
  perform pg_temp.eqt('LHf ... from the due date', (pg_temp.sub(a)).past_due_since::text, pe);
exception when others then perform pg_temp.ok('LHf runs', false, sqlerrm);
end $$;

-- LHh delete waits for a charge that may still take money
-- LHq4 a booked cancel is enough to delete (31 Oct)
do $$
declare a uuid := pg_temp.acct('lhh'); inv uuid; ref text;
begin
  perform pg_temp.link(a, 'lhh', '{990068331}', pg_temp.t(0));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990068331}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform pg_temp.answer(ref, 'pending', pg_temp.t(0));
  perform pg_temp.fails('LHh trialing, card page paying: delete refused',
    format('select billing.delete_account(%L, %L)', a, pg_temp.t(0) + interval '5 minutes'), 'payment is in progress');
  perform pg_temp.ok('LHh may_delete false while it pays', not (billing.account_state(a, pg_temp.t(0) + interval '5 minutes')->>'may_delete')::boolean);
exception when others then perform pg_temp.ok('LHh runs', false, sqlerrm);
end $$;
do $$
declare b uuid := pg_temp.acct('lhq4'); r jsonb;
begin

  perform pg_temp.member(b, 'lhq4', 990068332);
  perform billing.cancel(b, pg_temp.t(1));
  perform pg_temp.ok('LHq4 cancel booked: may_delete', (billing.account_state(b, pg_temp.t(2))->>'may_delete')::boolean);
  r := billing.delete_account(b, pg_temp.t(2));
  perform pg_temp.eq('LHq4 cancel booked: deleted at once', r->>'deleted', 'true');
exception when others then perform pg_temp.ok('LHq4 runs', false, sqlerrm);
end $$;

-- LHi a stored notice that never finished is handed back to the daily job
do $$
declare e1 bigint; e2 bigint; e3 bigint; r jsonb;
begin
  e1 := (billing.event_begin('paystack', 'refund.processed', 'RF_lhi1', 'processed', '{"event":"refund.processed"}', pg_temp.t(0))->>'id')::bigint;
  perform billing.event_done(e1, 'boom', pg_temp.t(0));
  e2 := (billing.event_begin('paystack', 'refund.processed', 'RF_lhi2', 'processed', '{"event":"refund.processed"}', pg_temp.t(0))->>'id')::bigint;
  perform billing.event_done(e2, null, pg_temp.t(0));
  e3 := (billing.event_begin('paystack', 'refund.processed', 'RF_lhi3', 'processed', '{"event":"refund.processed"}', pg_temp.t(1))->>'id')::bigint;
  r := billing.events_to_replay(pg_temp.t(1));
  perform pg_temp.ok('LHi an unfinished notice an hour old is replayed', r @> jsonb_build_array(jsonb_build_object('id', e1)));
  perform pg_temp.ok('LHi a finished one is not', not r @> jsonb_build_array(jsonb_build_object('id', e2)));
  perform pg_temp.ok('LHi one still within its first hour is not', not r @> jsonb_build_array(jsonb_build_object('id', e3)));
exception when others then perform pg_temp.ok('LHi runs', false, sqlerrm);
end $$;

-- LHj an upgrade quote is good for its day only, same interval too (the sum falls each day)
do $$
declare a uuid := pg_temp.acct('lhj'); inv uuid; ref text; r jsonb;
begin
  perform pg_temp.link(a, 'lhj', '{990068341,990068342}', pg_temp.t(0));
  perform pg_temp.buy(a, 'home', 'year', pg_temp.pids('{990068341}'), pg_temp.t(0), 'AUTH_lhj');
  inv := (billing.upgrade(a, 'family', 0, pg_temp.pids('{990068341,990068342}'), pg_temp.t(2))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(2))->>'reference';
  r := pg_temp.answer(ref, 'ok', pg_temp.t(32));
  perform pg_temp.eq('LHj yearly to yearly, paid a month later: refunded', r->>'action', 'refund');
  perform pg_temp.eq('LHj ... as stale', r->>'reason', 'stale');
exception when others then perform pg_temp.ok('LHj runs', false, sqlerrm);
end $$;

-- LHq2 the launch cap (Q2 A, 30 Nov): a card page left open holds its place 30 minutes; a payment
-- that lands after its place went keeps its quoted price and shows as offer_over_cap
do $$
declare a uuid := pg_temp.acct('lhq2a'); b uuid := pg_temp.acct('lhq2b'); members int; inv uuid; ref text; r jsonb;
begin
  update billing.payment_attempts set status = 'void' where status in ('created', 'pending', 'unknown')
     and invoice in (select id from billing.invoices where kind = 'purchase' and status = 'open');
  members := (select count(distinct s.account) from billing.subscriptions s where s.offer = 'launch'
     and not exists (select 1 from billing.accounts x join private.test_users t on t.user_id = x.user_id where x.id = s.account));
  update billing.offers set max_members = members + 1 where code = 'launch';
  perform pg_temp.link(a, 'lhq2a', '{990068351}', pg_temp.t(400));
  perform pg_temp.link(b, 'lhq2b', '{990068352}', pg_temp.t(400));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990068351}'), pg_temp.t(400))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(400))->>'reference';
  perform pg_temp.eq('LHq2 an open page 10 minutes in holds the place',
    billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990068352}'), pg_temp.t(400) + interval '10 minutes')->>'amount_minor', '9900');
  perform pg_temp.eq('LHq2 ... 40 minutes in it does not',
    billing.start_checkout(b, 'home', 'month', 0, pg_temp.pids('{990068352}'), pg_temp.t(400) + interval '40 minutes')->>'amount_minor', '4900');
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990068352}'), pg_temp.t(400) + interval '40 minutes', 'AUTH_lhq2b');
  perform pg_temp.eq('LHq2 the place went to the second', (pg_temp.sub(b)).offer, 'launch');
  r := pg_temp.answer(ref, 'ok', pg_temp.t(400) + interval '45 minutes');
  perform pg_temp.eq('LHq2 the late payment keeps its quoted price', r->>'action', 'applied');
  perform pg_temp.ok('LHq2 ... and shows over the cap', billing.alerts(pg_temp.t(400) + interval '50 minutes')
    @> jsonb_build_array(jsonb_build_object('kind', 'offer_over_cap', 'ref', 'launch')));
  update billing.offers set max_members = 100 where code = 'launch';
exception when others then perform pg_temp.ok('LHq2 runs', false, sqlerrm);
end $$;

-- LHd (review claim, not a hole): two notices of one hand refund racing both find no row and
-- both insert; Paystack's refund id is unique, so the second insert fails, its webhook answers
-- 500 and Paystack's resend updates the one row: one row, one email
do $$
declare a uuid := pg_temp.acct('lhd'); ref text;
begin
  perform pg_temp.member(a, 'lhd', 990068371);
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a);
  insert into billing.refunds (attempt, reference, account, amount_minor, currency, reason, status, provider_refund_id, created_at, updated_at)
  select pa.id, ref, a, 1000, 'ZAR', 'manual', 'pending', 'RF_lhd', pg_temp.t(1), pg_temp.t(1) from billing.payment_attempts pa where pa.reference = ref;
  perform pg_temp.fails('LHd a second row for the same refund id is refused',
    format($f$insert into billing.refunds (reference, reason, status, provider_refund_id, created_at, updated_at)
              values (%L, 'manual', 'processed', 'RF_lhd', now(), now())$f$, ref), 'duplicate key');
  perform billing.record_refund_event(ref, 'processed', 'RF_lhd', 1000, null, pg_temp.t(1));
  perform pg_temp.ok('LHd the resend updates the one row', (select count(*) = 1 and bool_and(status = 'processed') from billing.refunds where provider_refund_id = 'RF_lhd'));
exception when others then perform pg_temp.ok('LHd runs', false, sqlerrm);
end $$;

-- LHr review fixes (Sol, code review):
-- LHr1 a launch quote whose place went to someone else is not reopened on a card page
-- LHr2 a stale payment after a part hand refund still gets the rest back
-- LHr3 a processed notice stays processed when a second handler fails; a replay counts a try
do $$
declare a uuid := pg_temp.acct('lhr1a'); b uuid := pg_temp.acct('lhr1b'); c uuid := pg_temp.acct('lhr2'); members int;
        inv uuid; ref text; r jsonb; e bigint;
begin
  update billing.payment_attempts set status = 'void' where status in ('created', 'pending', 'unknown')
     and invoice in (select id from billing.invoices where kind = 'purchase' and status = 'open');
  members := (select count(distinct s.account) from billing.subscriptions s where s.offer = 'launch'
     and not exists (select 1 from billing.accounts x join private.test_users t on t.user_id = x.user_id where x.id = s.account));
  update billing.offers set max_members = members + 1 where code = 'launch';
  perform pg_temp.link(a, 'lhr1a', '{990068381}', pg_temp.t(500));
  perform pg_temp.link(b, 'lhr1b', '{990068382}', pg_temp.t(500));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990068381}'), pg_temp.t(500))->>'invoice')::uuid;
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990068382}'), pg_temp.t(500) + interval '40 minutes', 'AUTH_lhr1b');
  perform pg_temp.fails('LHr1 the lapsed quote is not reopened once its place went',
    format('select billing.begin_attempt(%L, %L, %L)', inv, 'card_page', pg_temp.t(500) + interval '45 minutes'), 'price has ended');
  update billing.offers set max_members = 100 where code = 'launch';

  perform pg_temp.link(c, 'lhr2', '{990068383}', pg_temp.t(0));
  inv := (billing.start_checkout(c, 'home', 'month', 0, pg_temp.pids('{990068383}'), pg_temp.t(0))->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  perform billing.record_refund_event(ref, 'processed', 'RF_lhr2', 1000, null, pg_temp.t(0) + interval '1 minute');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref, 'AUTH_lhr2', 1), pg_temp.t(0) + interval '2 minutes');
  perform pg_temp.ok('LHr2 wrong amount after a part hand refund: the rest is refunded', r->>'action' = 'refund' and r->>'refund' is not null);
  perform pg_temp.ok('LHr2 ... only the rest: the card service is asked what is left', (billing.claim_refund((r->>'refund')::uuid, pg_temp.t(0) + interval '2 minutes')->>'ask')::boolean);

  e := (billing.event_begin('paystack', 'refund.processed', 'RF_lhr3', 'processed', '{"event":"refund.processed"}', pg_temp.t(0))->>'id')::bigint;
  perform billing.event_done(e, null, pg_temp.t(0));
  perform billing.event_done(e, 'lock timeout', pg_temp.t(0));
  perform pg_temp.ok('LHr3 processed stays processed', (select processed_at is not null from billing.payment_events where id = e));
  e := (billing.event_begin('paystack', 'refund.processed', 'RF_lhr3b', 'processed', '{"event":"refund.processed"}', pg_temp.t(0))->>'id')::bigint;
  perform billing.events_to_replay(pg_temp.t(1));
  perform pg_temp.ok('LHr3 a replay counts a try', (select tries = 2 from billing.payment_events where id = e));
exception when others then perform pg_temp.ok('LHr runs', false, sqlerrm);
end $$;

-- ===========================================================================
-- LG the lost-dispute rebuild (SOLAR-683 g, B19, Q3): money taken back is unpaid, on any bill.
-- A bill of its own per loss (kind owed), the plan past due, charged before any renewal on the
-- retry days, with every renewal protection. Each block fails on the code before 0301.
-- ===========================================================================
create function pg_temp.buy_ref(p_acc uuid) returns text language sql as $$
  select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
   where i.account = p_acc and i.kind = 'purchase' and pa.status = 'success' $$;
-- the oldest open money-back bill
create function pg_temp.owed(p_acc uuid) returns uuid language sql as $$
  select id from billing.invoices where account = p_acc and kind = 'owed' and status = 'open' order by created_at, id limit 1 $$;
create function pg_temp.lose(p_ref text, p_at timestamptz, p_id text, p_amount int default null) returns jsonb language sql as $$
  select billing.record_dispute(p_ref, 'charge.dispute.resolve', 'lost', true, p_amount, p_at, p_id) $$;
-- the owner pays one bill on a card page (a new card)
create function pg_temp.pay_page(p_inv uuid, p_at timestamptz, p_how text default 'ok') returns jsonb language plpgsql as $$
declare ref text := billing.begin_attempt(p_inv, 'card_page', p_at)->>'reference';
begin return pg_temp.answer(ref, p_how, p_at) || jsonb_build_object('reference', ref); end $$;

-- SOLAR-766 a refund owed on a disputed payment: waits, goes when won, not when lost
create function pg_temp.owed_refund(p_acc uuid, p_name text, p_plant bigint) returns uuid language plpgsql as $$
declare rf uuid;
begin
  -- a paid renewal's payment made a refund: the shape refund_rest leaves after SOLAR-762
  perform pg_temp.member(p_acc, p_name, p_plant);
  select billing.refund_rest(pa, p_acc, 'stale', pg_temp.t(0)) into rf from billing.payment_attempts pa where pa.reference = pg_temp.buy_ref(p_acc);
  return rf;
end $$;
do $$
declare a uuid; b uuid := pg_temp.acct('rh0'); rf uuid; other uuid; ref text; c jsonb; t0 timestamptz := pg_temp.t(0); paid int; bill uuid; r jsonb; chk uuid;
  list text := '[]';
begin
  -- 1 open: held on every path, alerted once as held; the same owner's other payments are not
  a := pg_temp.acct('rh1'); rf := pg_temp.owed_refund(a, 'rh1', 990076601); ref := pg_temp.buy_ref(a);
  other := pg_temp.owed_refund(b, 'rh0', 990076600);
  paid := (select amount_minor from billing.payment_attempts where reference = ref);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, t0, 'RH1');
  perform pg_temp.ok('RH1 open: no claim', billing.claim_refund(rf, t0) is null);
  perform pg_temp.ok('RH1 ... the job does not name it', not (billing.run(t0)->'refunds' @> jsonb_build_array(jsonb_build_object('refund', rf))));
  perform pg_temp.ok('RH1 ... alerted as held', pg_temp.alert('refund_held', ref, t0));
  perform pg_temp.ok('RH1 ... and only as held, however long', not pg_temp.alert('refund_failed', ref, t0 + interval '60 days') and pg_temp.alert('refund_held', ref, t0 + interval '60 days'));
  perform pg_temp.ok('RH1 ... still held with no final notice', billing.claim_refund(rf, t0 + interval '60 days') is null);
  perform pg_temp.ok('RH1 another payment''s refund is not held', billing.claim_refund(other, t0) is not null);
  chk := (pg_temp.answer(billing.begin_attempt((billing.start_card_check(a, t0)->>'invoice')::uuid, 'card_page', t0)->>'reference', 'ok', t0, 'AUTH_rh')->>'refund')::uuid;
  perform billing.record_dispute((select reference from billing.refunds where id = chk), 'charge.dispute.create', 'x', false, null, t0, 'RHC');
  perform pg_temp.ok('RH1 a card check is never held', billing.claim_refund(chk, t0) is not null);
  -- won: it goes, after a look at what is held
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'won', false, null, t0 + interval '1 day', 'RH1');
  c := billing.claim_refund(rf, t0 + interval '1 day');
  perform pg_temp.ok('RH1 won: claimed, asked first', (c->>'ask')::boolean);
  perform pg_temp.eq('RH1 ... sent whole', billing.refund_checked(rf, 1, paid, '[]', t0)->>'send', paid::text);
  perform billing.record_refund(rf, null, '766001', t0, 1);
  perform pg_temp.ok('RH1 ... no longer alerted', not pg_temp.alert('refund_held', ref, t0));

  -- 2 lost: not sent, closed, nothing owed for it
  a := pg_temp.acct('rh2'); rf := pg_temp.owed_refund(a, 'rh2', 990076602); ref := pg_temp.buy_ref(a);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'x', false, null, t0, 'RH2');
  -- the bank's refund is told as a refund too: not taken for ours
  perform billing.record_refund_event(ref, 'processed', '766002', paid, null, t0);
  perform pg_temp.eq('RH2 the bank''s own refund is not ours', (select status from billing.refunds where id = rf), 'due');
  r := pg_temp.lose(ref, t0 + interval '1 day', 'RH2', paid);
  perform pg_temp.eq('RH2 lost: counted towards the refund', r->>'action', 'refund_counted');
  perform pg_temp.ok('RH2 ... nothing owed, plan runs', pg_temp.owed(a) is null and billing.account_state(a, t0 + interval '1 day')->>'state' = 'active');
  perform billing.claim_refund(rf, t0 + interval '1 day');
  perform pg_temp.eq('RH2 ... nothing sent', billing.refund_checked(rf, 1, paid, jsonb_build_array(jsonb_build_object('id', '766002', 'amount', paid, 'status', 'processed', 'dispute', true)), t0)::text, '{}');
  perform pg_temp.eq('RH2 ... closed', (select status || ': ' || last_error from billing.refunds where id = rf), 'closed: paid back by the bank');
  perform pg_temp.ok('RH2 ... for good, no alert, no refund email', billing.claim_refund(rf, t0 + interval '90 days') is null
    and not pg_temp.alert('refund_held', ref, t0 + interval '90 days') and not pg_temp.alert('refund_failed', ref, t0 + interval '90 days')
    and not exists (select 1 from public.email_queue where key = 'refund:' || rf));
  perform billing.record_refund_event(ref, 'failed', '766003', paid, 'late', t0);
  perform pg_temp.eq('RH2 ... a late failure does not open it', (select status from billing.refunds where id = rf), 'closed');
  perform pg_temp.lose(ref, t0 + interval '2 days', 'RH2', paid);
  perform pg_temp.ok('RH2 ... told again: nothing owed', pg_temp.owed(a) is null);

  -- 3 a part lost: the rest goes, nothing owed
  a := pg_temp.acct('rh3'); rf := pg_temp.owed_refund(a, 'rh3', 990076603); ref := pg_temp.buy_ref(a);
  perform pg_temp.lose(ref, t0, 'RH3', 1000);
  perform billing.claim_refund(rf, t0);
  perform pg_temp.eq('RH3 a part lost: the rest is sent', billing.refund_checked(rf, 1, paid, '[]', t0)->>'send', (paid - 1000)::text);
  perform billing.record_refund(rf, null, '766004', t0, 1);
  perform billing.record_refund_event(ref, 'processed', '766004', paid - 1000, null, t0);
  perform billing.claim_refund(rf, t0);
  perform billing.refund_checked(rf, 2, paid, jsonb_build_array(jsonb_build_object('id', '766004', 'amount', paid - 1000, 'status', 'processed'), jsonb_build_object('id', '766044', 'amount', 1000, 'status', 'processed', 'dispute', true)), t0);
  perform pg_temp.ok('RH3 ... and done, nothing owed', (select status = 'processed' from billing.refunds where id = rf) and pg_temp.owed(a) is null);
  perform pg_temp.lose(ref, t0 + interval '1 day', 'RH3b', 500);
  perform pg_temp.eq('RH3 a second loss after it went is owed', (select amount_minor::text from billing.invoices where id = pg_temp.owed(a)), '500');

  -- 4 sent, then disputed and lost: asked how it ended
  a := pg_temp.acct('rh4'); rf := pg_temp.owed_refund(a, 'rh4', 990076604); ref := pg_temp.buy_ref(a);
  perform billing.claim_refund(rf, t0);
  perform billing.record_refund(rf, null, '766005', t0, 1);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'x', false, null, t0, 'RH4');
  perform pg_temp.ok('RH4 sent, then disputed: not asked about while open', billing.claim_refund(rf, t0 + interval '1 day') is null);
  perform pg_temp.lose(ref, t0 + interval '1 day', 'RH4', paid);
  perform pg_temp.ok('RH4 lost: nothing owed until it is known', pg_temp.owed(a) is null);
  perform pg_temp.ok('RH4 ... the job asks', billing.run(t0 + interval '1 day')->'refunds' @> jsonb_build_array(jsonb_build_object('refund', rf)));
  perform billing.claim_refund(rf, t0 + interval '1 day');
  list := jsonb_build_array(jsonb_build_object('id', '766005', 'amount', paid, 'status', 'pending'))::text;
  perform billing.refund_checked(rf, 2, paid, list::jsonb, t0 + interval '1 day');
  perform pg_temp.eq('RH4 ... under way: waits an hour', (select status || (next_try_at = t0 + interval '25 hours')::text from billing.refunds where id = rf), 'pendingtrue');
  perform billing.record_refund_event(ref, 'processed', '766005', paid, null, t0 + interval '2 days');
  perform pg_temp.eq('RH4 told it went: asked again first', (select status from billing.refunds where id = rf), 'pending');
  perform billing.claim_refund(rf, t0 + interval '2 days');
  perform billing.refund_checked(rf, 3, paid, jsonb_build_array(jsonb_build_object('id', '766005', 'amount', paid, 'status', 'processed')), t0 + interval '2 days');
  perform pg_temp.eq('RH4 both went: the second is owed', (select amount_minor::text from billing.invoices where id = pg_temp.owed(a)), paid::text);
  perform billing.record_refund_event(ref, 'processed', '766005', paid, null, t0 + interval '2 days');
  perform pg_temp.lose(ref, t0 + interval '3 days', 'RH4', paid);
  perform pg_temp.eq('RH4 ... once', (select count(*)::text from billing.invoices where account = a and kind = 'owed'), '1');
  -- ... and when it failed there instead
  a := pg_temp.acct('rh5'); rf := pg_temp.owed_refund(a, 'rh5', 990076605); ref := pg_temp.buy_ref(a);
  perform billing.claim_refund(rf, t0);
  perform billing.record_refund(rf, null, '766006', t0, 1);
  perform pg_temp.lose(ref, t0 + interval '1 day', 'RH5', paid);
  perform billing.claim_refund(rf, t0 + interval '1 day');
  perform billing.refund_checked(rf, 2, paid, jsonb_build_array(jsonb_build_object('id', '766006', 'amount', paid, 'status', 'failed')), t0);
  perform pg_temp.ok('RH5 it failed: closed, not sent again, nothing owed', (select status = 'closed' from billing.refunds where id = rf) and pg_temp.owed(a) is null);

  -- 6 lost and billed before the refund was owed: waits for that bill, then goes
  a := pg_temp.acct('rh6'); perform pg_temp.member(a, 'rh6', 990076606); ref := pg_temp.buy_ref(a);
  perform pg_temp.lose(ref, t0 + interval '1 day', 'RH6', paid);
  bill := pg_temp.owed(a);
  select billing.refund_rest(pa, a, 'stale', t0 + interval '1 day') into rf from billing.payment_attempts pa where pa.reference = ref;
  perform pg_temp.ok('RH6 billed already: held, alerted', billing.claim_refund(rf, t0 + interval '1 day') is null and pg_temp.alert('refund_held', ref, t0 + interval '1 day'));
  perform pg_temp.pay_page(bill, t0 + interval '2 days');
  perform billing.claim_refund(rf, t0 + interval '2 days');
  perform pg_temp.eq('RH6 ... the bill paid: it goes whole', billing.refund_checked(rf, 1, paid, jsonb_build_array(jsonb_build_object('id', '766007', 'amount', paid, 'status', 'processed', 'dispute', true)), t0)->>'send', paid::text);

  -- 7 a dispute took money and no notice said so: nothing sent, alerted
  a := pg_temp.acct('rh7'); rf := pg_temp.owed_refund(a, 'rh7', 990076607); ref := pg_temp.buy_ref(a);
  update billing.refunds set tries = 1 where id = rf;
  perform billing.claim_refund(rf, t0);
  perform pg_temp.eq('RH7 no notice: nothing sent', billing.refund_checked(rf, 2, paid, jsonb_build_array(jsonb_build_object('id', '766008', 'amount', paid, 'status', 'processed', 'dispute', true)), t0)::text, '{}');
  perform pg_temp.ok('RH7 ... alerted', pg_temp.alert('refund_failed', ref, t0));

  -- review: the bank's own notice during a send; a dispute during the look-up; a part by hand, ours and a loss
  a := pg_temp.acct('rh9'); rf := pg_temp.owed_refund(a, 'rh9', 990076609); ref := pg_temp.buy_ref(a);
  perform billing.claim_refund(rf, t0);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'x', false, null, t0, 'RH9');
  perform billing.record_refund_event(ref, 'processed', '766090', paid, null, t0);
  perform pg_temp.eq('RH9 the bank''s notice during a send is not ours', (select status from billing.refunds where id = rf), 'sending');
  update billing.refunds set tries = 2 where id = rf;
  perform pg_temp.eq('RH9 disputed while asked: not sent', billing.refund_checked(rf, 2, paid, '[]', t0)::text, '{}');
  perform pg_temp.ok('RH9 ... waits, alerted', (select status = 'due' from billing.refunds where id = rf) and pg_temp.alert('refund_held', ref, t0));
  perform pg_temp.lose(ref, t0, null, paid); perform pg_temp.lose(ref, t0, 'RH9', paid);
  perform pg_temp.eq('RH9 a loss told with no id, then with it: one', (select string_agg(v, ',') from billing.refunds f, jsonb_each_text(f.bank_back) e(k, v) where f.id = rf), paid::text);
  a := pg_temp.acct('rh10'); perform pg_temp.member(a, 'rh10', 990076610); ref := pg_temp.buy_ref(a);
  perform billing.record_refund_event(ref, 'processed', '766100', 1000, null, t0);
  select billing.refund_rest(pa, a, 'stale', t0) into rf from billing.payment_attempts pa where pa.reference = ref;
  perform billing.claim_refund(rf, t0);
  perform billing.record_refund(rf, null, '766101', t0, 1);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'x', false, null, t0, 'RH10');
  perform pg_temp.ok('RH10 sent, then disputed: alerted', pg_temp.alert('refund_held', ref, t0));
  perform pg_temp.lose(ref, t0, 'RH10', 300);
  perform billing.record_refund_event(ref, 'processed', '766101', paid - 1000, null, t0);
  perform billing.claim_refund(rf, t0);
  perform billing.refund_checked(rf, 2, paid, jsonb_build_array(jsonb_build_object('id', '766100', 'amount', 1000, 'status', 'processed'), jsonb_build_object('id', '766101', 'amount', paid - 1000, 'status', 'processed')), t0);
  perform pg_temp.eq('RH10 a part by hand, ours and a loss: the loss is owed', (select amount_minor::text from billing.invoices where id = pg_temp.owed(a)), '300');
  -- lost and billed, the bank's refund told as one by hand: the refund owed later is not closed by it
  a := pg_temp.acct('rh11'); perform pg_temp.member(a, 'rh11', 990076611); ref := pg_temp.buy_ref(a);
  perform pg_temp.lose(ref, t0, 'RH11', paid);
  perform billing.record_refund_event(ref, 'processed', '766110', paid, null, t0);
  select billing.refund_rest(pa, a, 'stale', t0) into rf from billing.payment_attempts pa where pa.reference = ref;
  perform pg_temp.eq('RH11 not closed by the bank''s own refund', (select status from billing.refunds where id = rf), 'due');
  -- one hand refund told by its reference, then by its id
  perform billing.record_refund_event(pg_temp.buy_ref(b), 'processed', null, 700, null, t0, 'RFREF_rh12');
  perform billing.record_refund_event(pg_temp.buy_ref(b), 'processed', '766120', 700, null, t0, 'RFREF_rh12');
  perform pg_temp.eq('RH12 one refund, its id kept', (select string_agg(provider_refund_id, ',') from billing.refunds where amount_minor = 700 and reference = pg_temp.buy_ref(b)), '766120');
  -- a dispute told before the refund of a payment we do not know
  insert into billing.payment_events (provider, event_type, entity_id, status, payload, received_at)
  values ('paystack', 'charge.dispute.create', 'RH13', 'x', '{"data":{"id":"RH13","transaction":{"reference":"psh_rh13"}}}', t0);
  rf := billing.refund_due(null, 'psh_rh13', null, 'ZAR', 'unknown_account', t0);
  perform pg_temp.ok('RH13 held from the start', billing.claim_refund(rf, t0) is null);

  -- 8 a payment of no account we hold
  insert into billing.refunds (reference, reason, status, created_at, updated_at) values ('psh_rh8', 'unknown_account', 'due', t0, t0) returning id into rf;
  perform billing.record_dispute('psh_rh8', 'charge.dispute.create', 'x', false, null, t0, 'RH8');
  perform pg_temp.ok('RH8 no account: held too', billing.claim_refund(rf, t0) is null and pg_temp.alert('refund_held', 'psh_rh8', t0));
  perform billing.record_dispute('psh_rh8', 'charge.dispute.resolve', 'lost', true, 4900, t0, 'RH8');
  perform billing.claim_refund(rf, t0);
  perform billing.refund_checked(rf, 1, 4900, '[]', t0);
  perform pg_temp.eq('RH8 ... lost: closed', (select status from billing.refunds where id = rf), 'closed');
end $$;

-- LG1 (Sol 1) a renewal paid while money taken back is unpaid does not end past due
do $$
declare a uuid := pg_temp.acct('lg1'); pe timestamptz; ren text; r jsonb;
begin
  pe := pg_temp.member(a, 'lg1', 990069101);
  ren := pg_temp.job(a, pe);                                     -- the renewal charge is at the bank
  r := pg_temp.lose(pg_temp.buy_ref(a), pe + interval '1 hour', 'DSP_lg1');
  perform pg_temp.eq('LG1 lost while a renewal is at the bank: past due', r->>'action', 'past_due');
  -- money taken back is paid before any renewal: the renewal that lands meanwhile goes back
  perform pg_temp.eq('LG1 the renewal lands: refunded', pg_temp.answer(ren, 'ok', pe + interval '2 hours')->>'action', 'refund');
  r := billing.account_state(a, pe + interval '2 hours');
  perform pg_temp.eq('LG1 ... the plan stays past due', r->>'state', 'past_due');
  perform pg_temp.eq('LG1 ... pay now offers the money taken back, not the renewal',
    billing.pay_now(a, pe + interval '3 hours')->>'invoice', pg_temp.owed(a)::text);
  perform pg_temp.eq('LG1 ... and so does the screen', billing.account_state(a, pe + interval '3 hours')->'due_bill'->>'kind', 'owed');
  perform pg_temp.fails('LG1 ... the renewal is not paid before it',
    format('select billing.begin_attempt(%L, %L, %L)', (select id from billing.invoices where account = a and kind = 'renewal' and status = 'open'),
           'card_page', pe + interval '3 hours'), 'money is owed');
  perform pg_temp.ok('LG1 ... the money is still owed', (r->>'owed_minor')::int > 0);
  perform pg_temp.eq('LG1 ... the bill due is the money taken back', r->'due_bill'->>'id', pg_temp.owed(a)::text);
  perform pg_temp.eq('LG1 ... its card stays off: the renewal on it does not switch it back on', r->>'card', null);
exception when others then perform pg_temp.ok('LG1 runs', false, sqlerrm);
end $$;

-- LG2 (Sol 2) two losses on one payment: two bills, never overwritten; a replay adds nothing
do $$
declare a uuid := pg_temp.acct('lg2'); ref text;
begin
  perform pg_temp.member(a, 'lg2', 990069201);
  ref := pg_temp.buy_ref(a);
  perform pg_temp.lose(ref, pg_temp.t(2), 'DSP_lg2a', 3000);
  perform pg_temp.lose(ref, pg_temp.t(3), 'DSP_lg2b', 1000);
  perform pg_temp.eq('LG2 two losses: two bills', (select count(*)::text from billing.invoices where account = a and kind = 'owed'), '2');
  perform pg_temp.eq('LG2 ... the amounts add up', pg_temp.st(a, pg_temp.t(3), 'owed_minor'), '4000');
  perform pg_temp.lose(ref, pg_temp.t(3.5), 'DSP_lg2a', 3000);
  perform pg_temp.eq('LG2 a replay of the first adds nothing', pg_temp.st(a, pg_temp.t(3.5), 'owed_minor'), '4000');
  perform pg_temp.eq('LG2 paying one', pg_temp.pay_page(pg_temp.owed(a), pg_temp.t(4))->>'action', 'applied');
  perform pg_temp.eq('LG2 ... leaves the other owed', pg_temp.st(a, pg_temp.t(4), 'owed_minor'), '1000');
  perform pg_temp.eq('LG2 ... and past due', pg_temp.st(a, pg_temp.t(4), 'state'), 'past_due');
  perform pg_temp.eq('LG2 paying the other', pg_temp.pay_page(pg_temp.owed(a), pg_temp.t(4.5))->>'action', 'applied');
  perform pg_temp.eq('LG2 ... the plan runs again', pg_temp.st(a, pg_temp.t(4.5), 'state'), 'active');
exception when others then perform pg_temp.ok('LG2 runs', false, sqlerrm);
end $$;

-- LG3 (Sol 3) a money-back payment made before day 15 counts when it lands after: held up to a
-- day, and later than that it is kept (never refunded) and brings the plan back
do $$
declare a uuid := pg_temp.acct('lg3a'); b uuid := pg_temp.acct('lg3b'); d timestamptz := pg_temp.t(2); ref text; r jsonb;
begin
  perform pg_temp.member(a, 'lg3a', 990069301);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg3a');
  ref := billing.begin_attempt(pg_temp.owed(a), 'card_page', pg_temp.cut(d) - interval '1 hour')->>'reference';
  perform pg_temp.answer(ref, 'pending', pg_temp.cut(d) - interval '30 minutes');
  perform billing.run(pg_temp.cut(d) + interval '1 hour');
  perform pg_temp.eq('LG3 a payment under way at the end holds it', (pg_temp.sub(a)).status, 'past_due');
  perform pg_temp.eq('LG3 ... it lands', billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pg_temp.cut(d) - interval '20 minutes'),
                                                       pg_temp.cut(d) + interval '2 hours')->>'action', 'applied');
  perform pg_temp.eq('LG3 ... the plan runs on', pg_temp.st(a, pg_temp.cut(d) + interval '2 hours', 'state'), 'active');

  perform pg_temp.member(b, 'lg3b', 990069302);
  perform pg_temp.lose(pg_temp.buy_ref(b), d, 'DSP_lg3b');
  ref := billing.begin_attempt(pg_temp.owed(b), 'card_page', pg_temp.cut(d) - interval '1 hour')->>'reference';
  perform pg_temp.answer(ref, 'pending', pg_temp.cut(d) - interval '30 minutes');
  perform billing.run(pg_temp.cut(d) + interval '25 hours');
  perform pg_temp.eq('LG3 held a day at most', (pg_temp.sub(b)).status, 'ended');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pg_temp.cut(d) - interval '20 minutes'),
                             pg_temp.cut(d) + interval '26 hours');
  perform pg_temp.eq('LG3 paid before the end, heard later: kept, not refunded', r->>'action', 'applied');
  perform pg_temp.eq('LG3 ... nothing owed', pg_temp.st(b, pg_temp.cut(d) + interval '26 hours', 'owed_minor'), '0');
  perform pg_temp.eq('LG3 ... the plan is back', pg_temp.st(b, pg_temp.cut(d) + interval '26 hours', 'state'), 'active');
exception when others then perform pg_temp.ok('LG3 runs', false, sqlerrm);
end $$;

-- LG4 (Sol 4) a money-back card page with no final answer does not hold the account for ever
do $$
declare a uuid := pg_temp.acct('lg4'); d timestamptz := pg_temp.t(2); ref text;
begin
  perform pg_temp.member(a, 'lg4', 990069401);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg4');
  ref := billing.begin_attempt(pg_temp.owed(a), 'card_page', pg_temp.cut(d) - interval '2 hours')->>'reference';
  perform pg_temp.answer(ref, 'pending', pg_temp.cut(d) - interval '1 hour');
  perform billing.run(pg_temp.cut(d) + interval '25 hours');
  perform pg_temp.eq('LG4 the plan ended', (pg_temp.sub(a)).status, 'ended');
  perform pg_temp.eq('LG4 a day after the end, no final answer: failed',
    billing.verify_unanswered(ref, pg_temp.cut(d) + interval '25 hours')->>'action', 'failed');
  perform pg_temp.ok('LG4 ... no charge open', not billing.charge_open(a, pg_temp.cut(d) + interval '25 hours'));
exception when others then perform pg_temp.ok('LG4 runs', false, sqlerrm);
end $$;

-- LG720 (SOLAR-720) a plan ended over money taken back: the ended email knows what was owed at
-- the end, even when it is paid before the email goes
do $$
declare a uuid := pg_temp.acct('lg720'); d timestamptz := pg_temp.t(2); o pg_temp.bo;
begin
  perform pg_temp.member(a, 'lg720', 990072001);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg20', 3000);
  perform billing.run(pg_temp.cut(d) + interval '1 hour');
  perform pg_temp.eq('LG720 unpaid by the end: ended', (pg_temp.sub(a)).status, 'ended');
  o := pg_temp.ob(a, 'plan_ended');
  perform pg_temp.eq('LG720 the ended email says why: unpaid', billing.plan_ended_facts(pg_temp.mail(o.id))->>'reason', 'unpaid');
  perform pg_temp.eq('LG720 ... and what was owed at the end', billing.plan_ended_facts(pg_temp.mail(o.id))->>'owed_minor', '3000');
  perform pg_temp.eq('LG720 paid after the end', pg_temp.pay_page(pg_temp.owed(a), pg_temp.cut(d) + interval '2 hours')->>'action', 'applied');
  perform pg_temp.eq('LG720 ... the email still says it was owed at the end', billing.plan_ended_facts(pg_temp.mail(o.id))->>'owed_minor', '3000');
exception when others then perform pg_temp.ok('LG720 runs', false, sqlerrm);
end $$;

-- LG5 (Sol 6) one record of money owed: the bills. The old per-bill column is gone, so no debt
-- sits outside collection (0301 turns any left into bills)
do $$
begin
  perform pg_temp.ok('LG5 amount_owed_minor is gone', not exists (select 1 from information_schema.columns
    where table_schema = 'billing' and table_name = 'invoices' and column_name = 'amount_owed_minor'));
end $$;

-- LG6 (Sol 11, review 1) money-back bills send the renewal's emails: payment due with no card,
-- payment failed, card update when refused for good, the reminder, a receipt
do $$
declare a uuid := pg_temp.acct('lg6'); b uuid := pg_temp.acct('lg6b'); d timestamptz := pg_temp.t(2); ref text; second uuid; c record;
begin
  perform pg_temp.member(a, 'lg6', 990069601);
  ref := pg_temp.buy_ref(a);
  perform pg_temp.lose(ref, d, 'DSP_lg6a', 3000);
  perform pg_temp.lose(ref, d, 'DSP_lg6b', 1000);
  perform pg_temp.ok('LG6 no card: the job charges nothing', pg_temp.job(a, d + interval '1 day') is null);
  perform pg_temp.eq('LG6 ... payment due, for the bill', (pg_temp.ob(a, 'payment_due')).invoice::text, pg_temp.owed(a)::text);
  perform pg_temp.pay_page(pg_temp.owed(a), d + interval '2 days');                   -- a new card
  perform pg_temp.ok('LG6 ... a receipt for it', (pg_temp.ob(a, 'receipt')).invoice is not null);
  second := pg_temp.owed(a);
  perform pg_temp.ok('LG6 the next retry day charges the other', pg_temp.job(a, d + interval '3 days', 'fail') is not null);
  perform pg_temp.eq('LG6 ... failed: payment failed', (pg_temp.ob(a, 'payment_failed')).invoice::text, second::text);
  perform pg_temp.ok('LG6 refused for good', pg_temp.job(a, d + interval '7 days', 'hard') is not null);
  perform pg_temp.eq('LG6 ... card update', (pg_temp.ob(a, 'card_update')).invoice::text, second::text);
  perform pg_temp.pay_page(second, d + interval '8 days');
  perform pg_temp.eq('LG6 ... paid: its receipt', (pg_temp.ob(a, 'receipt')).invoice::text, second::text);

  perform pg_temp.member(b, 'lg6b', 990069602);
  perform pg_temp.lose(pg_temp.buy_ref(b), d, 'DSP_lg6c');
  select * into c from billing.payment_reminder_check(b, pg_temp.owed(b), pg_temp.cut(d) - interval '2 days');
  perform pg_temp.ok('LG6 the reminder goes for a money-back bill', c.stop is null and c.wait is null, c.stop || ' ' || c.wait);
exception when others then perform pg_temp.ok('LG6 runs', false, sqlerrm);
end $$;

-- LG8 (review 2) paid late, with the renewal fallen due meanwhile: still past due, in the same
-- window (no new 15 days), and the renewal is charged next
do $$
declare a uuid := pg_temp.acct('lg8'); pe timestamptz; d timestamptz; r jsonb;
begin
  pe := pg_temp.member(a, 'lg8', 990069801);
  d := pe - interval '3 days';
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg8');
  perform billing.run(pe + interval '1 hour');
  perform pg_temp.eq('LG8 the money taken back is paid after the renewal date',
    pg_temp.pay_page(pg_temp.owed(a), pe + interval '2 days')->>'action', 'applied');
  r := billing.account_state(a, pe + interval '2 days');
  perform pg_temp.eq('LG8 ... still past due: the renewal is unpaid', r->>'state', 'past_due');
  perform pg_temp.eqt('LG8 ... same window', r->>'plan_ends_at', pg_temp.cut(d));
  perform pg_temp.eq('LG8 ... the renewal is due', (select kind from billing.invoices where id = (r->'due_bill'->>'id')::uuid), 'renewal');
  perform pg_temp.ok('LG8 the job charges the renewal', pg_temp.job(a, pe + interval '2 days 1 hour', 'ok') is not null);
  perform pg_temp.eq('LG8 ... paid: active', pg_temp.st(a, pe + interval '2 days 1 hour', 'state'), 'active');
exception when others then perform pg_temp.ok('LG8 runs', false, sqlerrm);
end $$;

-- LG9 (review 4) the card the money came back from is switched off and never charged
do $$
declare a uuid := pg_temp.acct('lg9'); pe timestamptz; r jsonb;
begin
  pe := pg_temp.member(a, 'lg9', 990069901);
  perform pg_temp.job(a, pe, 'ok');                               -- renewed: the purchase is a past bill
  r := pg_temp.lose(pg_temp.buy_ref(a), pe + interval '2 days', 'DSP_lg9');
  perform pg_temp.eq('LG9 lost on a past bill: past due', r->>'action', 'past_due');
  perform pg_temp.ok('LG9 ... its card is off', (billing.active_method(a)).id is null
    and exists (select 1 from billing.payment_methods where account = a and disabled_reason = 'dispute'));
  perform pg_temp.ok('LG9 ... the job charges nothing', pg_temp.job(a, pe + interval '3 days') is null);
exception when others then perform pg_temp.ok('LG9 runs', false, sqlerrm);
end $$;

-- LG10 (review 3) a saved-card charge on a money-back bill, still at the bank on day 15, holds
-- the end as a renewal's does
do $$
declare a uuid := pg_temp.acct('lg10'); d timestamptz := pg_temp.t(2); ref text;
begin
  perform pg_temp.member(a, 'lg10', 990070001);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg10a', 3000);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg10b', 1000);
  perform pg_temp.pay_page(pg_temp.owed(a), d + interval '1 hour');               -- a new card
  ref := pg_temp.job(a, d + interval '14 days');
  perform pg_temp.ok('LG10 day 14 charges the other', ref is not null);
  perform pg_temp.answer(ref, 'pending', d + interval '14 days');
  perform billing.run(pg_temp.cut(d) + interval '1 hour');
  perform pg_temp.eq('LG10 ... held past the end', (pg_temp.sub(a)).status, 'past_due');
  perform pg_temp.eq('LG10 ... it lands', billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', d + interval '14 days 1 minute'),
                                                        pg_temp.cut(d) + interval '2 hours')->>'action', 'applied');
  perform pg_temp.eq('LG10 ... the plan runs on', pg_temp.st(a, pg_temp.cut(d) + interval '2 hours', 'state'), 'active');
exception when others then perform pg_temp.ok('LG10 runs', false, sqlerrm);
end $$;

-- LG11 (Sol 13) never paid: the plan ends on day 15, the amount stays owed and payable; no new
-- plan is sold and the account is not deleted until it is paid
do $$
declare a uuid := pg_temp.acct('lg11'); d timestamptz := pg_temp.t(2); e timestamptz; r jsonb;
begin
  perform pg_temp.member(a, 'lg11', 990070101);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg11');
  perform pg_temp.job(a, d + interval '1 day');
  perform billing.run(pg_temp.cut(d) + interval '25 hours');
  e := pg_temp.cut(d) + interval '2 days';
  perform pg_temp.ok('LG11 unpaid: ends at the end of day 15', (pg_temp.sub(a)).status = 'ended' and (pg_temp.sub(a)).ended_at = pg_temp.cut(d));
  perform pg_temp.ok('LG11 ... still owed', pg_temp.st(a, e, 'owed_minor')::int > 0);
  perform pg_temp.fails('LG11 ... no new plan', format('select billing.start_checkout(%L, %L, %L, 0, %L, %L)', a, 'home', 'month',
    pg_temp.pids('{990070101}'), e), 'money is owed');
  perform pg_temp.fails('LG11 ... no delete', format('select billing.delete_account(%L, %L)', a, e), 'money is owed');
  r := billing.pay_now(a, e);
  perform pg_temp.eq('LG11 pay now is the money taken back', r->>'invoice', pg_temp.owed(a)::text);
  perform pg_temp.eq('LG11 ... paid on a card page', pg_temp.pay_page((r->>'invoice')::uuid, e)->>'action', 'applied');
  perform pg_temp.eq('LG11 ... nothing owed', pg_temp.st(a, e, 'owed_minor'), '0');
  perform pg_temp.eq('LG11 ... the plan stays ended', pg_temp.st(a, e, 'state'), 'ended');
  perform pg_temp.ok('LG11 ... a new plan may start', billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990070101}'), e) ? 'invoice');
exception when others then perform pg_temp.ok('LG11 runs', false, sqlerrm);
end $$;

-- LG12 (Sol re-check 1) a renewal charged before the loss, heard after the job ended the plan while
-- money taken back is still owed: the plan stays ended and the renewal is refunded (no error)
do $$
declare a uuid := pg_temp.acct('lg12'); pe timestamptz; d timestamptz; ref text; r jsonb;
begin
  pe := pg_temp.member(a, 'lg12', 990070201);
  ref := pg_temp.job(a, pe);                                     -- the renewal charge is at the bank
  d := pe + interval '1 hour';
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg12');
  perform billing.run(pg_temp.cut(d) + interval '25 hours');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pe + interval '5 minutes'),
                             pg_temp.cut(d) + interval '26 hours');
  perform pg_temp.eq('LG12 renewal heard after the end, money still owed: refunded', r->>'action', 'refund');
  perform pg_temp.eq('LG12 ... the plan stays ended', (pg_temp.sub(a)).status, 'ended');
exception when others then perform pg_temp.ok('LG12 runs', false, sqlerrm);
end $$;

-- LG13 (Sol re-check 2) money taken back paid after day 15, before the job has run: kept, but the
-- plan does not come back (as when the job ran first)
do $$
declare a uuid := pg_temp.acct('lg13'); d timestamptz := pg_temp.t(2);
begin
  perform pg_temp.member(a, 'lg13', 990070301);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg13');
  perform pg_temp.eq('LG13 paid after the end', pg_temp.pay_page(pg_temp.owed(a), pg_temp.cut(d) + interval '1 hour')->>'action', 'applied');
  perform pg_temp.ok('LG13 ... the plan does not run again', (pg_temp.sub(a)).status <> 'active');
  perform pg_temp.eq('LG13 ... ended', pg_temp.st(a, pg_temp.cut(d) + interval '1 hour', 'state'), 'ended');
exception when others then perform pg_temp.ok('LG13 runs', false, sqlerrm);
end $$;

-- LG14 (Sol re-check 3) a money-back card page opened after the plan ended, never answered, is
-- failed a day after it opened, so the owner can pay again
do $$
declare a uuid := pg_temp.acct('lg14'); d timestamptz := pg_temp.t(2); ref text; e timestamptz;
begin
  perform pg_temp.member(a, 'lg14', 990070401);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg14');
  perform billing.run(pg_temp.cut(d) + interval '25 hours');
  e := pg_temp.cut(d) + interval '3 days';
  ref := billing.begin_attempt(pg_temp.owed(a), 'card_page', e)->>'reference';
  perform pg_temp.answer(ref, 'pending', e);
  perform pg_temp.eq('LG14 a day on, no final answer: failed', billing.verify_unanswered(ref, e + interval '25 hours')->>'action', 'failed');
  perform pg_temp.ok('LG14 ... a new page opens', billing.begin_attempt(pg_temp.owed(a), 'card_page', e + interval '25 hours') ? 'reference');
exception when others then perform pg_temp.ok('LG14 runs', false, sqlerrm);
end $$;

-- LG15 (Sol re-check 7) two disputes open on one payment: the first resolved leaves the other open
do $$
declare a uuid := pg_temp.acct('lg15'); ref text;
begin
  perform pg_temp.member(a, 'lg15', 990070501);
  ref := pg_temp.buy_ref(a);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(2), 'DSP_lg15a');
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(2), 'DSP_lg15b');
  perform pg_temp.lose(ref, pg_temp.t(3), 'DSP_lg15a', 1000);
  perform pg_temp.eq('LG15 the other dispute is still open', pg_temp.st(a, pg_temp.t(3), 'dispute_open'), 'true');
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(3.1), 'DSP_lg15d');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'resolved', false, null, pg_temp.t(3.2), 'DSP_lg15d');
  perform pg_temp.eq('LG15 the later one won first: the earlier is still open (Sol 3rd check 4)', pg_temp.st(a, pg_temp.t(3.2), 'dispute_open'), 'true');
  perform pg_temp.lose(ref, pg_temp.t(4), 'DSP_lg15b', 2000);
  perform pg_temp.eq('LG15 ... its loss counts too', pg_temp.st(a, pg_temp.t(4), 'owed_minor'), '3000');
  perform pg_temp.eq('LG15 ... and none is open now', pg_temp.st(a, pg_temp.t(4), 'dispute_open'), 'false');
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(5), 'DSP_lg15c');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'resolved', false, null, pg_temp.t(6), null);
  perform pg_temp.eq('LG15 a resolve with no dispute id closes the open one (review 4)', pg_temp.st(a, pg_temp.t(6), 'dispute_open'), 'false');
exception when others then perform pg_temp.ok('LG15 runs', false, sqlerrm);
end $$;

-- LG16 (review 3) money taken back with no plan running: the owner is emailed that it is due
do $$
declare a uuid := pg_temp.acct('lg16'); pe timestamptz; r jsonb;
begin
  pe := pg_temp.member(a, 'lg16', 990070601);
  perform billing.cancel(a, pg_temp.t(1));
  r := pg_temp.lose(pg_temp.buy_ref(a), pe + interval '2 days', 'DSP_lg16');
  perform pg_temp.eq('LG16 lost after the plan ended: owed', r->>'action', 'owed');
  perform pg_temp.eq('LG16 ... payment due, for the bill', (pg_temp.ob(a, 'payment_due')).invoice::text, pg_temp.owed(a)::text);
  perform pg_temp.eq('LG16 ... it goes', pg_temp.guard(a, 'payment_due', pe + interval '2 days'), 'send');
exception when others then perform pg_temp.ok('LG16 runs', false, sqlerrm);
end $$;

-- LG17 (review 5) a renewal card page with no answer on its due day is marked, so it holds the plan
do $$
declare a uuid := pg_temp.acct('lg17'); pe timestamptz; ref text;
begin
  pe := pg_temp.member(a, 'lg17', 990070701);
  ref := billing.begin_attempt((billing.pay_now(a, pe)->>'invoice')::uuid, 'card_page', pe)->>'reference';
  perform billing.verify_unanswered(ref, pe + interval '2 hours');
  perform pg_temp.ok('LG17 marked unanswered', (select verify_unanswered_at is not null from billing.payment_attempts where reference = ref));
exception when others then perform pg_temp.ok('LG17 runs', false, sqlerrm);
end $$;

-- LG18 (Sol 3rd check 3) two money-back bills: one paid after day 15, the other paid before it and
-- heard late: the plan does not come back (as when the late one was heard first)
do $$
declare a uuid := pg_temp.acct('lg18'); d timestamptz := pg_temp.t(2); ref text; first uuid; r jsonb;
begin
  perform pg_temp.member(a, 'lg18', 990070801);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg18a', 3000);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg18b', 1000);
  first := pg_temp.owed(a);
  ref := billing.begin_attempt(first, 'card_page', pg_temp.cut(d) - interval '1 hour')->>'reference';
  perform pg_temp.answer(ref, 'pending', pg_temp.cut(d) - interval '30 minutes');
  perform billing.run(pg_temp.cut(d) + interval '25 hours');
  update billing.payment_attempts set claimed_until = pg_temp.cut(d) + interval '2 days' where reference = ref;   -- its page still in its lease
  perform pg_temp.pay_page((select id from billing.invoices where account = a and kind = 'owed' and status = 'open' and id <> first),
                           pg_temp.cut(d) + interval '25 hours');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pg_temp.cut(d) - interval '20 minutes'),
                             pg_temp.cut(d) + interval '26 hours');
  perform pg_temp.eq('LG18 the early one heard last: kept', r->>'action', 'applied');
  perform pg_temp.eq('LG18 ... nothing owed', pg_temp.st(a, pg_temp.cut(d) + interval '26 hours', 'owed_minor'), '0');
  perform pg_temp.eq('LG18 ... the plan stays ended', (pg_temp.sub(a)).status, 'ended');
exception when others then perform pg_temp.ok('LG18 runs', false, sqlerrm);
end $$;

-- LG19 (Sol 3rd check 6) a renewal page opened after its plan's cutoff (the job late) fails a day
-- after it opened, so it does not hold the account for ever
do $$
declare a uuid := pg_temp.acct('lg19'); pe timestamptz; ref text; e timestamptz;
begin
  pe := pg_temp.member(a, 'lg19', 990070901);
  e := pe + interval '20 days';
  ref := billing.begin_attempt((billing.pay_now(a, e)->>'invoice')::uuid, 'card_page', e)->>'reference';
  perform pg_temp.answer(ref, 'pending', e);
  perform billing.run(e + interval '1 hour');
  perform pg_temp.eq('LG19 a day after it opened: failed', billing.verify_unanswered(ref, e + interval '25 hours')->>'action', 'failed');
exception when others then perform pg_temp.ok('LG19 runs', false, sqlerrm);
end $$;

-- LG20 (Sol 3rd check 8) money taken back on an account read by a grant only: emailed as due
do $$
declare a uuid := pg_temp.acct('lg20'); pe timestamptz;
begin
  pe := pg_temp.member(a, 'lg20', 990071001);
  perform billing.cancel(a, pg_temp.t(1));
  insert into billing.grants (account, places, starts_at, reason) values (a, 2, pe + interval '1 day', 'state test');
  perform pg_temp.lose(pg_temp.buy_ref(a), pe + interval '2 days', 'DSP_lg20');
  perform pg_temp.eq('LG20 grant only: payment due goes', pg_temp.guard(a, 'payment_due', pe + interval '2 days'), 'send');
exception when others then perform pg_temp.ok('LG20 runs', false, sqlerrm);
end $$;

-- LG21 (Sol last check 2) a renewal refunded because money was owed does not use up its retry
-- day: paid back on day 14, the job charges the renewal again before the end
do $$
declare a uuid := pg_temp.acct('lg21'); pe timestamptz; ren text; d timestamptz;
begin
  pe := pg_temp.member(a, 'lg21', 990071101);
  perform pg_temp.job(a, pe, 'fail');
  d := pe + interval '14 days';
  ren := pg_temp.job(a, d);                                      -- the last retry, at the bank
  perform pg_temp.lose(pg_temp.buy_ref(a), d + interval '1 hour', 'DSP_lg21');
  perform pg_temp.eq('LG21 the renewal lands while owed: refunded', pg_temp.answer(ren, 'ok', d + interval '2 hours')->>'action', 'refund');
  perform pg_temp.pay_page(pg_temp.owed(a), d + interval '3 hours');
  perform pg_temp.ok('LG21 paid back: the job charges the renewal again', pg_temp.job(a, d + interval '4 hours', 'ok') is not null);
  perform pg_temp.eq('LG21 ... active', pg_temp.st(a, d + interval '4 hours', 'state'), 'active');
exception when others then perform pg_temp.ok('LG21 runs', false, sqlerrm);
end $$;

-- LG22 (Sol last check 3) as LG18 with the job late: the newer bill paid after day 15, the older one
-- paid before it and heard after: the plan does not run again
do $$
declare a uuid := pg_temp.acct('lg22'); d timestamptz := pg_temp.t(2); ref text; first uuid;
begin
  perform pg_temp.member(a, 'lg22', 990071201);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg22a', 3000);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_lg22b', 1000);
  first := pg_temp.owed(a);
  ref := billing.begin_attempt(first, 'card_page', pg_temp.cut(d) - interval '1 hour')->>'reference';
  perform pg_temp.answer(ref, 'pending', pg_temp.cut(d) - interval '30 minutes');
  update billing.payment_attempts set claimed_until = pg_temp.cut(d) + interval '2 days' where reference = ref;
  perform pg_temp.pay_page((select id from billing.invoices where account = a and kind = 'owed' and status = 'open' and id <> first),
                           pg_temp.cut(d) + interval '1 hour');
  perform billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pg_temp.cut(d) - interval '20 minutes'),
                                pg_temp.cut(d) + interval '2 hours');
  perform pg_temp.ok('LG22 the plan does not run again', (pg_temp.sub(a)).status <> 'active');
exception when others then perform pg_temp.ok('LG22 runs', false, sqlerrm);
end $$;

-- LG23 (Sol last check 4) a late notice of a resolved dispute does not reopen it; a resolve with no
-- id still closes a dispute left open after another resolved
do $$
declare a uuid := pg_temp.acct('lg23'); ref text;
begin
  perform pg_temp.member(a, 'lg23', 990071301);
  ref := pg_temp.buy_ref(a);
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(2), 'DSP_lg23a');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'resolved', false, null, pg_temp.t(3), 'DSP_lg23a');
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(3.2), 'DSP_lg23x');
  perform billing.record_dispute(ref, 'charge.dispute.remind', 'awaiting-merchant-feedback', false, null, pg_temp.t(3.5), 'DSP_lg23a');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'resolved', false, null, pg_temp.t(3.7), 'DSP_lg23x');
  perform pg_temp.eq('LG23 a late notice of a resolved dispute does not reopen it', pg_temp.st(a, pg_temp.t(3.7), 'dispute_open'), 'false');
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(4), 'DSP_lg23b');
  perform billing.record_dispute(ref, 'charge.dispute.create', 'awaiting-merchant-feedback', false, null, pg_temp.t(4), 'DSP_lg23c');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'resolved', false, null, pg_temp.t(5), 'DSP_lg23c');
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'resolved', false, null, pg_temp.t(6), null);
  perform pg_temp.eq('LG23 a resolve with no id closes the one left', pg_temp.st(a, pg_temp.t(6), 'dispute_open'), 'false');
exception when others then perform pg_temp.ok('LG23 runs', false, sqlerrm);
end $$;

-- RF1 (SOLAR-718, B18 as decided 11 Nov, SOLAR-489) a payment refunded by hand stays in the
-- payment list with the amount that came back: all of it, or part
do $$
declare a uuid := pg_temp.acct('rf1'); ref text; b jsonb;
begin
  perform pg_temp.member(a, 'rf1', 990071401);
  ref := pg_temp.buy_ref(a);
  perform billing.record_refund_event(ref, 'processed', 'RF_rf1a', 1000, null, pg_temp.t(1));
  perform billing.record_refund_event(ref, 'processed', 'RF_rf1b', 1000, null, pg_temp.t(1.1));
  b := billing.screen_state(a, pg_temp.t(2))->'bills'->0;
  perform pg_temp.eq('RF1 a part refund: still listed, with the amount back', b->>'refunded_minor', '2000');
exception when others then perform pg_temp.ok('RF1 runs', false, sqlerrm);
end $$;

-- B16 (rules: Changed) a saved-card charge still pending after 24 hours is not failed on the
-- clock: it stays open, holds every new charge on the account, day 15 still ends the plan, and a
-- late success made before the end brings the plan back with no second charge
do $$
declare a uuid := pg_temp.acct('b16'); pe timestamptz; ref text; r jsonb; e timestamptz; inv uuid;
begin
  pe := pg_temp.member(a, 'b16', 990071501);
  ref := pg_temp.job(a, pe);
  perform pg_temp.answer(ref, 'pending', pe);                      -- a bank check
  perform pg_temp.answer(ref, 'pending', pe + interval '25 hours');
  perform pg_temp.eq('B16 still pending a day on: open, not failed', (select status from billing.payment_attempts where reference = ref), 'pending');
  perform pg_temp.ok('B16 ... the retry day charges nothing', pg_temp.job(a, pe + interval '3 days') is null);
  perform pg_temp.ok('B16 ... it is alerted', exists (select 1 from jsonb_array_elements(billing.alerts(pe + interval '3 days')) x
                                                       where x->>'kind' = 'attempt_pending' and x->>'ref' = ref));
  perform billing.run(pg_temp.cut(pe) + interval '25 hours');
  perform pg_temp.eq('B16 day 15 still ends the plan', (pg_temp.sub(a)).status, 'ended');
  e := pg_temp.cut(pe) + interval '30 hours';
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990071501}'), e)->>'invoice')::uuid;
  perform pg_temp.ok('B16 ... a new plan asks about it first (Sol 3)', billing.begin_attempt(inv, 'saved_card', e)->'verify' ? ref);
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', e + interval '1 hour'), e + interval '1 hour');
  perform pg_temp.eq('B16 the late success brings the plan back', r->>'action', 'applied');
  perform pg_temp.eq('B16 ... active', pg_temp.st(a, e + interval '1 hour', 'state'), 'active');
  perform pg_temp.eq('B16 ... one charge', (select count(*)::text from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                                              where i.account = a and i.kind = 'renewal' and pa.status = 'success'), '1');
exception when others then perform pg_temp.ok('B16 runs', false, sqlerrm);
end $$;

-- B16b (Sol 718/B16 check) a saved-card renewal sent before day 15 that settles after the day's
-- hold, before the job has ended the plan: applied, as it would be after the job (revive)
do $$
declare a uuid := pg_temp.acct('b16b'); pe timestamptz; ref text; r jsonb;
begin
  pe := pg_temp.member(a, 'b16b', 990071601);
  perform pg_temp.job(a, pe, 'fail');
  ref := pg_temp.job(a, pe + interval '14 days');
  perform pg_temp.answer(ref, 'pending', pe + interval '14 days');
  r := billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pg_temp.cut(pe) + interval '25 hours'),
                             pg_temp.cut(pe) + interval '25 hours');
  perform pg_temp.eq('B16b settled after the hold, job not run: applied', r->>'action', 'applied');
  perform pg_temp.eq('B16b ... active', pg_temp.st(a, pg_temp.cut(pe) + interval '25 hours', 'state'), 'active');
exception when others then perform pg_temp.ok('B16b runs', false, sqlerrm);
end $$;

-- B16c (Sol) a money-back charge sent before the renewal date and settled after it: the renewal
-- is due, so the plan stays past due in its window
do $$
declare a uuid := pg_temp.acct('b16c'); pe timestamptz; d timestamptz; ref text; r jsonb;
begin
  pe := pg_temp.member(a, 'b16c', 990071701);
  d := pe - interval '4 days';
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_b16ca', 3000);
  perform pg_temp.lose(pg_temp.buy_ref(a), d, 'DSP_b16cb', 1000);
  perform pg_temp.pay_page(pg_temp.owed(a), d + interval '1 hour');               -- a new card
  ref := pg_temp.job(a, d + interval '3 days');                                  -- before the renewal date
  perform pg_temp.answer(ref, 'pending', d + interval '3 days');
  perform billing.apply_payment(ref, pg_temp.tx_ok(ref) || jsonb_build_object('paid_at', pe + interval '1 day'), pe + interval '1 day');
  r := billing.account_state(a, pe + interval '1 day');
  perform pg_temp.eq('B16c settled after the renewal date: past due', r->>'state', 'past_due');
  perform pg_temp.eqt('B16c ... same window', r->>'past_due_since', d);
exception when others then perform pg_temp.ok('B16c runs', false, sqlerrm);
end $$;

-- B16d (Sol) tries Paystack does not answer go to the back of the verify list, so they cannot
-- starve the others
do $$
declare a uuid := pg_temp.acct('b16d'); b uuid := pg_temp.acct('b16e'); pe timestamptz; r1 text; r2 text; v jsonb;
begin
  pe := pg_temp.member(a, 'b16d', 990071801);
  perform pg_temp.member(b, 'b16e', 990071802);
  r1 := billing.begin_attempt((billing.pay_now(a, pe)->>'invoice')::uuid, 'saved_card', pe)->>'reference';
  r2 := billing.begin_attempt((billing.pay_now(b, pe)->>'invoice')::uuid, 'saved_card', pe + interval '1 minute')->>'reference';
  perform billing.verify_unanswered(r1, pe + interval '1 hour');
  -- only these two are due a verify (the run lists 200)
  update billing.payment_attempts set claimed_until = pe + interval '1 day'
   where status in ('created', 'pending', 'unknown') and reference not in (r1, r2);
  v := billing.run(pe + interval '2 hours')->'verify';
  perform pg_temp.ok('B16d the unanswered one goes after the other', (select o from jsonb_array_elements_text(v) with ordinality t(x, o) where x = r2)
                                                                      < (select o from jsonb_array_elements_text(v) with ordinality t(x, o) where x = r1), v::text);
exception when others then perform pg_temp.ok('B16d runs', false, sqlerrm);
end $$;

-- RF2 (Sol) a second payment on a paid bill, refunded: the payment kept is not marked refunded
do $$
declare a uuid := pg_temp.acct('rf2'); inv uuid; r1 text; r2 text; b jsonb;
begin
  perform pg_temp.link(a, 'rf2', '{990071901}', pg_temp.t(0));
  inv := (billing.start_checkout(a, 'home', 'month', 0, pg_temp.pids('{990071901}'), pg_temp.t(0))->>'invoice')::uuid;
  r1 := billing.begin_attempt(inv, 'card_page', pg_temp.t(0))->>'reference';
  update billing.payment_attempts set replaced_at = pg_temp.t(0) where reference = r1;   -- a second page on the same bill
  r2 := billing.begin_attempt(inv, 'card_page', pg_temp.t(0) + interval '1 minute')->>'reference';
  perform pg_temp.answer(r1, 'ok', pg_temp.t(0) + interval '2 minutes');
  perform pg_temp.answer(r2, 'ok', pg_temp.t(0) + interval '3 minutes');
  perform pg_temp.ok('RF2 one kept, one refunded', (select count(*) filter (where status = 'success') = 1 and count(*) filter (where status = 'not_applied') = 1
                                                   from billing.payment_attempts where invoice = inv));
  update billing.refunds set status = 'processed'
   where attempt in (select id from billing.payment_attempts where invoice = inv and status = 'not_applied');
  b := billing.screen_state(a, pg_temp.t(1))->'bills'->0;
  perform pg_temp.eq('RF2 the payment kept: nothing refunded', b->>'refunded_minor', '0');
exception when others then perform pg_temp.ok('RF2 runs', false, sqlerrm);
end $$;

-- RN (SOLAR-755) the yearly renewal notice: 60 days before the plan renews (terms.html), once
-- per renewal, yearly plans only.
create function pg_temp.yearly(p_name text, p_plant bigint, p_plan text default 'home') returns uuid language plpgsql as $$
declare a uuid := pg_temp.acct(p_name);
begin
  perform pg_temp.link(a, p_name, array[p_plant], pg_temp.t(0));
  perform pg_temp.buy(a, p_plan, 'year', array[pg_temp.pid(p_plant)], pg_temp.t(0), 'AUTH_' || p_name);
  return a;
end $$;
create function pg_temp.notices(a uuid) returns text language sql as $$
  select count(*)::text from pg_temp.bo where account = a and key = 'renewal_soon'
$$;
-- what the queue would send at p_at: 'send', or why it was dropped
create function pg_temp.notice_try(a uuid, p_at timestamptz) returns text language plpgsql as $$
declare why text := pg_temp.guard(a, 'renewal_soon', p_at); i bigint := (pg_temp.ob(a, 'renewal_soon')).id;
begin
  if why = 'send' then perform pg_temp.done(i, p_at);
  else update msg.outbox set status = 'dropped', drop_reason = why, done_at = p_at where event_id = i and channel = 'email'; end if;
  return why;
end $$;

-- RN1 on the 60th day, not before; once, and again for the next year's renewal
do $$
declare a uuid := pg_temp.yearly('rn1', 990075501); pe timestamptz; pe2 timestamptz; o pg_temp.bo;
begin
  pe := (pg_temp.sub(a)).period_end;
  perform billing.outbox_sweep(pe - interval '60 days' - interval '1 second');
  perform pg_temp.eq('RN1 not before the 60th day', pg_temp.notices(a), '0');
  perform billing.outbox_sweep(pe - interval '60 days');
  o := pg_temp.ob(a, 'renewal_soon');
  perform pg_temp.eq('RN1 queued on the 60th day', pg_temp.notices(a), '1');
  perform pg_temp.eqt('RN1 it may go at once', o.not_before::text, pe - interval '60 days');
  perform pg_temp.eqt('RN1 it can wait until the renewal', o.expires_at::text, pe);
  perform pg_temp.eq('RN1 it sends', pg_temp.notice_try(a, pe - interval '60 days'), 'send');
  perform billing.outbox_sweep(pe - interval '59 days');
  perform billing.outbox_sweep(pe - interval '7 days');
  perform billing.outbox_sweep(pe - interval '1 minute');
  perform pg_temp.eq('RN1 once, also at the old 7 days', pg_temp.notices(a), '1');
  perform pg_temp.job(a, pe, 'ok');
  pe2 := (pg_temp.sub(a)).period_end;
  perform pg_temp.ok('RN1 renewed for a year', pe2 > pe + interval '360 days', pe2::text);
  perform billing.outbox_sweep(pe2 - interval '61 days');
  perform pg_temp.eq('RN1 the next renewal: not at 61 days', pg_temp.notices(a), '1');
  perform billing.outbox_sweep(pe2 - interval '60 days');
  perform pg_temp.eq('RN1 the next renewal: its own notice', pg_temp.notices(a), '2');
exception when others then perform pg_temp.ok('RN1 runs', false, sqlerrm);
end $$;

-- RN2 first swept inside the 60 days (the release): once, unless the old 7-day notice went
do $$
declare a uuid := pg_temp.yearly('rn2', 990075502); b uuid; pe timestamptz; s billing.subscriptions;
begin
  s := pg_temp.sub(a); pe := s.period_end;
  perform billing.outbox_sweep(pe - interval '30 days');
  perform billing.outbox_sweep(pe - interval '29 days');
  perform pg_temp.eq('RN2 already inside 60 days: once', pg_temp.notices(a), '1');
  -- made after those sweeps, so its first notice is the old one
  b := pg_temp.yearly('rn2b', 990075503);
  s := pg_temp.sub(b);
  perform billing.outbox_put(b, 'renewal_soon', null, s.id::text,
    'renewal_soon:' || s.id || ':' || extract(epoch from s.period_end)::bigint, pe - interval '7 days', pe, pe - interval '7 days');
  perform pg_temp.eqt('RN2 the old notice is the one queued', (pg_temp.ob(b, 'renewal_soon')).not_before::text, pe - interval '7 days');
  perform pg_temp.notice_try(b, pe - interval '7 days');
  perform billing.outbox_sweep(pe - interval '6 days');
  perform pg_temp.eq('RN2 the 7-day notice went: no second', pg_temp.notices(b), '1');
exception when others then perform pg_temp.ok('RN2 runs', false, sqlerrm);
end $$;

-- RN3 a cancelled plan gets none; cancelled before it was sent, then kept: it goes after all, once
do $$
declare a uuid := pg_temp.yearly('rn3', 990075504); b uuid := pg_temp.yearly('rn3b', 990075505); c uuid; pe timestamptz;
begin
  pe := (pg_temp.sub(a)).period_end;
  perform billing.cancel(a, pe - interval '100 days');
  perform billing.outbox_sweep(pe - interval '60 days');
  perform pg_temp.eq('RN3 cancelled: none', pg_temp.notices(a), '0');
  perform billing.undo_cancel(a, pe - interval '20 days');
  perform billing.outbox_sweep(pe - interval '20 days');
  perform pg_temp.eq('RN3 kept 20 days before: it goes then', pg_temp.notice_try(a, pe - interval '20 days'), 'send');
  perform billing.cancel(a, pe - interval '10 days');
  perform billing.undo_cancel(a, pe - interval '9 days');
  perform billing.outbox_sweep(pe - interval '9 days');
  perform pg_temp.eq('RN3 already sent: not again', pg_temp.notices(a), '1');
  -- b: queued, cancelled before it left, then kept
  perform billing.outbox_sweep(pe - interval '60 days');
  perform billing.cancel(b, pe - interval '60 days' + interval '1 minute');
  perform pg_temp.eq('RN3 cancelled before it left: dropped', pg_temp.notice_try(b, pe - interval '60 days' + interval '2 minutes'), 'not renewing');
  perform billing.outbox_sweep(pe - interval '59 days');
  perform pg_temp.eq('RN3 still cancelled: nothing queued', pg_temp.notices(b), '1');
  perform billing.undo_cancel(b, pe - interval '58 days');
  perform billing.outbox_sweep(pe - interval '58 days');
  perform pg_temp.eq('RN3 kept: it goes after all', pg_temp.notice_try(b, pe - interval '58 days'), 'send');
  perform billing.outbox_sweep(pe - interval '57 days');
  perform pg_temp.eq('RN3 sent once', (select count(*)::text from pg_temp.bo where account = b and key = 'renewal_soon' and status = 'sent'), '1');
  perform pg_temp.eq('RN3 no third row', pg_temp.notices(b), '2');
  -- c: handed to the mail service and its answer lost (the row holds its call's key): it may have
  -- gone, so a cancel and its undo send no second
  c := pg_temp.yearly('rn3c', 990075508);
  perform billing.outbox_sweep(pe - interval '60 days');
  update msg.outbox set batch_key = 'ms-rn3c' where event_id = (pg_temp.ob(c, 'renewal_soon')).id and channel = 'email';
  perform billing.cancel(c, pe - interval '60 days' + interval '1 minute');
  perform pg_temp.eq('RN3 cancelled after it may have gone: dropped', pg_temp.notice_try(c, pe - interval '60 days' + interval '2 minutes'), 'not renewing');
  perform billing.undo_cancel(c, pe - interval '58 days');
  perform billing.outbox_sweep(pe - interval '58 days');
  perform pg_temp.eq('RN3 kept: no second', pg_temp.notices(c), '1');
exception when others then perform pg_temp.ok('RN3 runs', false, sqlerrm);
end $$;

-- RN4 a monthly plan gets none, at any time
do $$
declare a uuid := pg_temp.acct('rn4'); pe timestamptz;
begin
  pe := pg_temp.member(a, 'rn4', 990075506);
  perform billing.outbox_sweep(pe - interval '25 days');
  perform billing.outbox_sweep(pe - interval '1 day');
  perform pg_temp.eq('RN4 monthly: none', pg_temp.notices(a), '0');
exception when others then perform pg_temp.ok('RN4 runs', false, sqlerrm);
end $$;

-- RN5 card_expiring keeps its 30 days
do $$
declare a uuid := pg_temp.yearly('rn5', 990075507); pe timestamptz;
begin
  pe := (pg_temp.sub(a)).period_end;
  update billing.payment_methods set exp_month = extract(month from pe - interval '2 months'), exp_year = extract(year from pe - interval '2 months') where account = a;
  perform billing.outbox_sweep(pe - interval '31 days');
  perform pg_temp.ok('RN5 card expiring: not at 31 days', (pg_temp.ob(a, 'card_expiring')).id is null);
  perform billing.outbox_sweep(pe - interval '30 days');
  perform pg_temp.ok('RN5 card expiring: at 30 days', (pg_temp.ob(a, 'card_expiring')).id is not null);
exception when others then perform pg_temp.ok('RN5 runs', false, sqlerrm);
end $$;

-- RG SOLAR-765 a billing function from before the claim (deploy gap, rollback): it names no 'claims',
-- sends what it is given, whole where no sum is named. Each case: what the job gives it, then the new function.
do $$
declare
  t record; a uuid; rf uuid; ref text; paid int; o jsonb; w jsonb; i int := 0; inv uuid;
begin
  for t in select * from (values
      ('RGa whole', '', 'whole'),
      ('RGb rest after a hand refund', 'hand', 'rest'),
      ('RGc hand refund after it was owed', 'late_hand', 'wait'),
      ('RGd hand refund failed since', 'hand_failed', 'wait'),
      ('RGe second hand refund since', 'hand_twice', 'wait'),
      ('RGf another sum taken, part by hand', 'wrong', 'wait'),
      ('RGg tried before', 'tried', 'wait'),
      ('RGh sending, its claim ran out', 'sending', 'wait'),
      ('RGi a dispute won', 'won', 'wait'),
      ('RGj the bank took part', 'bank', 'wait'),
      ('RGk a dispute open', 'open', 'none'),
      ('RGl hand refund of no known sum', 'hand_null', 'wait'),
      ('RGm sent, in flight', 'in_flight', 'none')) v(label, what, expect) loop
    i := i + 1;
    a := pg_temp.acct('rg' || i); perform pg_temp.member(a, 'rg' || i, 990076700 + i); ref := pg_temp.buy_ref(a);
    paid := (select amount_minor from billing.payment_attempts where reference = ref);
    if t.what in ('hand', 'hand_failed', 'hand_twice', 'wrong') then
      perform billing.record_refund_event(ref, 'processed', '7670' || i, 1000, null, now());
    end if;
    select billing.refund_rest(pa, a, case when t.what = 'wrong' then 'wrong_amount' else 'stale' end, now()) into rf from billing.payment_attempts pa where pa.reference = ref;
    if t.what in ('late_hand', 'hand_null') then perform billing.record_refund_event(ref, 'processed', '7671' || i, 1000, null, now()); end if;
    if t.what = 'hand_null' then update billing.refunds set amount_minor = null where reference = ref and reason = 'manual'; end if;
    if t.what = 'hand_failed' then update billing.refunds set status = 'failed' where reference = ref and reason = 'manual'; end if;
    if t.what = 'hand_twice' then perform billing.record_refund_event(ref, 'processed', '7672' || i, 500, null, now()); end if;
    if t.what = 'tried' then update billing.refunds set status = 'failed', tries = 1, next_try_at = now() - interval '1 minute' where id = rf; end if;
    if t.what = 'sending' then update billing.refunds set status = 'sending', tries = 1, claimed_until = now() - interval '1 minute' where id = rf; end if;
    if t.what = 'in_flight' then update billing.refunds set status = 'sending', tries = 1, claimed_until = now() + interval '9 minutes' where id = rf; end if;
    if t.what in ('won', 'open', 'bank') then perform billing.record_dispute(ref, 'charge.dispute.create', 'x', false, null, now(), 'RG' || i); end if;
    if t.what = 'won' then perform billing.record_dispute(ref, 'charge.dispute.resolve', 'won', false, null, now(), 'RG' || i); end if;
    if t.what = 'bank' then perform pg_temp.lose(ref, now(), 'RG' || i, 300); end if;
    -- (one a run: this case's is the only one to send)
    update billing.refunds set next_try_at = now() + interval '1 year' where id <> rf and status in ('due', 'failed');
    -- what the old function's job gets
    select x into o from jsonb_array_elements(public.billing_v2('run')->'refunds') x where (x->>'refund')::uuid = rf;
    perform pg_temp.eq(t.label || ': the old function sends', case when o is null then 'nothing' when o->>'amount_minor' is null then 'whole' else o->>'amount_minor' end,
      case t.expect when 'whole' then 'whole' when 'rest' then (paid - 1000)::text else 'nothing' end);
    -- and the next job, its own or the new one, never while that may be on its way
    perform pg_temp.ok(t.label || ': the old function is given it once',
      not exists (select 1 from jsonb_array_elements(public.billing_v2('run')->'refunds') x where (x->>'refund')::uuid = rf));
    select x into w from jsonb_array_elements(public.billing_v2('run', '{"claims": true}')->'refunds') x where (x->>'refund')::uuid = rf;
    perform pg_temp.ok(t.label || ': the new function ' || case t.expect when 'wait' then 'has it at once' else 'does not' end, (w is not null) = (t.expect = 'wait'), w::text);
    if t.expect in ('whole', 'rest') then
      if t.expect = 'whole' then
        perform public.billing_v2('record_refund', jsonb_build_object('refund', rf, 'error', null, 'provider_id', '7679' || i));
        perform pg_temp.eq(t.label || ': its answer counts', (select status from billing.refunds where id = rf), 'pending');
      else
        -- it died before its answer: the new function asks first, and a late answer of the old one changes nothing
        update billing.refunds set claimed_until = now() - interval '1 minute' where id = rf;
        perform pg_temp.ok(t.label || ': died: the new function asks first', (billing.claim_refund(rf, now())->>'ask')::boolean);
        perform public.billing_v2('record_refund', jsonb_build_object('refund', rf, 'error', null, 'provider_id', '7679' || i));
        perform pg_temp.eq(t.label || ': ... the old one''s late answer is not its', (select status || tries from billing.refunds where id = rf), 'sending2');
      end if;
    elsif t.expect = 'wait' then
      perform pg_temp.ok(t.label || ': the new function asks first', (billing.claim_refund(rf, now())->>'ask')::boolean);
    end if;
  end loop;
  -- one a run; its failure told before its answer stands
  a := pg_temp.acct('rgq'); perform pg_temp.member(a, 'rgq', 990076722); ref := pg_temp.buy_ref(a);
  select billing.refund_rest(pa, a, 'stale', now()) into rf from billing.payment_attempts pa where pa.reference = ref;
  a := pg_temp.acct('rgr'); perform pg_temp.member(a, 'rgr', 990076723);
  perform billing.refund_rest(pa, a, 'stale', now()) from billing.payment_attempts pa where pa.reference = pg_temp.buy_ref(a);
  o := public.billing_v2('run')->'refunds';
  perform pg_temp.eq('RGq one refund a run', jsonb_array_length(o)::text, '1');
  rf := (o->0->>'refund')::uuid;
  perform billing.record_refund_event(o->0->>'reference', 'failed', '767990', null, 'x', now());
  perform public.billing_v2('record_refund', jsonb_build_object('refund', rf, 'error', null, 'provider_id', '767990'));
  perform pg_temp.eq('RGq a failure told before the old answer stands', (select status from billing.refunds where id = rf), 'failed');
  -- at once with a payment: the old function is given the sum and the claim; a second report gives nothing
  a := pg_temp.acct('rgp'); perform pg_temp.member(a, 'rgp', 990076720);
  inv := (billing.start_card_check(a, now())->>'invoice')::uuid;
  ref := billing.begin_attempt(inv, 'card_page', now())->>'reference';
  o := jsonb_build_object('reference', ref, 'tx', jsonb_build_object('status', 'success', 'reference', ref, 'amount', 100, 'currency', 'ZAR', 'paid_at', now(),
         'customer', jsonb_build_object('email', 'rgp@x.test'), 'authorization', jsonb_build_object('authorization_code', 'AUTH_rgp', 'reusable', true, 'card_type', 'visa', 'last4', '4081', 'exp_month', '12', 'exp_year', '2035')));
  w := public.billing_v2('apply_payment', o);
  perform pg_temp.ok('RGp at once: claimed for the old function', w->>'refund' is not null and (select status = 'sending' and tries = 1 from billing.refunds where id = (w->>'refund')::uuid), w::text);
  perform pg_temp.ok('RGp ... the new function can''t send it too', billing.claim_refund((w->>'refund')::uuid, now()) is null);
  -- the old list, unclaimed, still names the sum (SOLAR-765)
  a := pg_temp.acct('rgl'); perform pg_temp.member(a, 'rgl', 990076721); ref := pg_temp.buy_ref(a);
  perform billing.record_refund_event(ref, 'processed', '76799', 1000, null, now());
  select billing.refund_rest(pa, a, 'stale', now()) into rf from billing.payment_attempts pa where pa.reference = ref;
  perform pg_temp.ok('RGn the job list names the sum', billing.run(now())->'refunds' @> jsonb_build_array(jsonb_build_object('refund', rf, 'amount_minor', (select amount_minor from billing.refunds where id = rf))));
exception when others then perform pg_temp.ok('RG runs', false, sqlerrm);
end $$;

-- ===========================================================================
-- SOLAR-767: a given plan, start to end (billing.given_plan)
-- ===========================================================================
create function pg_temp.give(a uuid, p_action text, p_at timestamptz, p_ends timestamptz default null, p_places int default 5,
                             p_dry boolean default false) returns jsonb language sql as $$
  select billing.given_plan(a, p_action, p_ends, p_places, 'launch tester', p_dry, p_at)
$$;
create function pg_temp.others(a uuid) returns text language sql as $$
  select md5(string_agg(x, '|' order by x)) from (
    select ac::text x from billing.accounts ac where id <> a union all select g::text from billing.grants g where account <> a
    union all select s::text from billing.seats s where account <> a union all select s::text from billing.subscriptions s) y
$$;

-- GP1 given before any plant is linked: dry run writes nothing; five places; no free week used; logged, versioned
do $$
declare a uuid := pg_temp.acct('gp1'); r jsonb; v0 bigint; ev billing.account_events; o text;
begin
  v0 := (select version from billing.accounts where id = a); o := pg_temp.others(a);
  r := pg_temp.give(a, 'give', pg_temp.t(0), pg_temp.t(182), 5, true);
  perform pg_temp.eq('GP1 dry: says so', r->>'dry', 'true');
  perform pg_temp.eq('GP1 dry: nothing written', (select count(*)::text from billing.grants where account = a), '0');
  perform pg_temp.ok('GP1 dry: no version, no event', (select version = v0 from billing.accounts where id = a)
    and not exists (select 1 from billing.account_events where account = a));
  r := pg_temp.give(a, 'give', pg_temp.t(0), pg_temp.t(182));
  perform pg_temp.eq('GP1 active', r->'account'->>'state', 'active');
  perform pg_temp.eq('GP1 five places', pg_temp.st(a, pg_temp.t(1), 'places'), '5');
  perform pg_temp.ok('GP1 version up by one', (select version = v0 + 1 from billing.accounts where id = a));
  select * into ev from billing.account_events where account = a and kind = 'given_plan_give';
  perform pg_temp.ok('GP1 logged: who, why, until', ev.actor = 'support' and ev.reason = 'launch tester'
    and (ev.after->>'ends')::timestamptz = pg_temp.t(182) and ev.before->>'state' = 'none', ev::text);
  perform pg_temp.eq('GP1 no other account changed', pg_temp.others(a), o);
  perform pg_temp.link(a, 'gp1', '{990767101,990767102,990767103,990767104,990767105,990767106}', pg_temp.t(1));
  perform pg_temp.choose(a, pg_temp.pids('{990767101,990767102,990767103,990767104,990767105}'), pg_temp.t(1));
  perform pg_temp.fails('GP1 a sixth plant refused', format('select pg_temp.choose(%L, pg_temp.pids(''{990767101,990767102,990767103,990767104,990767105,990767106}''), %L)', a, pg_temp.t(1)), '5 places');
  perform pg_temp.ok('GP1 no free week started', (select trial_started_at is null from billing.accounts where id = a));
  perform pg_temp.eq('GP1 read', pg_temp.pp(a, pg_temp.t(2), pg_temp.pid(990767101), 'read_now'), 'true');
  perform pg_temp.eq('GP1 no date on the state', coalesce(pg_temp.st(a, pg_temp.t(2), 'plan_ends_at'), 'none'), 'none');
  -- the end, the days kept, the delete
  perform billing.outbox_sweep(pg_temp.t(181));
  perform pg_temp.eq('GP1 the 2-day email before the end', (select string_agg(key, ',') from pg_temp.bo where account = a), 'free_ends_soon');
  perform pg_temp.eq('GP1 ended', pg_temp.st(a, pg_temp.t(182), 'state'), 'ended');
  perform pg_temp.eq('GP1 ended: not read', pg_temp.pp(a, pg_temp.t(182), pg_temp.pid(990767101), 'read_now'), 'false');
  perform pg_temp.eq('GP1 ended: from us', billing.screen_state(a, pg_temp.t(183))->>'grant_ended', 'true');
  perform pg_temp.eqt('GP1 kept 30 days', pg_temp.pp(a, pg_temp.t(183), pg_temp.pid(990767101), 'delete_at'), pg_temp.t(212));
  perform billing.outbox_sweep(pg_temp.t(182.1));
  perform pg_temp.eq('GP1 one email at the end', (select count(*)::text from pg_temp.bo where account = a and key = 'free_ended'), '1');
  perform billing.outbox_sweep(pg_temp.t(196));
  perform pg_temp.eq('GP1 delete warning on day 14', (select count(*)::text from pg_temp.bo where account = a and key = 'history_delete_soon'), '1');
  perform billing.outbox_sweep(pg_temp.t(209));
  perform pg_temp.eq('GP1 delete warning on day 27', (select count(*)::text from pg_temp.bo where account = a and key = 'history_delete_soon'), '2');
  perform pg_temp.eq('GP1 after it ended: the launch price is still offered', billing.offer_for(a, pg_temp.t(200)), billing.offer_for(gen_random_uuid(), pg_temp.t(200)));
exception when others then perform pg_temp.ok('GP1 runs', false, sqlerrm);
end $$;

-- GP2 what it refuses
do $$
declare a uuid := pg_temp.acct('gp2'); b uuid := pg_temp.acct('gp2b'); c uuid := pg_temp.acct('gp2c'); d uuid := pg_temp.acct('gp2d'); e uuid; h uuid := pg_temp.acct('gp2h'); k uuid := pg_temp.acct('gp2k');
        n uuid := pg_temp.acct('gp2n'); inv uuid; q text;
begin
  q := 'select pg_temp.give(%L, %L, pg_temp.t(0), %s, %s)';
  perform pg_temp.fails('GP2 a past end', format(q, a, 'give', 'pg_temp.t(-1)', '5'), 'must be ahead');
  perform pg_temp.fails('GP2 an end now', format(q, a, 'give', 'pg_temp.t(0)', '5'), 'must be ahead');
  perform pg_temp.fails('GP2 no end', format(q, a, 'give', 'null', '5'), 'must be ahead');
  perform pg_temp.fails('GP2 for ever', format(q, a, 'give', '''infinity''', '5'), 'must be ahead');
  perform pg_temp.fails('GP2 too far', format(q, a, 'give', 'pg_temp.t(400)', '5'), '13 months');
  perform pg_temp.fails('GP2 no places', format(q, a, 'give', 'pg_temp.t(90)', 'null'), 'those of a plan');
  perform pg_temp.fails('GP2 3 places', format(q, a, 'give', 'pg_temp.t(90)', '3'), 'those of a plan');
  perform pg_temp.fails('GP2 -1 places', format(q, a, 'give', 'pg_temp.t(90)', '-1'), 'those of a plan');
  perform pg_temp.fails('GP2 another word', format(q, a, 'gift', 'pg_temp.t(90)', '5'), 'give, extend or end');
  perform pg_temp.fails('GP2 no account', format(q, gen_random_uuid(), 'give', 'pg_temp.t(90)', '5'), 'no such account');
  perform pg_temp.fails('GP2 nothing to extend', format(q, a, 'extend', 'pg_temp.t(90)', '5'), 'no given plan');
  perform pg_temp.fails('GP2 nothing to end', format(q, a, 'end', 'null', '5'), 'no given plan');
  perform pg_temp.give(a, 'give', pg_temp.t(-0.1), pg_temp.t(90));
  perform pg_temp.fails('GP2 given twice', format(q, a, 'give', 'pg_temp.t(90)', '5'), 'already running');
  perform pg_temp.fails('GP2 extended to an earlier date', format(q, a, 'extend', 'pg_temp.t(80)', '5'), 'until then');
  perform pg_temp.fails('GP2 ended with a date', format(q, a, 'end', 'pg_temp.t(80)', '5'), 'no date');
  perform pg_temp.member(b, 'gp2b', 990767201);
  perform pg_temp.fails('GP2 a payer', format(q, b, 'give', 'pg_temp.t(90)', '5'), 'paid plan');
  perform pg_temp.link(c, 'gp2c', '{990767202,990767203,990767204}', pg_temp.t(0));
  perform pg_temp.choose(c, pg_temp.pids('{990767202,990767203,990767204}'), pg_temp.t(0));
  perform pg_temp.fails('GP2 fewer places than plants chosen', format(q, c, 'give', 'pg_temp.t(90)', '2'), '3 plants are chosen');
  -- a card page open now: the payment is answered first
  perform billing.begin_attempt((billing.start_checkout(c, 'family', 'month', 0, pg_temp.pids('{990767202}'), pg_temp.t(0))->>'invoice')::uuid, 'card_page', pg_temp.t(0));
  perform pg_temp.fails('GP2 a payment under way', format(q, c, 'give', 'pg_temp.t(90)', '5'), 'in progress');
  -- the protected plants and logins, linked or only held
  perform pg_temp.link(d, 'gp2d', '{538820}', pg_temp.t(0));
  perform pg_temp.fails('GP2 a protected plant', format(q, d, 'give', 'pg_temp.t(90)', '5'), 'protected');
  perform pg_temp.fails('GP2 a protected plant, dry', format('select pg_temp.give(%L, ''give'', pg_temp.t(0), pg_temp.t(90), 5, true)', d), 'protected');
  insert into auth.users (id, email) values ('d0adadfe-0000-4000-8000-000000000767', 'gp2f@state.test');
  insert into billing.accounts (user_id, market) values ('d0adadfe-0000-4000-8000-000000000767', 'ZA') returning id into e;
  perform pg_temp.fails('GP2 a protected login', format(q, e, 'give', 'pg_temp.t(90)', '5'), 'protected');
  -- a protected plant gone from the login's list
  perform pg_temp.link(h, 'gp2h', '{495944,990767205}', pg_temp.t(0));
  update plants.login_plants set gone_at = pg_temp.t(0) where plant = pg_temp.pid(495944);
  perform pg_temp.fails('GP2 a protected plant gone from the list', format(q, h, 'give', 'pg_temp.t(90)', '5'), 'protected');
  -- a card page left hours ago may still pay; a bill with no try yet can't be paid after
  perform pg_temp.fails('GP2 a page left open, not answered', format('select pg_temp.give(%L, ''give'', pg_temp.t(0.5), pg_temp.t(90))', c), 'in progress');
  perform pg_temp.link(k, 'gp2k', '{990767206}', pg_temp.t(0));
  inv := (billing.start_checkout(k, 'home', 'month', 0, pg_temp.pids('{990767206}'), pg_temp.t(0))->>'invoice')::uuid;
  perform pg_temp.give(k, 'give', pg_temp.t(0), pg_temp.t(90));
  perform pg_temp.fails('GP2 the old bill takes no payment', format('select billing.begin_attempt(%L, ''card_page'', pg_temp.t(0))', inv), 'no longer due');
  perform billing.given_plan(n, 'give', pg_temp.t(90), 5, 'x', null, pg_temp.t(0));
  perform pg_temp.eq('GP2 dry left out: nothing written', (select version::text from billing.accounts where id = n), '0');
  perform pg_temp.eq('GP2 none of them has a plan from us', (select count(*)::text from billing.grants where account in (b, c, d, e, h, n)), '0');
  perform pg_temp.ok('GP2 not for a signed-in user', not has_function_privilege('authenticated', 'billing.given_plan(uuid,text,timestamptz,int,text,boolean,timestamptz,text)', 'execute')
    and not has_function_privilege('anon', 'billing.given_plan(uuid,text,timestamptz,int,text,boolean,timestamptz,text)', 'execute'));
exception when others then perform pg_temp.ok('GP2 runs', false, sqlerrm);
end $$;

-- GP3 in the free week; extended; ended by hand in it: the week goes on
do $$
declare a uuid := pg_temp.acct('gp3'); r jsonb;
begin
  perform pg_temp.link(a, 'gp3', '{990767301,990767302,990767303}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990767301,990767302,990767303}'), pg_temp.t(0));
  perform pg_temp.give(a, 'give', pg_temp.t(2), pg_temp.t(180));
  perform pg_temp.eq('GP3 not the free week any more', pg_temp.st(a, pg_temp.t(2), 'state'), 'active');
  perform pg_temp.eq('GP3 the same plants are read', pg_temp.st(a, pg_temp.t(2), 'chosen'), '3');
  perform billing.outbox_sweep(pg_temp.t(5.5)); perform billing.outbox_sweep(pg_temp.t(7.5));
  perform pg_temp.eq('GP3 no free-week emails', (select count(*)::text from pg_temp.bo where account = a), '0');
  perform pg_temp.eq('GP3 the week ends unseen', pg_temp.pp(a, pg_temp.t(8), pg_temp.pid(990767301), 'read_now'), 'true');
  perform pg_temp.give(a, 'extend', pg_temp.t(100), pg_temp.t(360));
  perform pg_temp.eq('GP3 extended: runs past its first end', pg_temp.st(a, pg_temp.t(200), 'state'), 'active');
  perform pg_temp.eq('GP3 extended: still one, five places', pg_temp.st(a, pg_temp.t(200), 'places'), '5');
  perform pg_temp.ok('GP3 extend logged with the old end', exists (select 1 from billing.account_events where account = a
    and kind = 'given_plan_extend' and (before->>'ends')::timestamptz = pg_temp.t(180)));
  r := pg_temp.give(a, 'end', pg_temp.t(210));
  perform pg_temp.eq('GP3 ended by hand', r->'account'->>'state', 'ended');
  perform pg_temp.eqt('GP3 ended by hand: that moment', pg_temp.st(a, pg_temp.t(211), 'access_ended_at'), pg_temp.t(210));
  perform pg_temp.fails('GP3 ended twice', format('select pg_temp.give(%L, ''end'', pg_temp.t(211))', a), 'no given plan');
exception when others then perform pg_temp.ok('GP3 runs', false, sqlerrm);
end $$;
do $$
declare a uuid := pg_temp.acct('gp3b'); r jsonb;
begin
  perform pg_temp.link(a, 'gp3b', '{990767311}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990767311}'), pg_temp.t(0));
  perform pg_temp.give(a, 'give', pg_temp.t(2), pg_temp.t(180));
  r := pg_temp.give(a, 'end', pg_temp.t(3));
  perform pg_temp.eq('GP3 ended inside the week: back on it', r->'account'->>'state', 'trialing');
exception when others then perform pg_temp.ok('GP3b runs', false, sqlerrm);
end $$;

-- GP4 given after the free week ended, and after the history was deleted: read again, the days missed asked for
do $$
declare a uuid := pg_temp.acct('gp4'); b uuid := pg_temp.acct('gp4b');
begin
  perform pg_temp.link(a, 'gp4', '{990767401}', pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids('{990767401}'), pg_temp.t(0));
  perform pg_temp.eq('GP4 the week ended', pg_temp.st(a, pg_temp.t(9), 'state'), 'ended');
  perform pg_temp.give(a, 'give', pg_temp.t(9), pg_temp.t(190));
  perform pg_temp.eq('GP4 read again', pg_temp.pp(a, pg_temp.t(9), pg_temp.pid(990767401), 'read_now'), 'true');
  perform pg_temp.eq('GP4 no delete date', pg_temp.pp(a, pg_temp.t(9), pg_temp.pid(990767401), 'delete_at'), null);
  perform pg_temp.ok('GP4 the days missed are asked for', exists (select 1 from billing.account_events
    where account = a and kind = 'history_fetch' and at = pg_temp.t(9)));
  perform pg_temp.link(b, 'gp4b', '{990767402}', pg_temp.t(0));
  perform pg_temp.choose(b, pg_temp.pids('{990767402}'), pg_temp.t(0));
  update billing.plant_facts set history_purged_at = pg_temp.t(37) where plant = pg_temp.pid(990767402);
  perform pg_temp.give(b, 'give', pg_temp.t(40), pg_temp.t(220));
  perform pg_temp.ok('GP4 a deleted plant gathers history again', pg_temp.purged(pg_temp.pid(990767402)) is null);
exception when others then perform pg_temp.ok('GP4 runs', false, sqlerrm);
end $$;

-- GP5 a paid plan and a longer free one (both by hand: the command refuses a payer). Places add up until it ends; over
-- the paid places then: nothing read until the owner picks. Cancelling: the history goes 30 days after the free plan's end.
do $$
declare a uuid := pg_temp.acct('gp5'); b uuid := pg_temp.acct('gp5b'); c uuid := pg_temp.acct('gp5c'); pe timestamptz;
begin
  perform pg_temp.link(a, 'gp5', '{990767501,990767502,990767503}', pg_temp.t(0));
  perform pg_temp.eq('GP5 paid', pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990767501,990767502}'), pg_temp.t(10))->>'action', 'applied');
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (a, 5, 'by hand', pg_temp.t(10), pg_temp.t(180));
  perform pg_temp.choose(a, pg_temp.pids('{990767501,990767502,990767503}'), pg_temp.t(10));
  pe := (pg_temp.sub(a)).period_end;
  perform pg_temp.eq('GP5 2 + 5 places', pg_temp.st(a, pg_temp.t(10), 'places'), '7');
  perform billing.cancel(a, pg_temp.t(11));
  perform pg_temp.eqt('GP5 cancelled: history goes 30 days after the given plan''s end', billing.screen_state(a, pg_temp.t(11))->>'if_cancelled_delete_at', pg_temp.t(210));
  perform pg_temp.eq('GP5 cancelled, past the paid month: still active', pg_temp.st(a, pe + interval '1 day', 'state'), 'active');
  perform billing.undo_cancel(a, pg_temp.t(12));
  -- another account's cancelled plan with a given plan that goes on: its end plus 30 days
  perform billing.cancel(a, pg_temp.t(12));
  perform pg_temp.fails('GP5 a payer over the places left: not ended', format('select pg_temp.give(%L, ''end'', pg_temp.t(13))', a), '3 plants');
  perform pg_temp.eqt('GP5 kept by others until the given plan''s end', billing.kept_by_others_until(gen_random_uuid(), pg_temp.pid(990767501), pg_temp.t(12))::text, pg_temp.t(210));
  perform pg_temp.eqt('GP5 cancelled: the free plan goes on until', billing.screen_state(a, pg_temp.t(12))->'free_after'->>'until', pg_temp.t(180));
  perform billing.undo_cancel(a, pg_temp.t(12));
  -- renewed monthly until then: move the paid period over the end
  update billing.subscriptions set period_start = pg_temp.t(170), period_end = pg_temp.t(200) where account = a;
  perform pg_temp.eqt('GP5 the given plan ends first: the paid end counts', billing.screen_state(a, pg_temp.t(175))->>'if_cancelled_delete_at', pg_temp.t(230));
  perform pg_temp.eq('GP5 the given plan ended: 3 plants on 2 places', pg_temp.st(a, pg_temp.t(181), 'must_choose'), 'true');
  perform pg_temp.eq('GP5 ... nothing read until the owner picks', pg_temp.pp(a, pg_temp.t(181), pg_temp.pid(990767501), 'read_now'), 'false');
  -- no end at all (a plan from us from before): no date
  pe := pg_temp.member(b, 'gp5b', 990767511);
  insert into billing.grants (account, places, reason, starts_at) values (b, 2, 'comped', pg_temp.t(0));
  perform pg_temp.eq('GP5 no end date: no delete date', billing.screen_state(b, pg_temp.t(1))->>'if_cancelled_delete_at', null);
  pe := pg_temp.member(c, 'gp5c', 990767521);
  perform pg_temp.eqt('GP5 no given plan: as before', billing.screen_state(c, pg_temp.t(1))->>'if_cancelled_delete_at', pe + interval '30 days');
exception when others then perform pg_temp.ok('GP5 runs', false, sqlerrm);
end $$;

-- GP5b Billing's places by where they come from (SOLAR-949): given now, the paid plan's own, and the
-- given places still running at the paid plan's end, from the server (the app subtracts nothing)
do $$
declare a uuid := pg_temp.acct('gp5d'); b uuid := pg_temp.acct('gp5e'); c uuid := pg_temp.acct('gp5f'); pe timestamptz; s jsonb;
begin
  -- no grant: the plan's places only, nothing after a cancel
  perform pg_temp.link(a, 'gp5d', '{990767531}', pg_temp.t(0));
  perform pg_temp.eq('GP5b no grant: paid', pg_temp.buy(a, 'home', 'month', pg_temp.pids('{990767531}'), pg_temp.t(10))->>'action', 'applied');
  s := billing.screen_state(a, pg_temp.t(10));
  perform pg_temp.eq('GP5b no grant: 2 plan, 0 given', concat_ws('/', s->>'plan_places', s->>'given_places'), '2/0');
  perform billing.cancel(a, pg_temp.t(11));
  perform pg_temp.eq('GP5b no grant: nothing goes on', billing.screen_state(a, pg_temp.t(11))->>'free_after', null);
  -- a grant that ends before the paid end: counted now, nothing after it
  perform pg_temp.link(b, 'gp5e', '{990767541}', pg_temp.t(0));
  perform pg_temp.buy(b, 'home', 'month', pg_temp.pids('{990767541}'), pg_temp.t(10));
  pe := (pg_temp.sub(b)).period_end;
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (b, 3, 'by hand', pg_temp.t(10), pe);   -- ends on the paid end: not after it
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (b, 4, 'by hand', pg_temp.t(10), pg_temp.t(180));
  s := billing.screen_state(b, pg_temp.t(11));
  perform pg_temp.eq('GP5b two grants: 2 plan, 7 given', concat_ws('/', s->>'plan_places', s->>'given_places'), '2/7');
  perform billing.cancel(b, pg_temp.t(11));
  perform pg_temp.eq('GP5b the one past the paid end goes on: 4', billing.screen_state(b, pg_temp.t(11))->'free_after'->>'places', '4');
  -- a grant that starts on the paid end: none given now, its places after a cancel
  perform pg_temp.link(c, 'gp5f', '{990767551}', pg_temp.t(0));
  perform pg_temp.buy(c, 'home', 'month', pg_temp.pids('{990767551}'), pg_temp.t(10));
  pe := (pg_temp.sub(c)).period_end;
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (c, 5, 'by hand', pe, pg_temp.t(180));
  s := billing.screen_state(c, pg_temp.t(11));
  perform pg_temp.eq('GP5b a grant from the paid end: 0 given now', s->>'given_places', '0');
  perform billing.cancel(c, pg_temp.t(11));
  perform pg_temp.eq('GP5b ... 5 go on after a cancel', billing.screen_state(c, pg_temp.t(11))->'free_after'->>'places', '5');
  -- the paid end passed before the job ran: the plan's share is none, the counts still add up
  s := billing.screen_state(c, pe + interval '1 hour');
  perform pg_temp.eq('GP5b past the paid end: no plan share', s->>'plan_places', null);
  perform pg_temp.eq('GP5b ... and nothing said to go on after it', s->>'free_after', null);
  -- two grants after the paid end, one ending first: the count holds until that one ends
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (b, 2, 'by hand', pg_temp.t(10), pg_temp.t(120));
  s := billing.screen_state(b, pg_temp.t(11));
  perform pg_temp.eq('GP5b two go on: 6 places', s->'free_after'->>'places', '6');
  perform pg_temp.eqt('GP5b ... until the first ends', s->'free_after'->>'until', pg_temp.t(120));
  perform pg_temp.eq('GP5b plan share + given = places', ((s->>'plan_places')::int + (s->>'given_places')::int)::text, s->>'places');
exception when others then perform pg_temp.ok('GP5b runs', false, sqlerrm);
end $$;

-- GP6 the owner may delete the account while it runs; ended by us first, too
do $$
declare a uuid := pg_temp.acct('gp6'); r jsonb;
begin
  perform pg_temp.give(a, 'give', pg_temp.t(0), pg_temp.t(180));
  perform pg_temp.eq('GP6 the app offers it', pg_temp.st(a, pg_temp.t(1), 'may_delete'), 'true');
  perform pg_temp.give(a, 'end', pg_temp.t(2));
  r := billing.delete_account(a, pg_temp.t(3));
  perform pg_temp.eq('GP6 ended: deleted', r->>'deleted', 'true');
  perform pg_temp.eq('GP6 the log outlives it', (select count(*)::text from billing.account_events where account = a and kind like 'given_plan%'), '2');
exception when others then perform pg_temp.ok('GP6 runs', false, sqlerrm);
end $$;

-- ===========================================================================
-- SOLAR-767: a plan picked on the free plan, booked for its end (billing.book_plan)
-- ===========================================================================
-- a free plan to p_ends, its plants, and a saved card when p_card
create function pg_temp.freed(p_name text, p_ids text, p_ends timestamptz, p_card boolean default true) returns uuid language plpgsql as $$
declare a uuid := pg_temp.acct(p_name); inv uuid; ref text;
begin
  perform billing.given_plan(a, 'give', p_ends, 5, 'launch tester', false, pg_temp.t(0));
  perform pg_temp.link(a, p_name, p_ids::bigint[], pg_temp.t(0));
  perform pg_temp.choose(a, pg_temp.pids(p_ids), pg_temp.t(0));
  if p_card then
    perform billing.save_method(a, pg_temp.tx_ok('x', 'AUTH_' || p_name), pg_temp.t(0));
  end if;
  return a;
end $$;
create function pg_temp.book(a uuid, p_plan text, p_iv text, p_ids text, p_at timestamptz, p_due int default null) returns jsonb language sql as $$
  select billing.start_checkout(a, p_plan, p_iv, 0, pg_temp.pids(p_ids), p_at, p_due => p_due)
$$;

-- GB1 booked with a saved card: nothing charged until the free plan's last day; then the plan, its plants, its period
do $$
declare a uuid; r jsonb; s billing.subscriptions; ref text; pe timestamptz := pg_temp.t(180);
begin
  a := pg_temp.freed('gb1', '{990768101,990768102,990768103}', pe);
  r := billing.quote(a, 'home', 'month', pg_temp.t(10));
  perform pg_temp.eq('GB1 quote: booked, nothing due', (r->>'kind') || ' ' || (r->>'due_minor'), 'booked 0');
  perform pg_temp.eqt('GB1 quote: from the free plan''s end', r->>'next_at', pe);
  perform pg_temp.fails('GB1 another sum than shown', format('select pg_temp.book(%L, ''home'', ''month'', ''{990768101,990768102}'', pg_temp.t(10), 1)', a), 'price changed');
  perform pg_temp.fails('GB1 more plants than it has', format('select pg_temp.book(%L, ''home'', ''month'', ''{990768101,990768102,990768103}'', pg_temp.t(10))', a), '2 places');
  perform pg_temp.fails('GB1 a plant not chosen', format('select pg_temp.book(%L, ''home'', ''month'', ''{990768109}'', pg_temp.t(10))', a), 'not chosen');
  r := pg_temp.book(a, 'home', 'month', '{990768101,990768102}', pg_temp.t(10), (r->>'next_amount_minor')::int);
  perform pg_temp.eq('GB1 booked', r->>'status', 'booked');
  r := billing.screen_state(a, pg_temp.t(11));
  perform pg_temp.eq('GB1 still the free plan', coalesce(r->>'plan', 'free') || ' ' || (r->>'places') || ' ' || (r->>'state'), 'free 5 active');
  perform pg_temp.eqt('GB1 free until', r->>'free_until', pe);
  perform pg_temp.eqt('GB1 the plan shown from then', r->'booked'->>'from', pe);
  perform pg_temp.eq('GB1 no next charge, no cancel date now', coalesce(r->>'next_charge_at', '-') || coalesce(r->>'if_cancelled_delete_at', '-'), '--');
  perform pg_temp.eq('GB1 every plant still read', pg_temp.pp(a, pg_temp.t(100), pg_temp.pid(990768103), 'read_now'), 'true');
  perform pg_temp.ok('GB1 the job charges nothing before', pg_temp.job(a, pe - interval '1 second') is null and not exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a));
  perform pg_temp.fails('GB1 paying now is not offered: still one plan booked', format('select billing.pay_now(%L, pg_temp.t(20))', a), 'nothing to pay');
  perform pg_temp.eq('GB1 one row', (select count(*)::text from billing.subscriptions where account = a), '1');
  perform billing.outbox_sweep(pe - interval '13 days'); perform billing.outbox_sweep(pe - interval '1 day');
  perform pg_temp.eq('GB1 booked: no reminders', (select count(*)::text from pg_temp.bo where account = a and key like 'free%'), '0');
  perform pg_temp.eq('GB1 at the end, before the job: no plant stops', pg_temp.pp(a, pe, pg_temp.pid(990768103), 'read_now') || pg_temp.st(a, pe, 'must_choose'), 'truefalse');
  ref := pg_temp.job(a, pe + interval '2 minutes', 'ok');
  s := pg_temp.sub(a);
  perform pg_temp.ok('GB1 charged then, a month from then', ref is not null and s.plan = 'home' and s.period_start = pe
    and s.period_end = billing.add_period(pe, 'month', extract(day from pe at time zone 'Africa/Johannesburg')::int, 'Africa/Johannesburg'), s::text);
  perform pg_temp.eq('GB1 charged once', (select count(*)::text from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a), '1');
  perform pg_temp.ok('GB1 charged the sum shown', (select pa.amount_minor = s.amount_minor from billing.payment_attempts pa where reference = ref));
  perform pg_temp.eq('GB1 two places, the third plant dropped', pg_temp.st(a, pe + interval '3 minutes', 'places') || pg_temp.st(a, pe + interval '3 minutes', 'chosen'), '22');
  perform billing.outbox_sweep(pe + interval '1 hour');
  perform pg_temp.eq('GB1 no free-plan email after', (select count(*)::text from pg_temp.bo where account = a and key like 'free%'), '0');
exception when others then perform pg_temp.ok('GB1 runs', false, sqlerrm);
end $$;

-- GB2 the charge fails: the past-due path, plants still read, unpaid day 15 ends it
do $$
declare a uuid; pe timestamptz := pg_temp.t(180); ref text;
begin
  a := pg_temp.freed('gb2', '{990768201,990768202,990768203}', pe);
  perform pg_temp.book(a, 'home', 'year', '{990768201,990768202}', pg_temp.t(10));
  ref := pg_temp.job(a, pe, 'fail');
  perform pg_temp.eq('GB2 past due', pg_temp.st(a, pe + interval '1 hour', 'state'), 'past_due');
  perform pg_temp.eq('GB2 every plant still read', pg_temp.pp(a, pe + interval '1 hour', pg_temp.pid(990768203), 'read_now'), 'true');
  perform pg_temp.eq('GB2 the sum to pay is the year''s', pg_temp.st(a, pe + interval '1 hour', 'amount_due_minor'), (pg_temp.sub(a)).amount_minor::text);
  perform pg_temp.eqt('GB2 pay-by day 15', pg_temp.st(a, pe + interval '1 hour', 'plan_ends_at'), pg_temp.cut(pe));
  ref := pg_temp.job(a, pe + interval '3 days', 'ok');
  perform pg_temp.ok('GB2 paid on a retry: the year runs from the free plan''s end', (pg_temp.sub(a)).status = 'active' and (pg_temp.sub(a)).period_start = pe and (pg_temp.sub(a)).interval = 'year');
  a := pg_temp.freed('gb2b', '{990768211}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768211}', pg_temp.t(10));
  perform pg_temp.job(a, pe, 'fail');
  perform billing.run(pg_temp.cut(pe) + interval '1 minute');
  perform pg_temp.eq('GB2 unpaid: ended', pg_temp.st(a, pg_temp.cut(pe) + interval '1 hour', 'state'), 'ended');
  a := pg_temp.freed('gb2c', '{990768221}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768221}', pg_temp.t(10));
  update billing.payment_methods set active = false, disabled_reason = 'hard_decline' where account = a;
  perform pg_temp.job(a, pe);
  perform pg_temp.eq('GB2 the card gone: past due, payment due', pg_temp.st(a, pe + interval '1 hour', 'state') || ' ' || (billing.screen_state(a, pe + interval '1 hour')->>'past_due_reason'), 'past_due no_card');
exception when others then perform pg_temp.ok('GB2 runs', false, sqlerrm);
end $$;

-- GB3 no card: a card check first, refunded; it books what was chosen. Chosen again: only the last one
do $$
declare a uuid; r jsonb; r2 jsonb; ref text; ref2 text; out jsonb; pe timestamptz := pg_temp.t(180);
begin
  a := pg_temp.freed('gb3', '{990768301}', pe, false);
  r := pg_temp.book(a, 'home', 'month', '{990768301}', pg_temp.t(5));
  perform pg_temp.eq('GB3 a card check', r->>'kind', 'card_check');
  perform pg_temp.ok('GB3 its sum is the smallest charge', (r->>'amount_minor')::int = (select min_charge_minor from billing.markets where code = 'ZA'));
  perform pg_temp.ok('GB3 not booked yet', pg_temp.st(a, pg_temp.t(5), 'booked') is null);
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(5))->>'reference';
  r2 := pg_temp.book(a, 'family', 'year', '{990768301}', pg_temp.t(5.01));
  ref2 := billing.begin_attempt((r2->>'invoice')::uuid, 'card_page', pg_temp.t(5.01))->>'reference';
  out := pg_temp.answer(ref2, 'ok', pg_temp.t(5.02), 'AUTH_gb3');
  perform pg_temp.ok('GB3 paid: refund due', out->>'action' = 'applied' and out->>'refund' is not null, out::text);
  perform pg_temp.eq('GB3 the last choice is booked', (pg_temp.sub(a)).plan || ' ' || (pg_temp.sub(a)).interval, 'family year');
  out := pg_temp.answer(ref, 'ok', pg_temp.t(5.03), 'AUTH_gb3x');
  perform pg_temp.eq('GB3 the first page, paid late: money back, nothing changed', (out->>'action') || ' ' || (pg_temp.sub(a)).plan, 'refund family');
  -- its price or the account moved while the page was open: the card is saved, nothing booked
  a := pg_temp.freed('gb3b', '{990768311}', pe, false);
  r := pg_temp.book(a, 'home', 'month', '{990768311}', pg_temp.t(5));
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pg_temp.t(5))->>'reference';
  update billing.prices set active_until = pg_temp.t(5.001) where plan = 'home' and interval = 'month' and offer is not distinct from (select offer from billing.invoices where id = (r->>'invoice')::uuid) and active_until is null;
  perform pg_temp.answer(ref, 'ok', pg_temp.t(5.02), 'AUTH_gb3b');
  perform pg_temp.ok('GB3 the price went: not booked, card saved, money back', (pg_temp.sub(a)).id is null and (billing.active_method(a)).id is not null
    and exists (select 1 from billing.refunds where account = a) and exists (select 1 from billing.account_events where account = a and kind = 'booking_failed'));
  update billing.prices set active_until = null where active_until = pg_temp.t(5.001);
  -- the free plan ended while the page was open
  a := pg_temp.freed('gb3c', '{990768321}', pe, false);
  r := pg_temp.book(a, 'home', 'month', '{990768321}', pe - interval '5 minutes');
  ref := billing.begin_attempt((r->>'invoice')::uuid, 'card_page', pe - interval '5 minutes')->>'reference';
  perform pg_temp.answer(ref, 'ok', pe + interval '1 minute', 'AUTH_gb3c');
  perform pg_temp.ok('GB3 paid after the end: not booked', (pg_temp.sub(a)).id is null and pg_temp.st(a, pe + interval '2 minutes', 'state') = 'ended');
exception when others then perform pg_temp.ok('GB3 runs', false, sqlerrm);
end $$;

-- GB4 changed, cancelled, extended, ended, over its places, deleted
do $$
declare a uuid; b uuid; pe timestamptz := pg_temp.t(180); r jsonb; got int;
begin
  a := pg_temp.freed('gb4', '{990768401,990768402,990768403}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768401}', pg_temp.t(10));
  perform pg_temp.eq('GB4 the launch price is still theirs', billing.offer_for(a, pg_temp.t(11)), (pg_temp.sub(a)).offer);
  perform pg_temp.book(a, 'family', 'year', '{990768401,990768402,990768403}', pg_temp.t(12));
  perform pg_temp.eq('GB4 picked again: the last one', (select string_agg(plan || interval, ',') from billing.subscriptions where account = a), 'familyyear');
  perform pg_temp.eq('GB4 ... and no plant goes', (select count(*)::text from billing.seats where account = a and closed_at is null and drop_at_period_end), '0');
  perform pg_temp.book(a, 'home', 'month', '{990768401,990768402}', pg_temp.t(13));
  perform pg_temp.fails('GB4 another plant than the booked plan has', format('select pg_temp.choose(%L, pg_temp.pids(''{990768401,990768402,990768404}''), pg_temp.t(14))', a), '');
  perform pg_temp.eqt('GB4 another account: the dropped plant goes at the end', billing.kept_by_others_until(gen_random_uuid(), pg_temp.pid(990768403), pg_temp.t(14))::text, pe);
  perform pg_temp.eq('GB4 ... the kept ones stay', billing.kept_by_others_until(gen_random_uuid(), pg_temp.pid(990768401), pg_temp.t(14))::text, 'infinity');
  perform pg_temp.give(a, 'extend', pg_temp.t(20), pe + interval '100 days');
  perform pg_temp.ok('GB4 extended: it starts at the new end', (pg_temp.sub(a)).started_at = pe + interval '100 days' and (pg_temp.sub(a)).period_end = pe + interval '100 days'
    and pg_temp.job(a, pe + interval '1 day') is null);
  perform pg_temp.fails('GB4 not ended by us while booked', format('select pg_temp.give(%L, ''end'', pg_temp.t(21))', a), 'booked');
  r := billing.cancel(a, pg_temp.t(22));
  perform pg_temp.ok('GB4 cancelled: gone, no charge, every plant stays', (pg_temp.sub(a)).id is null and r->'booked' = 'null'
    and not exists (select 1 from billing.seats where account = a and drop_at_period_end));
  perform pg_temp.ok('GB4 cancelled: no email says a plan ends', not exists (select 1 from pg_temp.bo where account = a and key = 'change_booked'));
  perform pg_temp.eq('GB4 cancelled: the launch price is still theirs', billing.offer_for(a, pg_temp.t(23)), billing.offer_for(gen_random_uuid(), pg_temp.t(23)));
  perform pg_temp.fails('GB4 nothing left to cancel', format('select billing.cancel(%L, pg_temp.t(23))', a), 'no running plan');
  -- deleting the account on a free plan, with a plan booked
  b := pg_temp.freed('gb4b', '{990768411}', pe);
  perform pg_temp.book(b, 'home', 'month', '{990768411}', pg_temp.t(10));
  perform pg_temp.eq('GB4 may delete', pg_temp.st(b, pg_temp.t(11), 'may_delete'), 'true');
  r := billing.delete_account(b, pg_temp.t(11));
  perform pg_temp.eq('GB4 deleted', r->>'deleted', 'true');
  -- a paid plan is still cancelled first
  b := pg_temp.acct('gb4c'); perform pg_temp.member(b, 'gb4c', 990768421);
  perform pg_temp.fails('GB4 a paid plan: not deleted', format('select billing.delete_account(%L, pg_temp.t(1))', b), 'cancel it first');
  -- a free plan with no end (from before): paid at once, as before
  b := pg_temp.acct('gb4d'); insert into billing.grants (account, places, reason, starts_at) values (b, 2, 'comped', pg_temp.t(0));
  perform pg_temp.eq('GB4 no end: a purchase', billing.quote(b, 'home', 'month', pg_temp.t(1))->>'kind', 'purchase');
exception when others then perform pg_temp.ok('GB4 runs', false, sqlerrm);
end $$;

-- GB5 month ends and time zones: the first day is the free plan's last, at the market's clock
do $$
declare a uuid; pe timestamptz; y int := pg_temp.y() + 1;
begin
  pe := make_timestamptz(y, 8, 31, 23, 30, 0, '+00');             -- 1 Sep 01:30 in Johannesburg
  a := pg_temp.freed('gb5', '{990768501}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768501}', pg_temp.t(10));
  perform pg_temp.eq('GB5 billing day by the market''s clock', (pg_temp.sub(a)).billing_day::text, '1');
  pe := make_timestamptz(y, 8, 31, 12, 0, 0, '+02');
  a := pg_temp.freed('gb5b', '{990768502}', pe);
  update billing.accounts set time_zone = 'Pacific/Auckland' where id = a;
  perform pg_temp.book(a, 'home', 'month', '{990768502}', pg_temp.t(10));
  perform pg_temp.job(a, pe, 'ok');
  perform pg_temp.eq('GB5 31 Aug, then 30 Sep', ((pg_temp.sub(a)).period_end at time zone 'Africa/Johannesburg')::date::text, y || '-09-30');
  perform pg_temp.job(a, (pg_temp.sub(a)).period_end, 'ok');
  perform pg_temp.eq('GB5 ... then 31 Oct', ((pg_temp.sub(a)).period_end at time zone 'Africa/Johannesburg')::date::text, y || '-10-31');
  perform pg_temp.eq('GB5 6 months from 31 Aug is 28 Feb', ((make_timestamptz(2026, 8, 31, 10, 0, 0, '+02') + interval '6 months') at time zone 'Africa/Johannesburg')::date::text, '2027-02-28');
exception when others then perform pg_temp.ok('GB5 runs', false, sqlerrm);
end $$;

-- GB6 the emails: 14 and 2 days before and at the end, once each; extended: the rest wait for the new end;
-- booked after one was queued: not sent; given with 10 days left: only what still fits
do $$
declare a uuid; b uuid; c uuid; pe timestamptz := pg_temp.t(60); n text;
begin
  a := pg_temp.freed('gb6', '{990768601}', pe);
  perform billing.outbox_sweep(pe - interval '14 days' - interval '1 second');
  perform pg_temp.eq('GB6 not yet', (select count(*)::text from pg_temp.bo where account = a), '0');
  perform billing.outbox_sweep(pe - interval '14 days'); perform billing.outbox_sweep(pe - interval '13 days');
  perform pg_temp.eq('GB6 one at 14 days', (select count(*)::text from pg_temp.bo where account = a and key = 'free_ends_soon'), '1');
  perform pg_temp.eq('GB6 it goes', pg_temp.guard(a, 'free_ends_soon', pe - interval '14 days'), 'send');
  perform billing.outbox_sweep(pe - interval '2 days'); perform billing.outbox_sweep(pe - interval '1 minute');
  perform pg_temp.eq('GB6 and one at 2', (select count(*)::text from pg_temp.bo where account = a and key = 'free_ends_soon'), '2');
  perform billing.outbox_sweep(pe); perform billing.outbox_sweep(pe + interval '1 hour');
  perform pg_temp.eq('GB6 and one at the end', (select count(*)::text from pg_temp.bo where account = a and key = 'free_ended'), '1');
  perform pg_temp.eq('GB6 it goes too', pg_temp.guard(a, 'free_ended', pe + interval '1 hour'), 'send');
  perform pg_temp.eq('GB6 the Live notice: 14, 2, none booked', (billing.screen_state(a, pe - interval '13 days')->>'free_ends_soon') || (billing.screen_state(a, pe - interval '1 day')->>'free_ends_soon')
    || coalesce(billing.screen_state(a, pe - interval '15 days')->>'free_ends_soon', '-'), '142-');
  b := pg_temp.freed('gb6b', '{990768602}', pe);
  perform billing.outbox_sweep(pe - interval '14 days');
  perform pg_temp.give(b, 'extend', pe - interval '13 days', pe + interval '180 days');
  perform pg_temp.ok('GB6 extended: the queued one is not sent', pg_temp.guard(b, 'free_ends_soon', pe - interval '13 days') <> 'send');
  perform billing.outbox_sweep(pe - interval '2 days'); perform billing.outbox_sweep(pe + interval '1 hour');
  perform pg_temp.eq('GB6 extended: no more at the old end', (select count(*)::text from pg_temp.bo where account = b and key like 'free%'), '1');
  perform billing.outbox_sweep(pe + interval '166 days');
  perform pg_temp.eq('GB6 ... and again before the new one', (select count(*)::text from pg_temp.bo where account = b and key = 'free_ends_soon'), '2');
  perform billing.save_method(b, pg_temp.tx_ok('x', 'AUTH_gb6b'), pe + interval '166 days');
  perform pg_temp.book(b, 'home', 'month', '{990768602}', pe + interval '166 days');
  perform pg_temp.ok('GB6 booked: the queued one is not sent', (select bool_and(billing.outbox_guard(pg_temp.mail(o.id), pe + interval '167 days') is not null) from pg_temp.bo o where o.account = b and o.key = 'free_ends_soon'));
  c := pg_temp.acct('gb6c');
  perform billing.given_plan(c, 'give', pe, 5, 'launch tester', false, pe - interval '10 days');
  perform billing.outbox_sweep(pe - interval '10 days'); perform billing.outbox_sweep(pe - interval '2 days');
  perform pg_temp.eq('GB6 given with 10 days left: the 2-day one only', (select count(*)::text from pg_temp.bo where account = c and key like 'free%'), '1');
exception when others then perform pg_temp.ok('GB6 runs', false, sqlerrm);
end $$;

-- GB7 (Sol) money owed is not charged before the free plan ends; a booking gone from under the job; a booking shown
-- and confirmed after the end is shown again, never charged; the end is a midnight of the owner's clock
do $$
declare a uuid; b uuid; pe timestamptz := pg_temp.t(180); id uuid; r jsonb;
begin
  a := pg_temp.freed('gb7', '{990768701}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768701}', pg_temp.t(10));
  insert into billing.invoices (account, kind, plan, interval, amount_minor, currency, period_key, created_at)
  values (a, 'owed', 'home', 'month', 4900, 'ZAR', 'owed:gb7', pg_temp.t(11));
  perform pg_temp.ok('GB7 money owed: nothing charged on the free plan', pg_temp.job(a, pg_temp.t(12)) is null
    and not exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a));
  id := (pg_temp.sub(a)).id;
  perform pg_temp.ok('GB7 the job asked for one not started: nothing', billing.run_one(id, pg_temp.t(12)) is null);
  perform billing.cancel(a, pg_temp.t(13));
  perform pg_temp.ok('GB7 the job asked for one cancelled meanwhile: nothing, no error', billing.run_one(id, pg_temp.t(13)) is null);
  b := pg_temp.freed('gb7b', '{990768702}', pe);
  perform pg_temp.fails('GB7 confirmed after the end: shown again', format('select billing.start_checkout(%L, ''home'', ''month'', 0, pg_temp.pids(''{990768702}''), %L, p_due => 4900, p_book => true)', b, pe + interval '1 minute'), 'price changed');
  perform pg_temp.eqt('GB7 6 months end at the next midnight', billing.given_end(b, 6, '2026-12-02 21:30+00')::text, '2027-06-03 00:00+02');
  perform pg_temp.eqt('GB7 from a midnight: no day added', billing.given_end(b, 6, '2027-06-03 00:00+02')::text, '2027-12-03 00:00+02');
  perform pg_temp.eqt('GB7 31 Aug: the end of February', billing.given_end(b, 6, '2026-08-31 10:00+02')::text, '2027-03-01 00:00+02');
  update billing.accounts set time_zone = 'Pacific/Auckland' where accounts.id = b;
  perform pg_temp.eqt('GB7 the owner''s own clock', billing.given_end(b, 6, '2026-12-02 21:30+00')::text, '2027-06-04 00:00+12');
exception when others then perform pg_temp.ok('GB7 runs', false, sqlerrm);
end $$;

-- GB8 (Neon) a drop booked on a plan that ended unpaid is not the next plan's; cancelled on its day before anything was
-- tried: gone, no plan ended, the launch price still theirs; picked again after the offer closed: its price kept
do $$
declare a uuid; b uuid; c uuid; pe timestamptz := pg_temp.t(180); x timestamptz; am int; r jsonb;
begin
  a := pg_temp.freed('gb8', '{990768801,990768802,990768803}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768801,990768802}', pg_temp.t(10));
  perform pg_temp.job(a, pe, 'fail');
  perform billing.run(pg_temp.cut(pe) + interval '1 minute');
  x := pg_temp.cut(pe) + interval '1 day';
  perform pg_temp.buy(a, 'family', 'month', pg_temp.pids('{990768801,990768802,990768803}'), x, 'AUTH_gb8n');
  perform pg_temp.job(a, (pg_temp.sub(a)).period_end, 'ok');
  perform pg_temp.eq('GB8 no plant dropped on the later plan', (select count(*)::text from billing.seats where account = a and closed_at is null), '3');
  update billing.offers set max_members = null, valid_until = null where code = 'launch';   -- earlier checks fill it
  b := pg_temp.freed('gb8b', '{990768811}', pe);
  perform pg_temp.book(b, 'home', 'month', '{990768811}', pg_temp.t(10));
  r := billing.cancel(b, pe + interval '5 minutes');
  perform pg_temp.eq('GB8 cancelled on its day, nothing tried: the free plan ended', r->>'state', 'ended');
  perform pg_temp.ok('GB8 ... no plan, the launch price still theirs', (pg_temp.sub(b)).id is null and billing.offer_for(b, pe + interval '1 hour') = 'launch');
  update billing.offers set max_members = null, valid_until = null where code = 'launch';   -- earlier checks fill it
  c := pg_temp.freed('gb8c', '{990768821}', pe);
  perform pg_temp.book(c, 'home', 'month', '{990768821}', pg_temp.t(10));
  perform pg_temp.eq('GB8 booked at the launch price', (pg_temp.sub(c)).offer, 'launch');
  update billing.offers set valid_until = pg_temp.t(11) where code = 'launch';
  perform pg_temp.eq('GB8 the offer closed: the shown price is still the launch one', billing.quote(c, 'family', 'year', pg_temp.t(12))->>'offer', 'launch');
  perform pg_temp.book(c, 'family', 'year', '{990768821}', pg_temp.t(12), (billing.quote(c, 'family', 'year', pg_temp.t(12))->>'next_amount_minor')::int);
  perform pg_temp.eq('GB8 ... and booked', (pg_temp.sub(c)).plan || (pg_temp.sub(c)).offer, 'familylaunch');
  update billing.offers set valid_until = null where code = 'launch';
  -- money owed and no card on its day: past due, not free for ever
  c := pg_temp.freed('gb8d', '{990768831}', pe);
  perform pg_temp.book(c, 'home', 'month', '{990768831}', pg_temp.t(10));
  insert into billing.invoices (account, kind, plan, interval, amount_minor, currency, period_key, created_at)
  values (c, 'owed', 'home', 'month', 4900, 'ZAR', 'owed:gb8', pg_temp.t(11));
  update billing.payment_methods set active = false, disabled_reason = 'dispute' where account = c;
  perform billing.run(pe); perform billing.run(pe + interval '1 day');
  perform pg_temp.eq('GB8 money owed, no card: past due from its day', pg_temp.st(c, pe + interval '1 day 1 hour', 'state'), 'past_due');
exception when others then perform pg_temp.ok('GB8 runs', false, sqlerrm);
end $$;

-- GB9 the first charge after a free plan refused: cancelled at once; not while a try is open; nothing owed; deleted after.
-- The free plan ended that moment. Every other past-due plan stays as it is.
create function pg_temp.refused(p_name text, p_id bigint, p_at timestamptz default pg_temp.t(180)) returns uuid language plpgsql as $$
declare a uuid;
begin
  a := pg_temp.freed(p_name, array[p_id]::text, p_at);
  perform pg_temp.book(a, 'home', 'month', array[p_id]::text, pg_temp.t(10));
  perform pg_temp.job(a, p_at, 'fail');
  return a;
end $$;
do $$
declare a uuid; b uuid; c uuid; pe timestamptz := pg_temp.t(180); x timestamptz := pg_temp.t(182); r jsonb; ref text; ref2 text; v bigint; inv uuid; sid uuid;
begin
  update billing.offers set max_members = null, valid_until = null where code = 'launch';
  a := pg_temp.refused('gb9', 990768901);
  perform pg_temp.eq('GB9 past due: may cancel', billing.screen_state(a, x)->>'may_cancel_unpaid', 'true');
  perform pg_temp.eqt('GB9 the date shown: 30 days from now', billing.screen_state(a, x)->>'if_cancelled_delete_at', x + interval '30 days');
  sid := (pg_temp.sub(a)).id;
  perform pg_temp.eq('GB9 the plan named', billing.screen_state(a, x)->>'unpaid_plan', sid::text);
  r := billing.cancel(a, x, p_unpaid => sid);
  perform pg_temp.eq('GB9 ended at once', r->>'state', 'ended');
  perform pg_temp.eqt('GB9 the free plan ended that moment', r->>'access_ended_at', x);
  perform pg_temp.eq('GB9 shown as the free plan', billing.screen_state(a, x + interval '1 hour')->>'grant_ended', 'true');
  perform pg_temp.eqt('GB9 history kept 30 days', pg_temp.pp(a, x + interval '1 hour', pg_temp.pid(990768901), 'delete_at'), x + interval '30 days');
  perform pg_temp.ok('GB9 nothing owed, no open bill', r->>'owed_minor' = '0' and not exists (select 1 from billing.invoices where account = a and status = 'open'));
  perform pg_temp.ok('GB9 no retry', pg_temp.job(a, pe + interval '3 days') is null and pg_temp.job(a, pe + interval '14 days') is null);
  perform pg_temp.fails('GB9 Pay now: nothing to pay', format('select billing.pay_now(%L, %L)', a, x + interval '1 hour'), 'nothing to pay');
  perform pg_temp.eq('GB9 the failed payment''s email stops', pg_temp.guard(a, 'payment_failed', x + interval '1 hour'), 'bill settled');
  perform billing.outbox_sweep(x + interval '1 hour');
  perform pg_temp.eq('GB9 the free plan''s end email goes', pg_temp.guard(a, 'free_ended', x + interval '1 hour'), 'send');
  perform pg_temp.eq('GB9 the launch price is still theirs', billing.offer_for(a, x), 'launch');
  v := (select version from billing.accounts where id = a);
  r := billing.cancel(a, x + interval '1 minute', p_unpaid => sid);
  perform pg_temp.ok('GB9 a second tap changes nothing', r->>'state' = 'ended' and (select version = v from billing.accounts where id = a));
  perform pg_temp.eqt('GB9 ... nor the end', r->>'access_ended_at', x);
  -- a success heard after it (a late notice on the refused try): money back, no plan
  ref := (select reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a and i.kind = 'renewal');
  r := pg_temp.answer(ref, 'ok', x + interval '2 hours', 'AUTH_gb9');
  perform pg_temp.ok('GB9 a late success: sent back', r->>'action' = 'refund' and (pg_temp.sub(a)).id is null, r::text);
  perform pg_temp.eq('GB9 still ended', pg_temp.st(a, x + interval '3 hours', 'state'), 'ended');
  perform pg_temp.eq('GB9 may delete', pg_temp.st(a, x + interval '3 hours', 'may_delete'), 'true');
  r := billing.delete_account(a, x + interval '3 hours');
  perform pg_temp.eq('GB9 deleted straight after', r->>'deleted', 'true');

  -- a try open: the job's retry, a card page, one with no answer
  b := pg_temp.refused('gb9b', 990768902);
  ref := pg_temp.job(b, pe + interval '3 days');
  perform pg_temp.eq('GB9 a retry at the bank: not offered', billing.screen_state(b, pe + interval '3 days')->>'may_cancel_unpaid', 'false');
  perform pg_temp.fails('GB9 a retry at the bank: refused', format('select billing.cancel(%L, %L, p_unpaid => %L)', b, pe + interval '3 days', (pg_temp.sub(b)).id), 'in progress');
  perform pg_temp.answer(ref, 'unknown', pe + interval '3 days');
  perform pg_temp.fails('GB9 no answer yet: refused', format('select billing.cancel(%L, %L, p_unpaid => %L)', b, pe + interval '3 days', (pg_temp.sub(b)).id), 'in progress');
  perform pg_temp.answer(ref, 'fail', pe + interval '3 days');
  ref2 := billing.begin_attempt((billing.pay_now(b, pe + interval '4 days')->>'invoice')::uuid, 'card_page', pe + interval '4 days')->>'reference';
  perform pg_temp.fails('GB9 a card page open: refused', format('select billing.cancel(%L, %L, p_unpaid => %L)', b, pe + interval '4 days', (pg_temp.sub(b)).id), 'in progress');
  perform pg_temp.fails('GB9 ... long left but not answered: refused', format('select billing.cancel(%L, %L, p_unpaid => %L)', b, pe + interval '5 days', (pg_temp.sub(b)).id), 'in progress');
  perform pg_temp.answer(ref2, 'ok', pe + interval '4 days', 'AUTH_gb9p');
  perform pg_temp.fails('GB9 paid meanwhile: refused, the plan runs on', format('select billing.cancel(%L, %L, p_unpaid => %L)', b, pe + interval '5 days', (pg_temp.sub(b)).id), 'already been made');
  perform pg_temp.ok('GB9 ... not booked to end either', (pg_temp.sub(b)).status = 'active' and not (pg_temp.sub(b)).cancel_at_period_end);
  -- a renewal after a paid period: as before
  perform pg_temp.job(b, (pg_temp.sub(b)).period_end, 'fail');
  x := (pg_temp.sub(b)).period_end + interval '1 hour';
  perform pg_temp.eq('GB9 a later renewal refused: not offered', billing.screen_state(b, x)->>'may_cancel_unpaid', 'false');
  perform pg_temp.fails('GB9 ... not cancelled', format('select billing.cancel(%L, %L)', b, x), 'no running plan');
  perform pg_temp.fails('GB9 ... nor asked for as unpaid', format('select billing.cancel(%L, %L, p_unpaid => %L)', b, x, (pg_temp.sub(b)).id), 'already been made');
  perform pg_temp.fails('GB9 ... nor deleted', format('select billing.delete_account(%L, %L)', b, x), 'cancel it first');

  -- its day, the first try at the bank: refused, not booked to end
  c := pg_temp.freed('gb9c', '{990768903}', pe);
  perform pg_temp.book(c, 'home', 'month', '{990768903}', pg_temp.t(10));
  ref := pg_temp.job(c, pe);
  perform pg_temp.fails('GB9 the first try at the bank: refused', format('select billing.cancel(%L, %L)', c, pe + interval '1 minute'), 'in progress');
  perform pg_temp.ok('GB9 ... the plan is not ending', not (pg_temp.sub(c)).cancel_at_period_end);
  -- a paid plan past due, never on a free plan
  a := pg_temp.acct('gb9d'); perform pg_temp.member(a, 'gb9d', 990768904);
  perform pg_temp.job(a, (pg_temp.sub(a)).period_end, 'fail');
  perform pg_temp.fails('GB9 another past-due plan: as before', format('select billing.cancel(%L, %L)', a, (pg_temp.sub(a)).period_end + interval '1 hour'), 'no running plan');

  -- money owed and a dispute from before: cancelled; the money stays owed, no account delete
  a := pg_temp.refused('gb9e', 990768905);
  insert into billing.invoices (account, subscription, kind, plan, interval, amount_minor, currency, period_key, created_at)
  values (a, (pg_temp.sub(a)).id, 'owed', 'home', 'month', 4900, 'ZAR', 'owed:gb9', pg_temp.t(11));
  perform billing.cancel(a, pg_temp.t(182), p_unpaid => (pg_temp.sub(a)).id);
  perform pg_temp.eq('GB9 money owed from before stays owed', pg_temp.st(a, pg_temp.t(182.1), 'state') || pg_temp.st(a, pg_temp.t(182.1), 'owed_minor'), 'ended4900');
  perform pg_temp.fails('GB9 ... no delete', format('select billing.delete_account(%L, pg_temp.t(182.1))', a), 'money is owed');
  perform pg_temp.ok('GB9 ... and no charge for it on its own', pg_temp.job(a, pg_temp.t(183)) is null);
  ref := billing.begin_attempt((billing.pay_now(a, pg_temp.t(183))->>'invoice')::uuid, 'card_page', pg_temp.t(183))->>'reference';
  perform pg_temp.answer(ref, 'ok', pg_temp.t(183), 'AUTH_gb9e2');
  perform pg_temp.eq('GB9 ... paid: no plan starts', pg_temp.st(a, pg_temp.t(183.1), 'state') || pg_temp.st(a, pg_temp.t(183.1), 'owed_minor'), 'ended0');
  a := pg_temp.refused('gb9f', 990768906);
  insert into billing.invoices (account, kind, status, plan, interval, amount_minor, currency, paid_at, created_at)
  values (a, 'purchase', 'paid', 'home', 'month', 4900, 'ZAR', pg_temp.t(-40), pg_temp.t(-40)) returning id into inv;
  insert into billing.payment_attempts (invoice, reference, provider, channel, amount_minor, currency, status, created_at, settled_at, dispute_open)
  values (inv, 'psh_gb9f', 'paystack', 'card_page', 4900, 'ZAR', 'success', pg_temp.t(-40), pg_temp.t(-40), true);
  r := billing.cancel(a, pg_temp.t(182), p_unpaid => (pg_temp.sub(a)).id);
  perform pg_temp.eq('GB9 a dispute open on an old payment: cancelled', r->>'state', 'ended');
  perform pg_temp.fails('GB9 ... no delete until it is settled', format('select billing.delete_account(%L, pg_temp.t(182.1))', a), 'dispute');
  -- cancelled after the 3-day reminder was queued: it stops
  a := pg_temp.refused('gb9g', 990768907);
  x := pg_temp.rem_from(pe) + interval '1 hour';
  update billing.payment_methods set active = false, disabled_reason = 'hard_decline' where account = a;   -- no try left
  perform pg_temp.sent(a, 'payment_failed', pe + interval '1 hour');
  perform billing.outbox_sweep(x);
  perform pg_temp.ok('GB9 a reminder is queued', (pg_temp.ob(a, 'payment_reminder')).id is not null);
  perform billing.cancel(a, x, p_unpaid => (pg_temp.sub(a)).id);
  perform pg_temp.ok('GB9 ... and stops', pg_temp.guard(a, 'payment_reminder', x + interval '1 hour') <> 'send', pg_temp.guard(a, 'payment_reminder', x + interval '1 hour'));
  -- confirmed just after day 15 ended it: taken as a cancel, the plan_ended email stops, a payment made before
  -- the end and heard later goes back and revives nothing
  a := pg_temp.refused('gb9h', 990768908);
  sid := (pg_temp.sub(a)).id; ref := (select reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = a and i.kind = 'renewal');
  x := pg_temp.cut(pe) + interval '1 minute';
  perform billing.run(x);
  perform pg_temp.eq('GB9 ended unpaid', (pg_temp.sub(a)).status, 'ended');
  perform billing.cancel(a, x + interval '1 minute', p_unpaid => sid);
  perform pg_temp.ok('GB9 the plan is gone, the end stays day 15', (pg_temp.sub(a)).id is null and (pg_temp.st(a, x + interval '2 minutes', 'access_ended_at'))::timestamptz = pg_temp.cut(pe));
  perform pg_temp.ok('GB9 no plan-ended email', pg_temp.guard(a, 'plan_ended', x + interval '1 hour') <> 'send');
  r := pg_temp.paid_at(ref, pg_temp.cut(pe) - interval '1 hour', x + interval '1 hour');
  perform pg_temp.ok('GB9 paid before the end, heard after the cancel: sent back', r->>'action' = 'refund' and pg_temp.st(a, x + interval '2 hours', 'state') = 'ended', r::text);
  -- a replayed cancel leaves a plan booked since
  a := pg_temp.freed('gb9i', '{990768909}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768909}', pg_temp.t(10));
  sid := (pg_temp.sub(a)).id;
  perform billing.cancel(a, pg_temp.t(11), p_unpaid => sid);
  perform pg_temp.book(a, 'family', 'month', '{990768909}', pg_temp.t(12));
  perform billing.cancel(a, pg_temp.t(13), p_unpaid => sid);
  perform pg_temp.eq('GB9 a replayed cancel: the new booking stays', (pg_temp.sub(a)).plan, 'family');
  perform pg_temp.fails('GB9 another account''s plan is not cancelled', format('do $q$ begin perform billing.cancel(%L, pg_temp.t(13), p_unpaid => %L); if exists (select 1 from billing.subscriptions where id = %L) then raise exception ''kept''; end if; end $q$', pg_temp.acct('gb9j'), (pg_temp.sub(a)).id, (pg_temp.sub(a)).id), 'kept');
  -- its day, nothing tried: named and cancelled at once; a booking review confirmed on a running plan is shown again
  a := pg_temp.freed('gb9k', '{990768910}', pe);
  perform pg_temp.book(a, 'home', 'month', '{990768910}', pg_temp.t(10));
  perform pg_temp.eq('GB9 its day, nothing tried: may cancel', billing.screen_state(a, pe + interval '1 hour')->>'may_cancel_unpaid', 'true');
  perform pg_temp.job(a, pe + interval '1 hour', 'ok');
  perform pg_temp.fails('GB9 a booking confirmed on a running plan: shown again', format('select billing.start_checkout(%L, ''home'', ''year'', 0, pg_temp.pids(''{990768910}''), %L, p_due => 49000, p_book => true)', a, pe + interval '2 hours'), 'price changed');
exception when others then perform pg_temp.ok('GB9 runs', false, sqlerrm);
end $$;

-- GB90 a first charge that ended unpaid, a plan paid since with its own drops: a cancel tapped late on the first leaves them
do $$
declare a uuid; sid uuid; x timestamptz := pg_temp.t(200);
begin
  a := pg_temp.refused('gb90', 990768990); sid := (pg_temp.sub(a)).id;
  update billing.subscriptions set status = 'ended', ended_at = pg_temp.t(196), past_due_since = null where id = sid;
  insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end)
  values (a, 'family', 'ZAR', 'month', 19900, 'active', pg_temp.t(198), 1, pg_temp.t(198), pg_temp.t(228));
  update billing.seats set drop_at_period_end = true where account = a and closed_at is null;
  perform billing.cancel(a, x, p_unpaid => sid);
  perform pg_temp.ok('GB90 the paid plan''s drops stay', (select count(*) > 0 and bool_and(drop_at_period_end) from billing.seats where account = a and closed_at is null)
    and exists (select 1 from billing.subscriptions where account = a and status = 'active'));
exception when others then perform pg_temp.ok('GB90 runs', false, sqlerrm);
end $$;

-- S831 a yearly plan ended early by hand (DEPLOY.md): the refund first, then the end. end_sub refuses the
-- end while a refund is owed and none recorded that day; then both emails' facts name the plan and its end.
-- None for: a hand refund made earlier in the year, a payment for an earlier period, an end for another
-- reason, a monthly plan; nothing owed (under two full months left): the end goes ahead, no line
create function pg_temp.f831(p_rf text, p_at timestamptz) returns jsonb language sql as $$
  select billing.mail_facts(q, p_at)->'refund' from public.email_queue q join billing.refunds r on r.id::text = q.data->>'ref'
   where q.kind = 'refund' and r.provider_refund_id = p_rf $$;
create function pg_temp.f831e(p_acc uuid, p_at timestamptz) returns jsonb language sql as $$
  select billing.mail_facts(q, p_at)->'ended' from public.email_queue q join billing.accounts ac on ac.user_id = q.user_id
   where ac.id = p_acc and q.kind = 'plan_ended' order by q.created_at desc, q.id desc limit 1 $$;
do $$
declare a uuid; ids bigint[]; ref text; sid uuid; f jsonb; refused boolean; mq public.email_queue;
begin
  a := pg_temp.acct('s831'); perform pg_temp.link(a, 's831', '{990831001}', pg_temp.t(0)); ids := pg_temp.pids('{990831001}');
  perform pg_temp.buy(a, 'home', 'year', ids, pg_temp.t(0), 'AUTH_s831');
  sid := (pg_temp.sub(a)).id; ref := pg_temp.buy_ref(a);
  perform billing.record_refund_event(ref, 'processed', 'RF_831a', 1000, null, pg_temp.t(10));
  f := pg_temp.f831('RF_831a', pg_temp.t(10));
  perform pg_temp.ok('S831 a hand refund on a running plan: no early end', f is not null and f->'ended_early' = 'null'::jsonb, f::text);
  -- the end first, with 8 full months left and only that earlier refund: refused, the plan runs on
  begin
    perform billing.end_sub(sid, pg_temp.t(100), 'ended_early', pg_temp.t(100), 'hand'); refused := false;
  exception when others then refused := sqlerrm like 'end_sub: record the refund%';
  end;
  perform pg_temp.ok('S831 ended early with the refund not recorded: refused, the plan runs on',
    refused and (pg_temp.sub(a)).status = 'active', (pg_temp.sub(a)).status::text);
  perform billing.record_refund_event(ref, 'processed', 'RF_831b', 50000, null, pg_temp.t(100));
  -- the end 5 minutes after the refund; the refund email, held 15 minutes, is worded when it is sent
  perform billing.end_sub(sid, pg_temp.t(100) + interval '5 minutes', 'ended_early', pg_temp.t(100) + interval '5 minutes', 'hand');
  select e.* into mq from public.email_queue e join billing.refunds r on r.id::text = e.data->>'ref'
   where e.kind = 'refund' and r.provider_refund_id = 'RF_831b';
  perform pg_temp.ok('S831 a hand refund''s email waits 15 minutes',
    (select o.not_before from msg.outbox o where o.event_id = mq.id and o.channel = 'email') = pg_temp.t(100) + interval '15 minutes');
  perform pg_temp.ok('S831 ... and goes at 15 minutes', billing.mail_check(mq, pg_temp.t(100) + interval '15 minutes') is null);
  f := pg_temp.f831('RF_831b', pg_temp.t(100) + interval '15 minutes');
  perform pg_temp.ok('S831 the refund email at 15 minutes: the plan, yearly and the end date', f->'ended_early'->>'plan_name' = 'Home'
    and f->'ended_early'->>'interval' = 'year' and (f->'ended_early'->>'ended_at')::timestamptz = pg_temp.t(100) + interval '5 minutes'
    and f->>'reason' = 'manual' and (f->>'amount_minor')::int = 50000, f::text);
  f := pg_temp.f831e(a, pg_temp.t(100) + interval '15 minutes');
  perform pg_temp.ok('S831 the plan-ended email: the plan and yearly', f->'early_refund'->>'plan_name' = 'Home'
    and f->'early_refund'->>'interval' = 'year' and f->>'reason' = 'ended_early', f::text);
  f := pg_temp.f831('RF_831a', pg_temp.t(101));
  perform pg_temp.ok('S831 a hand refund made earlier in the year, read after the end: no early end', f->'ended_early' = 'null'::jsonb, f::text);
  -- the refunded payment bought an earlier period than the one running at the end
  update billing.subscriptions set period_start = period_end, period_end = period_end + interval '1 year' where id = sid;
  f := pg_temp.f831('RF_831b', pg_temp.t(101));
  perform pg_temp.ok('S831 a payment for an earlier year: no early end', f->'ended_early' = 'null'::jsonb
    and pg_temp.f831e(a, pg_temp.t(101))->'early_refund' = 'null'::jsonb, f::text);
  update billing.subscriptions set period_end = period_start, period_start = period_start - interval '1 year' where id = sid;
  -- the same end for another reason: none
  update billing.account_events set reason = 'cancelled' where account = a and kind = 'plan_ended';
  f := pg_temp.f831('RF_831b', pg_temp.t(101));
  perform pg_temp.ok('S831 ended for another reason: no early end', f->'ended_early' = 'null'::jsonb
    and pg_temp.f831e(a, pg_temp.t(101))->'early_refund' = 'null'::jsonb, f::text);
  -- nothing owed (25 days left): the end goes ahead with no refund, and no line
  a := pg_temp.acct('s831n'); perform pg_temp.link(a, 's831n', '{990831003}', pg_temp.t(0)); ids := pg_temp.pids('{990831003}');
  perform pg_temp.buy(a, 'home', 'year', ids, pg_temp.t(0), 'AUTH_s831n');
  sid := (pg_temp.sub(a)).id;
  perform billing.end_sub(sid, (pg_temp.sub(a)).period_end - interval '25 days', 'ended_early', pg_temp.t(340), 'hand');
  f := pg_temp.f831e(a, pg_temp.t(340));
  perform pg_temp.ok('S831 nothing owed: ended with no refund, no line', (pg_temp.sub(a)).status = 'ended'
    and f->>'reason' = 'ended_early' and f->'early_refund' = 'null'::jsonb, f::text);
  -- two months to a shorter month's end (31 Dec to 28 Feb, 00:30 SAST: in UTC 30 Dec to 27 Feb) still owe a
  -- refund: refused without one
  a := pg_temp.acct('s831f'); perform pg_temp.link(a, 's831f', '{990831004}', pg_temp.t(0)); ids := pg_temp.pids('{990831004}');
  perform pg_temp.buy(a, 'home', 'year', ids, pg_temp.t(0), 'AUTH_s831f');
  sid := (pg_temp.sub(a)).id;
  update billing.subscriptions set period_start = '2026-02-27 22:30+00', period_end = '2027-02-27 22:30+00' where id = sid;
  begin
    perform billing.end_sub(sid, '2026-12-30 22:30+00', 'ended_early', pg_temp.t(1), 'hand'); refused := false;
  exception when others then refused := sqlerrm like 'end_sub: record the refund%';
  end;
  perform pg_temp.ok('S831 31 Dec to 28 Feb with no refund: refused', refused and (pg_temp.sub(a)).status = 'active');
  -- a monthly plan ended the same way: none (the terms' rule is for a year), and no refund asked for
  a := pg_temp.acct('s831m'); perform pg_temp.link(a, 's831m', '{990831002}', pg_temp.t(0)); ids := pg_temp.pids('{990831002}');
  perform pg_temp.buy(a, 'home', 'month', ids, pg_temp.t(0), 'AUTH_s831m');
  sid := (pg_temp.sub(a)).id; ref := pg_temp.buy_ref(a);
  perform billing.end_sub(sid, pg_temp.t(10), 'ended_early', pg_temp.t(10), 'hand');
  perform billing.record_refund_event(ref, 'processed', 'RF_831m', 1000, null, pg_temp.t(11));
  f := pg_temp.f831('RF_831m', pg_temp.t(11));
  perform pg_temp.ok('S831 a monthly plan: no early end', f is not null and f->'ended_early' = 'null'::jsonb, f::text);
exception when others then perform pg_temp.ok('S831 runs', false, sqlerrm);
end $$;

-- SOLAR-850 why access ended (screen_state.ended_reason): the free week, a cancel, unpaid, a lost
--   dispute (unpaid on money taken back), a plan from us; none while it runs
do $$
declare w uuid := pg_temp.acct('e850w'); c uuid := pg_temp.acct('e850c'); u uuid := pg_temp.acct('e850u');
        d uuid := pg_temp.acct('e850d'); k uuid := pg_temp.acct('e850k'); g uuid := pg_temp.acct('e850g'); pe timestamptz; ref text;
begin
  perform pg_temp.link(w, 'e850w', '{990085001}', pg_temp.t(0));
  update billing.accounts set trial_started_at = pg_temp.t(0), trial_ends_at = pg_temp.t(7) where id = w;
  perform pg_temp.eq('E850 free week running: no reason', billing.screen_state(w, pg_temp.t(3))->>'ended_reason', null);
  perform pg_temp.eq('E850 free week over: free_week', billing.screen_state(w, pg_temp.t(8))->>'ended_reason', 'free_week');

  pe := pg_temp.member(c, 'e850c', 990085002);
  perform billing.cancel(c, pg_temp.t(1));
  perform pg_temp.eq('E850 cancel booked, plan running: no reason', billing.screen_state(c, pg_temp.t(2))->>'ended_reason', null);
  perform pg_temp.eq('E850 cancelled, before the job ends it: cancelled', billing.screen_state(c, pe + interval '1 minute')->>'ended_reason', 'cancelled');
  perform pg_temp.job(c, pe + interval '1 hour');
  perform pg_temp.eq('E850 ... the job ended it', (pg_temp.sub(c)).status, 'ended');
  perform pg_temp.eq('E850 ... still cancelled', billing.screen_state(c, pe + interval '2 hours')->>'ended_reason', 'cancelled');

  pe := pg_temp.member(u, 'e850u', 990085003);
  perform pg_temp.job(u, pe, 'fail');
  perform pg_temp.eq('E850 past due: no reason', billing.screen_state(u, pe + interval '1 day')->>'ended_reason', null);
  perform pg_temp.eq('E850 past the cutoff: unpaid', billing.screen_state(u, pg_temp.cut(pe) + interval '1 minute')->>'ended_reason', 'unpaid');
  perform pg_temp.job(u, pg_temp.cut(pe) + interval '1 hour');
  perform pg_temp.eq('E850 ... the job ended it', (pg_temp.sub(u)).status, 'ended');
  perform pg_temp.eq('E850 ... still unpaid', billing.screen_state(u, pg_temp.cut(pe) + interval '2 hours')->>'ended_reason', 'unpaid');

  pe := pg_temp.member(d, 'e850d', 990085004);
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = d);
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'lost', true, 4900, pg_temp.t(2), 'DSP_e850');
  perform pg_temp.eq('E850 dispute lost, past due: no reason', billing.screen_state(d, pg_temp.t(3))->>'ended_reason', null);
  perform pg_temp.eq('E850 unpaid after a lost dispute: dispute', billing.screen_state(d, pg_temp.cut(pg_temp.t(2)) + interval '1 minute')->>'ended_reason', 'dispute');
  perform pg_temp.job(d, pg_temp.cut(pg_temp.t(2)) + interval '1 hour');
  perform pg_temp.eq('E850 ... the job ended it', (pg_temp.sub(d)).status, 'ended');
  perform pg_temp.eq('E850 ... still dispute', billing.screen_state(d, pg_temp.cut(pg_temp.t(2)) + interval '2 hours')->>'ended_reason', 'dispute');

  -- a cancel booked, then a lost dispute's cutoff comes before the period's end: dispute, before and after the job
  pe := pg_temp.member(k, 'e850k', 990085006);
  perform billing.cancel(k, pg_temp.t(1));
  ref := (select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = k);
  perform billing.record_dispute(ref, 'charge.dispute.resolve', 'lost', true, 4900, pg_temp.t(2), 'DSP_e850k');
  perform pg_temp.eq('E850 cancel booked, dispute cutoff first: dispute', billing.screen_state(k, pg_temp.cut(pg_temp.t(2)) + interval '1 minute')->>'ended_reason', 'dispute');
  perform pg_temp.job(k, pg_temp.cut(pg_temp.t(2)) + interval '1 hour');
  perform pg_temp.eq('E850 ... after the job: dispute', billing.screen_state(k, pg_temp.cut(pg_temp.t(2)) + interval '2 hours')->>'ended_reason', 'dispute');

  perform pg_temp.link(g, 'e850g', '{990085005}', pg_temp.t(0));
  insert into billing.grants (account, places, reason, starts_at, ends_at) values (g, 2, 'comped', pg_temp.t(0), pg_temp.t(10));
  perform pg_temp.eq('E850 a plan from us running: no reason', billing.screen_state(g, pg_temp.t(5))->>'ended_reason', null);
  perform pg_temp.eq('E850 a plan from us over: grant', billing.screen_state(g, pg_temp.t(12))->>'ended_reason', 'grant');
exception when others then perform pg_temp.ok('E850 runs', false, sqlerrm);
end $$;

-- ---------------------------------------------------------------------------
-- SOLAR-1012 B25: the original seat protects a pending renewal or debt even after it closes.
do $$
declare a uuid; b uuid; l uuid; p bigint; q bigint; t timestamptz; ref text; inv uuid; n int; tag text;
begin
  for n in 1..3 loop
    tag := 'B25-' || n;
    a := pg_temp.acct(tag);
    if n = 1 then
      perform pg_temp.share_login();
      perform plants.claim(a, 'sunsynk', '9987101201', 'Shared', pg_temp.t(0));
    else
      l := pg_temp.link(a, tag, array[9987101200+n,9987101210+n]::bigint[], pg_temp.t(0));
    end if;
    p := pg_temp.pid(9987101200+n);
    perform pg_temp.buy(a, 'home', 'month', array[p], pg_temp.t(0), 'AUTH_' || tag);
    t := (pg_temp.sub(a)).period_end;
    if n = 2 then
      t := pg_temp.t(3);
      perform pg_temp.lose(pg_temp.buy_ref(a), t, 'DSP_B25');
    end if;
    inv := (billing.pay_now(a,t)->>'invoice')::uuid;
    ref := billing.begin_attempt(inv,'card_page',t)->>'reference';
    perform pg_temp.ok(tag || ' no explicit plants', (select plants is null from billing.invoices where id=inv));
    if n = 1 then
      perform plants.unclaim(a,array[p],t);
    elsif n = 2 then
      perform plants.remove_login(a,l,t + interval '1 minute');
    else
      q := pg_temp.pid(9987101210+n);
      perform billing.set_chosen_plants(a,array[q],t);
    end if;
    perform pg_temp.ok(tag || ' closed', not exists(select 1 from billing.seats where plant=p and closed_at is null));
    perform pg_temp.ok(tag || ' no purge', not exists(select 1 from private.history_delete_queue where plant_id=p)
      and (select history_purged_at is null from billing.plant_facts where plant=p));
    perform pg_temp.ok(tag || ' before cutoff', billing.payment_hold(p,t + interval '23:59:59'));
    perform pg_temp.ok(tag || ' exact cutoff', not billing.payment_hold(p,t + interval '24 hours'));
    if n = 3 then
      -- A second owner still has access when the first owner's attempt settles.
      b := pg_temp.acct('B25-other');
      perform pg_temp.member(b,'B25-other',9987101203);
      perform pg_temp.answer(ref,'ok',t + interval '2 minutes','AUTH_B25-new');
      perform pg_temp.ok(tag || ' co-owner kept', billing.purge_now(p,t + interval '3 minutes') is null);
      perform pg_temp.ok(tag || ' paid hold ends', not billing.payment_hold(p,t + interval '3 minutes'));
      continue;
    end if;
    perform pg_temp.answer(ref,'fail',t + interval '2 minutes');
    perform pg_temp.ok(tag || ' settled', not billing.payment_hold(p,t + interval '3 minutes'));
    perform pg_temp.ok(tag || ' ordinary purge', billing.purge_now(p,t + interval '3 minutes') is not null);
  end loop;
end $$;

-- A login lock can delay removal until after a later transaction starts a payment.
do $$
declare a uuid := pg_temp.acct('B25wait'); l uuid; p bigint; t timestamptz; ref text;
begin
  l := pg_temp.link(a,'B25wait','{9987101222}',now()-interval '32 days');
  p := pg_temp.pid(9987101222);
  perform pg_temp.buy(a,'home','month',array[p],now()-interval '32 days','AUTH_wait');
  t := clock_timestamp();
  ref := billing.begin_attempt((billing.pay_now(a,t)->>'invoice')::uuid,'card_page',t)->>'reference';
  perform plants.remove_login(a,l);
  perform pg_temp.ok('B25 later payment survives lock wait',t>now() and billing.payment_hold(p,clock_timestamp())
    and not exists(select 1 from private.history_delete_queue where plant_id=p));
  perform pg_temp.ok('B25 delay does not extend cutoff',not billing.payment_hold(p,t+interval '24 hours'));
end $$;

-- SOLAR-1013 B21. Ownership is the provider reference, never the last payer to present it.
do $$
declare a uuid := pg_temp.acct('b21a'); b uuid := pg_temp.acct('b21b'); g uuid;
  pe timestamptz; t timestamptz := pg_temp.t(4); ref text; tx jsonb; r jsonb; before_card jsonb;
begin
  perform pg_temp.member(a,'b21a',9987101301);
  pe := pg_temp.member(b,'b21b',9987101302);
  before_card := to_jsonb(billing.active_method(a));
  ref := billing.begin_attempt((billing.start_card_check(b,t)->>'invoice')::uuid,'card_page',t)->>'reference';
  tx := jsonb_set(jsonb_set(pg_temp.tx_ok(ref,'AUTH_b21a'),'{customer,email}','"other@state.test"'),'{customer,customer_code}','"other"');
  r := billing.apply_payment(ref,tx,t);
  perform pg_temp.eq('B21 cross-account check rejected',r->>'action','refund');
  perform pg_temp.ok('B21 owner and all metadata unchanged',to_jsonb(billing.active_method(a))=before_card);
  perform pg_temp.eq('B21 previous card stays active',(billing.active_method(b)).auth_ref,'AUTH_b21b');
  perform pg_temp.eq('B21 replay rejected',billing.apply_payment(ref,tx,t)->>'status','not_applied');
  perform pg_temp.eq('B21 replay identifies unusable card',billing.apply_payment(ref,tx,t)->>'reason','card_check');
  perform pg_temp.eq('B21 single refund',(select count(*)::text from billing.refunds where reference=ref),'1');

  perform pg_temp.ok('B21 missing reference refused',
    billing.save_method(b,'{"authorization":{"reusable":true}}',t) is null);
  perform pg_temp.ok('B21 blank reference refused',
    billing.save_method(b,'{"authorization":{"reusable":true,"authorization_code":" "}}',t) is null);
  perform pg_temp.ok('B21 same owner can use its card again',
    billing.save_method(b,pg_temp.tx_ok(ref,'AUTH_b21b'),t)=(billing.active_method(b)).id);
  g := pg_temp.freed('b21g','{9987101303}',pg_temp.t(180),false);
  r := pg_temp.book(g,'home','month','{9987101303}',t);
  ref := billing.begin_attempt((r->>'invoice')::uuid,'card_page',t)->>'reference';
  tx := jsonb_set(pg_temp.tx_ok(ref,'AUTH_b21g'),'{authorization,reusable}','false');
  r := billing.apply_payment(ref,tx,t);
  perform pg_temp.eq('B21 non-reusable check refunded',r->>'action','refund');
  perform pg_temp.ok('B21 no booking',pg_temp.st(g,t,'booked') is null);
  perform pg_temp.ok('B21 no saved card',(billing.active_method(g)).id is null);
  perform billing.apply_payment(ref,tx,t);
  perform pg_temp.ok('B21 one R1 refund',(select count(*)=1 and min(coalesce(rf.amount_minor,pa.amount_minor))=100
    from billing.refunds rf join billing.payment_attempts pa on pa.id=rf.attempt where rf.reference=ref));

  ref := billing.begin_attempt((billing.start_card_check(b,t)->>'invoice')::uuid,'card_page',t)->>'reference';
  tx := jsonb_set(pg_temp.tx_ok(ref,'AUTH_invalid'),'{authorization,authorization_code}','false');
  r := billing.apply_payment(ref,tx,t);
  perform pg_temp.eq('B21 invalid code refunded',r->>'action','refund');
  perform billing.apply_payment(ref,tx,t);
  perform pg_temp.ok('B21 invalid replay retains prior card and one refund',
    (billing.active_method(b)).auth_ref='AUTH_b21b' and (select count(*)=1 from billing.refunds f where f.reference=ref));
  perform pg_temp.ok('B21 malformed expiry ignored',billing.save_method(b,
    jsonb_set(jsonb_set(pg_temp.tx_ok(ref,'AUTH_b21b'),'{authorization,exp_month}','13'),'{authorization,exp_year}','"N/A"'),t) is not null);
  ref := billing.begin_attempt((billing.start_card_check(b,pe)->>'invoice')::uuid,'card_page',pe)->>'reference';
  tx := jsonb_set(jsonb_set(pg_temp.tx_ok(ref,'AUTH_b21b'),'{authorization,exp_month}','"N/A"'),'{authorization,exp_year}','999999');
  r := billing.apply_payment(ref,tx,pe);
  perform pg_temp.eq('B21 legitimate renewal applied',r->>'action','applied');
  perform pg_temp.ok('B21 no refund on renewal',r->>'refund' is null and (pg_temp.sub(b)).period_end > pe);
  perform pg_temp.eq('B21 no replacement on renewal',(billing.active_method(b)).auth_ref,'AUTH_b21b');

  -- A genuine renewal also stands when the provider cannot save this card at all.
  pe := (pg_temp.sub(b)).period_end;
  ref := billing.begin_attempt((billing.start_card_check(b,pe)->>'invoice')::uuid,'card_page',pe)->>'reference';
  tx := jsonb_set(pg_temp.tx_ok(ref,'AUTH_one_use'),'{authorization,reusable}','false');
  r := billing.apply_payment(ref,tx,pe);
  perform pg_temp.eq('B21 one-use renewal applied',r->>'action','applied');
  perform pg_temp.ok('B21 one-use renewal advances without refund',r->>'refund' is null and (pg_temp.sub(b)).period_end > pe);
  perform pg_temp.eq('B21 one-use renewal retains prior card',(billing.active_method(b)).auth_ref,'AUTH_b21b');
end $$;

-- SOLAR-1014 B20. The follow-up never starts a renewal, even with another account due.
do $$
declare a uuid := pg_temp.acct('b20a'); b uuid := pg_temp.acct('b20b');
  t timestamptz := pg_temp.t(40); ref text; rf uuid; man uuid; batch jsonb; n int;
begin
  insert into billing.refunds(reference,currency,reason,status,created_at,updated_at)
    values ('psh_b20','ZAR','card_check','pending',t - interval '1 day',t) returning id into rf;
  perform pg_temp.ok('B20 not early',not pg_temp.alert('refund_pending','psh_b20',t + interval '47:59:59'));
  perform pg_temp.ok('B20 at 48 hours',pg_temp.alert('refund_pending','psh_b20',t + interval '48 hours'));
  update billing.refunds set updated_at=t+interval '25 hours' where id=rf;
  perform pg_temp.ok('B20 repeat notice keeps pending age',pg_temp.alert('refund_pending','psh_b20',t + interval '49 hours'));
  update billing.refunds set status='processed',updated_at=t+interval '50 hours' where id=rf;
  perform pg_temp.ok('B20 cleared',not pg_temp.alert('refund_pending','psh_b20',t + interval '51 hours'));
  perform pg_temp.ok('B20 outside daily window',position('* 0-3,6-23 * * *' in pg_get_functiondef('private.schedule_jobs'::regproc)) > 0);
  perform pg_temp.member(a,'b20a',9987101401);
  perform pg_temp.member(b,'b20b',9987101402);
  ref := billing.begin_attempt((billing.pay_now(a,t)->>'invoice')::uuid,'card_page',t)->>'reference';
  insert into billing.refunds(reference,currency,reason,status,created_at,updated_at,next_try_at)
    values ('psh_b20auto','ZAR','stale','failed',t,t,t+interval '1 hour') returning id into rf;
  insert into billing.refunds(reference,currency,reason,status,created_at,updated_at)
    values ('psh_b20manual','ZAR','manual','failed',t,t) returning id into man;
  n := pg_temp.tries(b);
  update billing.refunds set next_try_at=t+interval '1 hour 5 seconds' where id=rf;
  update billing.payment_attempts set claimed_until=t+interval '1 hour 5 seconds' where reference=ref;
  perform pg_temp.ok('B20 next minute after delayed response',private.billing_follow_up_due(t+interval '61 minutes'));
  batch := billing.run_batch(t+interval '1 hour',true);
  perform pg_temp.ok('B20 no early retry',not (batch->'verify' ? ref) and
    not (batch->'refunds' @> jsonb_build_array(jsonb_build_object('refund',rf))));
  batch := billing.run_batch(t+interval '61 minutes',true);
  perform pg_temp.ok('B20 verify unanswered',batch->'verify' ? ref);
  perform pg_temp.ok('B20 adjacent tick cannot start a second verification',
    not (billing.run_batch(t+interval '62 minutes',true)->'verify' ? ref));
  perform pg_temp.ok('B20 dropped batch becomes eligible after the verification lease',
    billing.run_batch(t+interval '63 minutes',true)->'verify' ? ref);
  perform billing.verify_unanswered(ref,t+interval '63 minutes 5 seconds');
  perform pg_temp.ok('B20 timeout waits another hour',
    not (billing.run_batch(t+interval '123 minutes',true)->'verify' ? ref));
  perform pg_temp.ok('B20 timeout retried next minute',
    billing.run_batch(t+interval '124 minutes',true)->'verify' ? ref);
  perform pg_temp.ok('B20 automatic retry',batch->'refunds' @> jsonb_build_array(jsonb_build_object('refund',rf)));
  perform pg_temp.ok('B20 manual untouched',not (batch->'refunds' @> jsonb_build_array(jsonb_build_object('refund',man)))
    and billing.claim_refund(man,t+interval '2 hours') is null);
  perform pg_temp.ok('B20 no new charges',batch->'charges'='[]'::jsonb and pg_temp.tries(b)=n);
  perform pg_temp.ok('B20 first checks provider',(billing.claim_refund(rf,t+interval '2 hours')->>'ask')::boolean);
  perform pg_temp.ok('B20 cannot double claim',billing.claim_refund(rf,t+interval '2 hours') is null);
  perform pg_temp.ok('B20 daily transition respects the verification lease',
    not (billing.run_batch(t+interval '125 minutes',false)->'verify' ? ref));
end $$;

do $$
declare r record; f int; n int;
begin
  for r in select * from t_results where not pass order by n loop
    raise warning 'FAIL  %  (%)', r.label, r.detail;
  end loop;
  select count(*) filter (where not pass), count(*) into f, n from t_results;
  raise notice '% checks, % failed', n, f;
  if f > 0 then raise exception 'billing state test failed'; end if;
end $$;
