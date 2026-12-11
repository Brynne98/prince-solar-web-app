-- SOLAR-682, rework step 4: the message rules page (reports/rework-step-4-messages.md), end to
-- end on the real local database: every kind's route, billing mail through the one queue, the
-- one-outage fold (A6), and the error-email rules (E1-E6).
-- LOCAL database only, with every migration applied. One transaction, rolled back:
--   psql "$DB" -v ON_ERROR_STOP=1 -f scripts/sql/messages-journey-tests.sql
-- Exit 0: every check passed. A failed check raises, so psql exits 3.

begin;
set client_min_messages = notice;

create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;
create function pg_temp.pid(v bigint) returns bigint language sql as $$ select plants.plant_for('sunsynk', v::text) $$;
create function pg_temp.ep(p timestamptz) returns bigint language sql immutable as $$ select extract(epoch from p)::bigint $$;
-- an owner: user, billing account, stored login and plants, all chosen and read
create function pg_temp.owner(p_name text, p_plants bigint[]) returns uuid language plpgsql as $$
declare u uuid := gen_random_uuid(); a uuid; l uuid := gen_random_uuid();
begin
  insert into auth.users (id, email, created_at) values (u, p_name || '@journey.test', now() - interval '2 days');
  insert into billing.accounts (user_id, market, created_at) values (u, 'ZA', now() - interval '2 days') returning id into a;
  perform plants.link_login(a, 'sunsynk', p_name,
    (select jsonb_agg(jsonb_build_object('id', x, 'name', 'Plant ' || x)) from unnest(p_plants) x), now() - interval '2 days', 'owner', l);
  update plants.logins set last_ok_at = now(), last_try = 'ok', last_try_at = now() where id = l;
  insert into public.plant_config (plant_id) select pg_temp.pid(x) from unnest(p_plants) x on conflict (plant_id) do nothing;
  perform billing.set_chosen_plants(a, array(select pg_temp.pid(x) from unnest(p_plants) x), now() - interval '2 days');
  return a;
end $$;
create function pg_temp.uid(p_acc uuid) returns uuid language sql as $$ select user_id from billing.accounts where id = p_acc $$;
create function pg_temp.login(p_acc uuid) returns uuid language sql as $$ select id from plants.logins where account = p_acc $$;
create function pg_temp.out(p_key text, p_channel text) returns msg.outbox language sql as $$
  select o.* from msg.outbox o join public.email_queue q on q.id = o.event_id where q.key = p_key and o.channel = p_channel
$$;
create function pg_temp.reason(p_plant bigint, p_reason text) returns void language sql as $$
  insert into plants.now (plant, answer, due_at, built_at)
  values (p_plant, jsonb_build_object('status', 'offline', 'reason', p_reason), now() + interval '1 hour', now())
  on conflict (plant) do update set answer = excluded.answer
$$;

-- ---------------------------------------------------------------------------
-- K every kind on the page has its route: email and pop-up for the alerts, email for the rest
-- ---------------------------------------------------------------------------
do $$
declare
  alerts text[] := '{grid_down,grid_back,logger_stale,logger_back,brand_down,brand_back,needs_relink,relinked,string_dead,string_back,batt_hot,batt_hot_back,bank_drift,bank_drift_back,share_down,share_back,battery_low}';
  email_only text[] := '{welcome,need_a_hand,add_plant_reminder,history,report_week,report_month,report_year,share_removed,plant_off_login,account_deleted,feedback}';
  billing text[] := '{receipt,payment_failed,payment_due,payment_reminder,card_update,card_expiring,card_changed,refund,change_booked,change_undone,renewal_soon,plan_ended,trial_ends_soon,trial_ended,free_ends_soon,free_ended,history_delete_soon,history_deleted}';
begin
  perform pg_temp.ok('K1 every alert: email and pop-up (A1-A10), the shared plant''s too (3A)',
    (select count(*) from msg.kinds where kind = any (alerts) and route = 'outbox') = 34);
  perform pg_temp.ok('K2 account emails: email only (B1-B8)',
    (select count(*) from msg.kinds where kind = any (email_only) and channel = 'email') = cardinality(email_only)
    and not exists (select 1 from msg.kinds where kind = any (email_only) and channel = 'push'));
  perform pg_temp.ok('K3 the 18 billing kinds: email, urgent lane, in the one queue (B9)',
    (select count(*) from msg.kinds where kind = any (billing) and channel = 'email' and lane = 'urgent') = 18
    and (select count(*) from billing.outbox_kinds) = 18
    and not exists (select 1 from billing.outbox_kinds k where not k.key = any (billing)));
  perform pg_temp.ok('K4 no kind routed that the page does not name',
    not exists (select 1 from msg.kinds where not (kind = any (alerts || email_only || billing))),
    (select string_agg(kind, ',') from msg.kinds where not (kind = any (alerts || email_only || billing))));
  perform pg_temp.ok('K5 the old billing outbox is gone',
    to_regclass('billing.outbox') is null and to_regprocedure('billing.outbox_take(int, timestamptz)') is null
    and to_regprocedure('billing.outbox_done(bigint, boolean, text, int, timestamptz, boolean)') is null);
end $$;

-- ---------------------------------------------------------------------------
-- B billing mail through the one queue (B9)
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.owner('jb1', '{990068201}'); u uuid; o msg.outbox; t record; q public.email_queue;
begin
  u := pg_temp.uid(a);
  -- a free-week reminder (reminders switch, one-click unsubscribe) with its own end date
  perform billing.outbox_put(a, 'trial_ends_soon', null, '1', 'jb1:trial', now(), now() + interval '2 days', now());
  o := pg_temp.out('jb1:trial', 'email');
  perform pg_temp.ok('B1 billing says "send this": one email row, urgent lane, no pop-up',
    o.id is not null and o.lane = 'urgent' and pg_temp.out('jb1:trial', 'push') is null, row_to_json(o)::text);
  perform pg_temp.ok('B2 its own end date wins over the kind''s 7 days', abs(extract(epoch from o.expires_at - (now() + interval '2 days'))) < 2,
    o.expires_at::text);
  -- billing's own check at send: the week isn't ending, so it is dropped with billing's reason
  select * into t from public.msg_email_take(100, 'urgent') x where x.key = 'jb1:trial';
  o := pg_temp.out('jb1:trial', 'email');
  perform pg_temp.ok('B3 billing''s send-time check drops it, with its reason', t is null and o.status = 'dropped'
    and o.drop_reason = 'week over or paid', row_to_json(o)::text);

  -- a receipt with no end date: 7 days; taken with its facts read now; sent once
  perform billing.outbox_put(a, 'card_changed', null, (select id::text from billing.payment_methods where account = a limit 1),
                             'jb1:card', now(), null, now());
  update billing.payment_methods set active = false where account = a;   -- the check then says "card replaced"
  perform billing.outbox_put(a, 'history_delete_soon', null, '1', 'jb1:hds', now(), null, now());
  o := pg_temp.out('jb1:hds', 'email');
  perform pg_temp.ok('B4 no end date: the kind''s 7 days', abs(extract(epoch from o.expires_at - (now() + interval '7 days'))) < 2, o.expires_at::text);
  select * into q from public.email_queue where key = 'jb1:hds';
  perform pg_temp.ok('B5 the facts builder answers for it', (billing.mail_facts(q, now())->>'billing')::boolean
    and (billing.mail_facts(q, now())->>'reminder')::boolean and billing.mail_facts(q, now())->'state' is not null);
end $$;

-- a billing email the queue sends: taken with its facts and unsubscribe, done, history kept
do $$
declare a uuid := pg_temp.owner('jb2', '{990068202}'); u uuid; t record; o msg.outbox;
begin
  u := pg_temp.uid(a);
  create or replace function billing.outbox_guard(o billing.mail, p_at timestamptz) returns text
  language sql stable as $f$ select null::text $f$;            -- each kind's own check: billing-state-tests
  perform billing.outbox_put(a, 'trial_ended', null, '1', 'jb2:ended', now(), null, now());
  select * into t from public.msg_email_take(100, 'urgent') x where x.key = 'jb2:ended';
  perform pg_temp.ok('B6 taken with billing''s facts, state read now', (t.data->>'billing')::boolean and t.data->'state' is not null
    and t.data->>'account' = a::text, t.data::text);
  perform pg_temp.ok('B7 a reminder kind carries its unsubscribe token', t.unsub_token is not null);
  perform public.msg_email_done(t.claim, jsonb_build_array(jsonb_build_object('id', t.id, 'code', 200)));
  o := pg_temp.out('jb2:ended', 'email');
  perform pg_temp.ok('B8 sent: the event row keeps its sent time', o.status = 'sent'
    and (select sent_at from public.email_queue where key = 'jb2:ended') is not null);
  perform pg_temp.ok('B9 payment_reminder_check reads it from the one queue',
    exists (select 1 from pg_proc where proname = 'payment_reminder_check' and prosrc like '%public.email_queue%')
    and not exists (select 1 from pg_proc where prosrc ~ 'billing\.outbox([^_]|$)'));
end $$;

-- a held billing email waits, never dropped
do $$
declare a uuid := pg_temp.owner('jb3', '{990068203}'); o msg.outbox;
begin
  create or replace function billing.plan_ended_held(p_account uuid, p_sub text, p_at timestamptz) returns boolean
  language sql stable as $f$ select true $f$;
  perform billing.outbox_put(a, 'plan_ended', null, gen_random_uuid()::text, 'jb3:ended', now(), null, now(), now());
  perform public.msg_email_take(100, 'urgent');
  o := pg_temp.out('jb3:ended', 'email');
  perform pg_temp.ok('B10 a hold waits: still queued, no try counted', o.status = 'queued' and o.tries = 0, row_to_json(o)::text);
  perform pg_temp.ok('B11 ... and the backlog check skips it while it waits',
    (select msg.email_guard(o)) = 'wait');
end $$;

-- ---------------------------------------------------------------------------
-- A6 one outage, one message
-- ---------------------------------------------------------------------------
create function pg_temp.quiet(p_plant bigint) returns void language sql as $$
  insert into private.plant_alert_state (plant_id, last_dev, stale, started_at)
  values (p_plant, extract(epoch from now() - interval '70 minutes')::bigint, false, extract(epoch from now() - interval '2 days')::bigint)
  on conflict (plant_id) do update set last_dev = excluded.last_dev, stale = false, stale_key = null, started_at = excluded.started_at
$$;
create function pg_temp.stale_sent(p_plant bigint) returns boolean language sql as $$
  select exists (select 1 from public.email_queue where kind = 'logger_stale' and plant_id = p_plant)
$$;
do $$
declare a uuid := pg_temp.owner('ja1', '{990068211}'); b uuid := pg_temp.owner('ja2', '{990068212}');
        c uuid := pg_temp.owner('ja3', '{990068213}'); r text;
begin
  -- every brand up and not just back, so only the reason decides
  update plants.brand_state set down = false, up_at = null;
  foreach r in array array['login_refused', 'plant_gone', 'reconnected', 'brand_down', 'our_side'] loop
    perform pg_temp.quiet(pg_temp.pid(990068211));
    perform pg_temp.reason(pg_temp.pid(990068211), r);
    perform public.email_sweep();
    perform pg_temp.ok('A6-1 no "readings stopped" while the reason is ' || r, not pg_temp.stale_sent(pg_temp.pid(990068211)));
  end loop;
  perform pg_temp.quiet(pg_temp.pid(990068212));
  perform pg_temp.reason(pg_temp.pid(990068212), 'not_uploading');
  perform public.email_sweep();
  perform pg_temp.ok('A6-2 inverters not uploading: "readings stopped" goes', pg_temp.stale_sent(pg_temp.pid(990068212)));
  perform pg_temp.quiet(pg_temp.pid(990068213));
  delete from plants.now where plant = pg_temp.pid(990068213);
  perform public.email_sweep();
  perform pg_temp.ok('A6-3 no stored answer yet: today''s rule, it goes', pg_temp.stale_sent(pg_temp.pid(990068213)));
end $$;

-- a readings back right after a reconnected: said already; much later: news
do $$
declare a uuid := pg_temp.owner('ja4', '{990068221}'); u uuid; l uuid; p bigint := pg_temp.pid(990068221);
        since bigint := pg_temp.ep(now() - interval '3 hours'); rel bigint; b1 bigint; b2 bigint; o msg.outbox;
begin
  u := pg_temp.uid(a); l := pg_temp.login(a);
  insert into public.push_subs (user_id, platform, endpoint, p256dh, auth) values (u, 'web', 'https://fcm.googleapis.com/fcm/send/journey-ja4', 'k', 'a');
  insert into public.email_queue (user_id, plant_id, kind, key, data, priority, status, sent_at, created_at)
  values (u, p, 'logger_stale', 'ja4:stale', jsonb_build_object('since', since), 0, 'sent', now() - interval '150 minutes', now() - interval '150 minutes');
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority, created_at)
  values (u, p, 'relinked', 'ja4:rel', 'ja4:needs', jsonb_build_object('account', l, 'since', since, 'at', pg_temp.ep(now() - interval '20 minutes')), 0,
          now() - interval '20 minutes') returning id into rel;
  update msg.outbox set status = 'sent', done_at = now() - interval '20 minutes' where event_id = rel;
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
  values (u, p, 'logger_back', 'ja4:back', 'ja4:stale', jsonb_build_object('since', since, 'at', pg_temp.ep(now() - interval '16 minutes')), 0)
  returning id into b1;
  perform public.msg_email_take(100, 'urgent');
  o := pg_temp.out('ja4:back', 'email');
  perform pg_temp.ok('A6-4 readings back 4 min after "reconnected": no email', o.status = 'dropped' and o.drop_reason = 'said by another back',
    row_to_json(o)::text);
  perform public.msg_push_take(100);
  o := pg_temp.out('ja4:back', 'push');
  perform pg_temp.ok('A6-5 ... and no pop-up', o.status = 'dropped' and o.drop_reason = 'said by another back', row_to_json(o)::text);

  -- the same, readings back 2 hours after the reconnect: the "readings back" is news
  update msg.outbox set done_at = now() - interval '3 hours' where event_id = rel;
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
  values (u, p, 'logger_back', 'ja4:back2', 'ja4:stale', jsonb_build_object('since', since, 'at', pg_temp.ep(now() - interval '1 minute')), 0)
  returning id into b2;
  perform pg_temp.ok('A6-6 readings back long after the reconnect: it goes',
    msg.email_guard(pg_temp.out('ja4:back2', 'email')) is null, msg.email_guard(pg_temp.out('ja4:back2', 'email')));
  -- the reconnected still queued (both cleared in the same minute): the readings back waits for it
  update msg.outbox set status = 'queued', done_at = null where event_id = rel;
  perform pg_temp.ok('A6-7 the other back still queued: it waits',
    msg.folded((select q from public.email_queue q where q.key = 'ja4:back2'), 'email') = 'wait');
  -- another brand's "back" says nothing about this plant
  update msg.outbox set status = 'dropped', done_at = now() where event_id = rel;
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority, created_at)
  values (u, p, 'brand_back', 'ja4:brand', 'ja4:brand-down', jsonb_build_object('since', since, 'at', pg_temp.ep(now()), 'brand', 'mock'), 0, now());
  update msg.outbox x set status = 'sent', done_at = now() from public.email_queue q where q.id = x.event_id and q.key = 'ja4:brand';
  perform pg_temp.ok('A6-8 another brand''s back: the readings back goes',
    msg.email_guard(pg_temp.out('ja4:back2', 'email')) is null, msg.email_guard(pg_temp.out('ja4:back2', 'email')));
  update public.email_queue set data = data || '{"brand": "sunsynk"}' where key = 'ja4:brand';
  perform pg_temp.ok('A6-9 its own brand''s back: said', msg.email_guard(pg_temp.out('ja4:back2', 'email')) = 'said by another back');
end $$;

-- a "readings stopped" queued just before the reason turned: not sent
do $$
declare a uuid := pg_temp.owner('ja5', '{990068231}'); u uuid; p bigint := pg_temp.pid(990068231);
begin
  u := pg_temp.uid(a);
  insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
  values (u, p, 'logger_stale', 'ja5:stale', jsonb_build_object('since', pg_temp.ep(now() - interval '40 minutes')), 0);
  perform pg_temp.reason(p, 'login_refused');
  perform pg_temp.ok('A6-10 the reason turned after it was queued: no email', msg.email_guard(pg_temp.out('ja5:stale', 'email')) = 'said by another message');
  perform pg_temp.ok('A6-11 ... and no pop-up', msg.push_guard(pg_temp.out('ja5:stale', 'push')) = 'said by another message');
end $$;

-- ---------------------------------------------------------------------------
-- 1A "reconnected" once the first plant on the login reads again
-- ---------------------------------------------------------------------------
-- a reader minute is a raw reading; any other source an inverter's history sample (SOLAR-790 plan 3b)
create function pg_temp.read(p_plant bigint, p_ts bigint, p_source text default 'poller') returns void language plpgsql as $$
begin
  if p_source = 'poller' then
    insert into public.readings (plant_id, sn, ts, carried, pv_w, load_w, batt_w, grid_w, batt_soc)
    values (p_plant, 'JR' || p_plant, p_ts, false, 100, 100, 0, 0, 50);
  else
    insert into public.inverter_history (plant_id, sn, ts, pv_w) values (p_plant, 'JR' || p_plant, p_ts, 100);
  end if;
end $$;
create function pg_temp.relinked(p_user uuid) returns setof public.email_queue language sql as $$
  select * from public.email_queue where user_id = p_user and kind = 'relinked' order by id
$$;
do $$
declare a uuid := pg_temp.owner('jr1', '{990068241,990068242}'); u uuid; l uuid;
        p1 bigint := pg_temp.pid(990068241); p2 bigint := pg_temp.pid(990068242); q public.email_queue; n int;
begin
  u := pg_temp.uid(a); l := pg_temp.login(a);
  update plants.logins set last_ok_at = now() - interval '2 hours' where id = l;
  update plants.logins set status = 'needs_reconnect' where id = l;
  perform pg_temp.ok('1A-0 the login stops: one "reconnect your login" to send',
    (select count(*) from public.email_queue where user_id = u and kind = 'needs_relink' and status = 'outbox') = 1);
  update plants.logins set status = 'ok' where id = l;
  perform public.email_sweep();
  perform pg_temp.ok('1A-1 accepted again, no plant read yet: nothing sent', not exists (select 1 from pg_temp.relinked(u)));
  -- a minute older than the reconnect, or one the reader did not write, does not count
  perform pg_temp.read(p1, pg_temp.ep(now() - interval '1 hour'));
  perform pg_temp.read(p1, pg_temp.ep(now()) + 5, 'history');
  perform public.email_sweep();
  perform pg_temp.ok('1A-2 refilled history is not "reads again"', not exists (select 1 from pg_temp.relinked(u)));
  perform pg_temp.read(p2, pg_temp.ep(now()) + 60);
  perform public.email_sweep();
  select * into q from pg_temp.relinked(u) where status = 'outbox';
  perform pg_temp.ok('1A-3 the first plant reads: one "reconnected", naming the login and that plant',
    q.id is not null and q.data->>'login' = 'jr1' and q.data->>'plant' = 'Plant 990068242'
    and (q.data->>'at')::bigint = pg_temp.ep(now()) + 60
    -- since: the last reader minute before the reconnect (1A-2's, an hour ago), not the last good poll
    and (q.data->>'since')::bigint = pg_temp.ep(now() - interval '1 hour')
    and (select count(*) from pg_temp.relinked(u) where status = 'outbox') = 1, row_to_json(q)::text);
  perform pg_temp.ok('1A-4 ... paired with its "stopped", with a pop-up', q.pair_key = (select d.key from public.email_queue d
      where d.user_id = u and d.kind = 'needs_relink' and d.plant_id = q.plant_id)
    and (pg_temp.out(q.key, 'push')).id is not null);
  select count(*) into n from pg_temp.relinked(u);
  perform pg_temp.read(p1, pg_temp.ep(now()) + 120);
  perform public.email_sweep();
  perform pg_temp.ok('1A-5 the second plant reads, the sweep runs again: never a second', (select count(*) from pg_temp.relinked(u)) = n
    and (select count(*) from pg_temp.relinked(u) where status = 'outbox') = 1);
  -- the next outage of the same login gets its own (its "stopped" written by hand: one
  -- transaction has one now(), so the trigger's key would repeat)
  update plants.logins set status = 'needs_reconnect' where id = l;
  insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
  values (u, p1, 'needs_relink', 'jr1:needs2', jsonb_build_object('account', l, 'since', pg_temp.ep(now()), 'plants', '["Plant 990068241"]'::jsonb), 0);
  update plants.logins set status = 'ok' where id = l;
  update plants.logins set reconnected_at = now() + interval '5 minutes' where id = l;
  perform pg_temp.read(p1, pg_temp.ep(now()) + 600);
  perform public.email_sweep();
  perform pg_temp.ok('1A-6 the next outage: its own "reconnected"', (select count(*) from pg_temp.relinked(u) where status = 'outbox') = 2);
end $$;

-- a login with no plant: at once
do $$
declare a uuid := pg_temp.owner('jr2', '{990068251}'); u uuid; l uuid;
begin
  u := pg_temp.uid(a); l := pg_temp.login(a);
  delete from plants.login_plants where login = l;
  update plants.logins set status = 'needs_reconnect' where id = l;
  update plants.logins set status = 'ok' where id = l;
  perform public.email_sweep();
  perform pg_temp.ok('1A-7 a login with no plant: "reconnected" at once',
    (select count(*) from pg_temp.relinked(u) where status = 'outbox' and plant_id is null) = 1);
end $$;

-- a later death of a copy of the login (its own token) must not hide this outage's "reconnected"
do $$
declare a uuid := pg_temp.owner('jr3', '{990068271}'); u uuid; l uuid; p bigint := pg_temp.pid(990068271); q public.email_queue;
begin
  u := pg_temp.uid(a); l := pg_temp.login(a);
  update plants.logins set status = 'needs_reconnect' where id = l;
  -- the newest death on the login and its copies comes after this outage's "stopped"
  insert into plants.login_events (account_id, at, event, last_ok_at) values (l, now() + interval '10 minutes', 'died', now() + interval '9 minutes');
  update plants.logins set status = 'ok' where id = l;
  perform pg_temp.read(p, pg_temp.ep(now()) + 60);
  perform public.email_sweep();
  select * into q from pg_temp.relinked(u) where status = 'outbox';
  perform pg_temp.ok('1A-8 a copy''s later death: this outage''s "reconnected" still goes, paired',
    q.id is not null and q.pair_key = (select d.key from public.email_queue d where d.user_id = u and d.kind = 'needs_relink'),
    coalesce(row_to_json(q)::text, 'none'));
end $$;

-- the login fails again before any plant read: one "reconnected" for the whole gap
do $$
declare a uuid := pg_temp.owner('jr4', '{990068281}'); u uuid; l uuid; p bigint := pg_temp.pid(990068281); q public.email_queue;
        last_read bigint := pg_temp.ep(now() - interval '3 hours');
begin
  u := pg_temp.uid(a); l := pg_temp.login(a);
  perform pg_temp.read(p, last_read);
  update plants.logins set status = 'needs_reconnect' where id = l;
  update plants.logins set status = 'ok' where id = l;
  -- fails again a moment later, before a reading (its "stopped" by hand: one now() per transaction)
  update plants.logins set status = 'needs_reconnect' where id = l;
  insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
  values (u, p, 'needs_relink', 'jr4:needs2', jsonb_build_object('account', l, 'since', pg_temp.ep(now()), 'plants', '["Plant 990068281"]'::jsonb), 0);
  update plants.logins set status = 'ok' where id = l;
  update plants.logins set reconnected_at = now() + interval '2 minutes' where id = l;
  perform public.email_sweep();
  perform pg_temp.ok('1A-9 failed again before a reading: nothing yet', not exists (select 1 from pg_temp.relinked(u)));
  perform pg_temp.read(p, pg_temp.ep(now()) + 180);
  perform public.email_sweep();
  select * into q from pg_temp.relinked(u) where status = 'outbox';
  perform pg_temp.ok('1A-10 ... then reads: one "reconnected", for the newest "stopped", since the last reading',
    (select count(*) from pg_temp.relinked(u) where status = 'outbox') = 1 and q.pair_key = 'jr4:needs2'
    and (q.data->>'since')::bigint = last_read, coalesce(row_to_json(q)::text, 'none'));
  perform public.email_sweep();
  perform pg_temp.ok('1A-11 ... never a second', (select count(*) from pg_temp.relinked(u)) = 1);
end $$;

-- an old no-plant "stopped" never answered: not a second "reconnected" now the login has a plant;
-- and the newest "stopped" dropped at send: the one the owner got is answered
do $$
declare a uuid := pg_temp.owner('jr5', '{990068291}'); u uuid; l uuid; p bigint := pg_temp.pid(990068291); q public.email_queue; got bigint;
begin
  u := pg_temp.uid(a); l := pg_temp.login(a);
  insert into public.email_queue (user_id, kind, key, data, priority, created_at)
  values (u, 'needs_relink', 'jr5:old-noplant', jsonb_build_object('account', l, 'since', pg_temp.ep(now() - interval '30 days')), 0, now() - interval '30 days');
  update plants.logins set status = 'needs_reconnect' where id = l;
  select id into got from public.email_queue where user_id = u and kind = 'needs_relink' and plant_id = p;
  update msg.outbox set status = 'sent', done_at = now() where event_id = got and channel = 'email';
  -- it fails again; that "stopped" is dropped at send
  insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
  values (u, p, 'needs_relink', 'jr5:needs2', jsonb_build_object('account', l, 'since', pg_temp.ep(now()), 'plants', '["Plant 990068291"]'::jsonb), 0);
  update msg.outbox x set status = 'dropped', drop_reason = 'test', done_at = now() from public.email_queue e
   where e.id = x.event_id and e.key = 'jr5:needs2';
  update plants.logins set status = 'ok' where id = l;
  perform public.email_sweep();
  perform pg_temp.ok('1A-12 an old no-plant "stopped", the login now with a plant: nothing before a reading',
    not exists (select 1 from pg_temp.relinked(u)));
  perform pg_temp.read(p, pg_temp.ep(now()) + 60);
  perform public.email_sweep();
  select * into q from pg_temp.relinked(u);
  perform pg_temp.ok('1A-13 ... then one "reconnected", answering the "stopped" the owner got',
    (select count(*) from pg_temp.relinked(u)) = 1 and q.status = 'outbox' and q.pair_key = (select key from public.email_queue where id = got)
    and msg.email_guard(pg_temp.out(q.key, 'email')) is null, coalesce(row_to_json(q)::text, 'none'));
end $$;

-- ---------------------------------------------------------------------------
-- 3A shared plant stopped / back: a pop-up too
-- ---------------------------------------------------------------------------
do $$
declare a uuid := pg_temp.owner('js1', '{990068261}'); u uuid; p bigint := pg_temp.pid(990068261); dn bigint;
begin
  u := pg_temp.uid(a);
  insert into public.push_subs (user_id, platform, endpoint, p256dh, auth) values (u, 'web', 'https://fcm.googleapis.com/fcm/send/journey-js1', 'k', 'a');
  insert into public.email_queue (user_id, plant_id, kind, key, data, priority)
  values (u, p, 'share_down', 'js1:down', jsonb_build_object('since', pg_temp.ep(now() - interval '20 minutes'), 'plants', '["Home"]'::jsonb), 0)
  returning id into dn;
  perform pg_temp.ok('3A-1 shared plant stopped: email and pop-up',
    (pg_temp.out('js1:down', 'email')).id is not null and (pg_temp.out('js1:down', 'push')).id is not null);
  -- the "reconnect your login" switch: none; readings and brand switches off change nothing
  insert into public.push_prefs (user_id, readings, brand) values (u, false, false)
  on conflict (user_id) do update set readings = false, brand = false;
  perform pg_temp.ok('3A-2 on the "reconnect your login" switch: the pop-up passes its send check',
    private.email_switch('share_down') is null and private.email_switch('needs_relink') is null
    and msg.push_guard(pg_temp.out('js1:down', 'push')) is null, msg.push_guard(pg_temp.out('js1:down', 'push')));
  perform public.msg_push_take(100);
  update msg.push_sends s set status = 'sent' from msg.outbox o where o.id = s.outbox_id and o.dedupe_key = dn || ':push';
  perform msg.push_settle(array(select id from msg.outbox where dedupe_key = dn || ':push'));
  insert into public.email_queue (user_id, plant_id, kind, key, pair_key, data, priority)
  values (u, p, 'share_back', 'js1:back', 'js1:down', jsonb_build_object('since', pg_temp.ep(now() - interval '20 minutes'), 'at', pg_temp.ep(now()), 'plants', '["Home"]'::jsonb), 0);
  perform pg_temp.ok('3A-3 shared plant back: a pop-up, paired with the one that went',
    (pg_temp.out('js1:back', 'push')).id is not null and msg.push_guard(pg_temp.out('js1:back', 'push')) is null,
    coalesce(msg.push_guard(pg_temp.out('js1:back', 'push')), row_to_json(pg_temp.out('js1:down', 'push'))::text));
  perform pg_temp.ok('3A-4 ... and a line in the app''s alert list', private.is_alert('share_down') and private.is_alert('share_back')
    and private.alert_back_kind('share_down') = 'share_back');
end $$;

-- ---------------------------------------------------------------------------
-- E error emails to admin@ (E1-E6)
-- ---------------------------------------------------------------------------
do $$
declare t0 timestamptz := date_trunc('day', now() at time zone 'Africa/Johannesburg') at time zone 'Africa/Johannesburg' + interval '10 hours';
        m jsonb;
begin
  delete from private.error_notes; delete from private.error_mailed; delete from private.error_mail_state;
  -- today's summary already went, so only the burst rules speak until tomorrow 07:00
  insert into private.error_mail_state (id, summary_day) values (true, (t0 at time zone 'Africa/Johannesburg')::date);
  -- a one-off of ours and an outside-service storm: no email
  insert into private.error_notes (at, fn, kind, n) values (t0 - interval '5 minutes', 'poll', 'login_outcomes_failed', 1),
                                                           (t0 - interval '5 minutes', 'poll', 'sunsynk_timeout:realtime', 40),
                                                           (t0 - interval '5 minutes', 'notify', 'mail_service_429', 9);
  perform pg_temp.ok('E1 a one-off of ours: no email', public.error_mail_take(t0) is null);
  perform pg_temp.ok('E2 outside services, however many: no email', public.error_mail_take(t0 + interval '11 minutes') is null);
  perform pg_temp.ok('E2 ... the brand, Resend, a vendor login, lost history count as outside',
    private.error_outside('sunsynk_vendor_down:x') and private.error_outside('sunsynk_5xx:realtime')
    and private.error_outside('sunsynk_403_throttle:list') and private.error_outside('mail_service_500') and private.error_outside('account_failed_vendor')
    and private.error_outside('history_day_given_up') and not private.error_outside('account_failed_ours') and not private.error_outside('email_failed'));
  -- the same of ours 3 times in an hour: a burst opens, one email at its end with everything due
  insert into private.error_notes (at, fn, kind, n) values (t0, 'poll', 'login_outcomes_failed', 2);
  m := public.error_mail_take(t0);
  perform pg_temp.ok('E4 the first due error opens a 10-minute wait', m is null
    and (select window_start from private.error_mail_state) = t0);
  insert into private.error_notes (at, fn, kind, n, crashed) values (t0 + interval '3 minutes', 'billing', 'crash:TypeError', 1, true);
  perform pg_temp.ok('E4 ... nothing before it ends', public.error_mail_take(t0 + interval '9 minutes') is null);
  m := public.error_mail_take(t0 + interval '10 minutes');
  perform pg_temp.ok('E4 one email for the burst: the repeat and the failed job', m->>'what' = 'alert'
    and jsonb_array_length(m->'items') = 2 and m->>'key' = 'err-alert-' || extract(epoch from t0)::bigint, m::text);
  perform pg_temp.ok('E4 ... the outside errors are not in it', not exists (select 1 from jsonb_array_elements(m->'items') i
    where private.error_outside(i->>'kind')));
  perform pg_temp.ok('E4 a failed send: the same email again, same key', public.error_mail_take(t0 + interval '11 minutes') = m);
  perform public.error_mail_done(m->>'key');
  perform pg_temp.ok('E4 sent: nothing pending', (select pending from private.error_mail_state) is null);
  -- E1/E3: the same errors again within 24 h: no new email; no "came back" email
  insert into private.error_notes (at, fn, kind, n) values (t0 + interval '30 minutes', 'poll', 'login_outcomes_failed', 5);
  perform pg_temp.ok('E3 the same error again within 24 h: no email', public.error_mail_take(t0 + interval '50 minutes') is null);
  -- E6: the daily summary from 07:00 SAST, once, with every error and its count
  m := public.error_mail_take(t0 + interval '21 hours');
  perform pg_temp.ok('E6 the summary at 07:00 the next day', m->>'what' = 'summary'
    and (select sum((i->>'n')::int) from jsonb_array_elements(m->'items') i) = 58, m::text);
  perform public.error_mail_done(m->>'key');
  perform pg_temp.ok('E6 ... once a day', public.error_mail_take(t0 + interval '22 hours') is null);
  delete from private.error_notes;
  update private.error_mail_state set summary_day = null;
  m := public.error_mail_take(t0 + interval '21 hours');
  perform pg_temp.ok('E6 an empty day: no summary', m is null and (select summary_day from private.error_mail_state) is not null);
  -- E5: the functions add notes with the service key only
  perform pg_temp.ok('E5 notes and mail: service role only',
    has_function_privilege('service_role', 'public.error_notes_add(jsonb)', 'execute')
    and not has_function_privilege('anon', 'public.error_notes_add(jsonb)', 'execute')
    and not has_function_privilege('authenticated', 'public.error_mail_take(timestamptz)', 'execute')
    and not has_function_privilege('authenticated', 'public.error_mail_done(text)', 'execute'));
  perform public.error_notes_add('[{"fn":"poll","kind":"x","n":4,"sample":"boom"}]');
  perform pg_temp.ok('E5 a note added with its count', (select n from private.error_notes where kind = 'x') = 4);
  perform public.error_notes_add('[{"fn":"web","kind":"y","ref":"posthog:1"}]');
  perform public.error_notes_add('[{"fn":"web","kind":"y","ref":"posthog:1"}]');
  perform pg_temp.ok('E5 a webhook PostHog sent twice counts once', (select count(*) from private.error_notes where kind = 'y') = 1);
  -- E4: what opened a burst stays due when its oldest note passes the hour; nothing due closes it
  delete from private.error_notes; delete from private.error_mailed;
  update private.error_mail_state set window_start = null, pending = null, summary = null, summary_day = (t0 at time zone 'Africa/Johannesburg')::date;
  insert into private.error_notes (at, fn, kind, n) values (t0 - interval '55 minutes', 'poll', 'z', 2), (t0, 'poll', 'z', 1);
  m := public.error_mail_take(t0);
  m := public.error_mail_take(t0 + interval '10 minutes');
  perform pg_temp.ok('E4 the burst''s oldest note past the hour: still in its email', m->>'what' = 'alert'
    and (m->'items'->0->>'n')::int = 3, coalesce(m::text, 'none'));
  perform public.error_mail_done(m->>'key');
  update private.error_mail_state set window_start = t0 where id;
  delete from private.error_notes;
  m := public.error_mail_take(t0 + interval '30 minutes');
  perform pg_temp.ok('E4 nothing due: the burst closes', m is null and (select window_start from private.error_mail_state) is null);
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
