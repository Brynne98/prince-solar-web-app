-- SOLAR-749: when nobody keeps a plant, its settings, place, name, change log, inverters and
-- states go with its readings. Not in one transaction: the delete run commits. Every account is
-- <x>@letgo749.test and every plant has the brand's id letgo749-<x>; all removed at the end.
-- Run by scripts/plant-let-go-test.mjs on a local database of its own. SCAN=1 also prints where
-- a deleted account's plant still shows, table by table.

set client_min_messages = warning;
select count(private.ensure_day_partition(t, d::date)) from unnest(array['readings', 'strings']) t,
       generate_series(current_date - 7, current_date, interval '1 day') d \g /dev/null
create temp table t_results (n serial, label text, pass boolean, detail text);
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language sql as $$
  insert into t_results (label, pass, detail) values (p_label, coalesce(p_cond, false), p_detail)
$$;
create function pg_temp.pid(x text) returns bigint language sql as $$ select plants.plant_for('sunsynk', 'letgo749-' || x) $$;
create function pg_temp.acct(x text) returns uuid language sql as $$
  select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email = x || '@letgo749.test' $$;
create function pg_temp.uid(x text) returns uuid language sql as $$ select id from auth.users where email = x || '@letgo749.test' $$;
create function pg_temp.lid(x text) returns uuid language sql as $$ select id from plants.logins where username = 'letgo749-' || x $$;
create function pg_temp.mk(x text, started timestamptz default now(), ends timestamptz default now() + interval '7 days')
returns void language plpgsql as $$
declare u uuid := gen_random_uuid();
begin
  insert into auth.users (id, email, created_at) values (u, x || '@letgo749.test', now());
  insert into billing.accounts (user_id, market, created_at, trial_started_at, trial_ends_at)
  values (u, 'ZA', coalesce(started, now()), started, ends);
end $$;
-- the real link: a login on the account, its plants and its stored token
create function pg_temp.link(x text, plants text[]) returns void language plpgsql as $$
begin
  perform plants.link_login(pg_temp.acct(x), 'sunsynk', 'letgo749-' || x,
    (select jsonb_agg(jsonb_build_object('vendor_id', 'letgo749-' || p, 'name', 'Zebra749 ' || p)) from unnest(plants) p));
  perform public.account_refresh_set(pg_temp.lid(x), 'letgo749-refresh');
end $$;
create function pg_temp.choose(x text, plants text[]) returns void language sql as $$
  select billing.set_chosen_plants(pg_temp.acct(x), array(select pg_temp.pid(p) from unnest(plants) p), now()) $$;
-- a place, a tariff, inverters, readings, states and an import for a plant, as the reader and the app store them
create function pg_temp.fill(x text, readings boolean default true) returns void language plpgsql as $$
declare p bigint := pg_temp.pid(x); s text := 'SN749' || x; t0 bigint := (extract(epoch from now())::bigint / 300) * 300 - 3600;
begin
  perform public.plant_config_seed(jsonb_build_array(jsonb_build_object('plant_id', p, 'timezone', 'Africa/Lagos', 'lat', '-33.749749', 'lon', '18.749749')));
  update public.plant_config set tariff_import = 7.49, battery_kwh = 7.49 where plant_id = p;
  perform public.meta_upsert(jsonb_build_array(jsonb_build_object('sn', s, 'alias', 'Zebra749 ' || x, 'model', 'M', 'plant_id', p, 'plant_name', 'Zebra749 ' || x)));
  perform public.inverters_seed(jsonb_build_array(jsonb_build_object('sn', s, 'plant_id', p)));
  insert into private.plant_alert_state (plant_id) values (p) on conflict do nothing;
  insert into private.inverter_alert_state (plant_id, sn) values (p, s) on conflict do nothing;
  insert into private.string_alert_state (plant_id, sn, no) values (p, s, 1) on conflict do nothing;
  insert into history.imports (plant, reason, requested_at, floor_day, top_day, status, finished_at)
  values (p, 'link', now(), current_date - 60, current_date - 1, 'done', now());
  insert into history.days (plant, day, kind, why, due_at, status, closed_at) values (p, current_date - 3, 'minutes', 'import', now(), 'dropped', now());
  if readings then
    perform set_config('billing.guarded', 'on', false);
    insert into public.readings (plant_id, sn, ts) select p, s, t0 + i * 60 from generate_series(1, 5) i;
    insert into public.strings (plant_id, sn, no, ts) select p, s, 1, t0 + i * 60 from generate_series(1, 5) i;
    insert into public.inverter_history (plant_id, sn, ts) values (p, s, t0);
    insert into plants.string_5m (plant_id, ts, sn, no, covered_s) values (p, t0, s, 1, 300) on conflict do nothing;
    insert into public.plant_energy (plant_id, bucket, period) values (p, 'day', current_date - 2);
    insert into private.gaps (plant_id, from_ts, to_ts) values (p, t0, t0 + 60);
    insert into plants.day_energy select r.* from plants.day_figures(p, current_date - 1) r on conflict do nothing;
    perform set_config('billing.guarded', 'off', false);
  end if;
  perform plants.now_save(p);
end $$;
-- rows of a plant in every table of ours that has a plant column, as {table: rows}
create function pg_temp.rows_of(x text) returns jsonb language plpgsql as $$
declare r record; n bigint; out jsonb := '{}'; p bigint := pg_temp.pid(x);
begin
  for r in select c.table_schema || '.' || c.table_name as t, c.column_name as col
             from information_schema.columns c
             join pg_class k on k.relname = c.table_name and k.relnamespace = to_regnamespace(c.table_schema)
            where c.table_schema in ('billing', 'history', 'msg', 'plants', 'private', 'public') and c.data_type = 'bigint'
              and c.column_name in ('plant', 'plant_id') and k.relkind in ('r', 'p') and not k.relispartition loop
    execute format('select count(*) from %s where %I = $1', r.t, r.col) into n using p;
    if n > 0 then out := out || jsonb_build_object(r.t, n); end if;
  end loop;
  return out;
end $$;
-- what is still held of a plant beside the records we keep (the free-week record, the delete log,
-- and the owner's own list, choice and mail, which the account's own rules remove)
create function pg_temp.left_of(x text) returns jsonb language sql as $$
  select pg_temp.rows_of(x) - 'billing.plant_facts' - 'private.history_delete_log' - 'billing.seats'
$$;
create function pg_temp.settings_kept(x text) returns boolean language sql as $$
  select exists (select 1 from public.plant_config where plant_id = pg_temp.pid(x) and tariff_import = 7.49 and lat is not null)
     and exists (select 1 from public.config_changes where plant_id = pg_temp.pid(x))
     and exists (select 1 from private.meta where plant_id = pg_temp.pid(x))
     and exists (select 1 from private.inverters where plant_id = pg_temp.pid(x))
     and exists (select 1 from private.plant_alert_state where plant_id = pg_temp.pid(x))
$$;
create function pg_temp.settings_gone(x text) returns boolean language sql as $$ select pg_temp.left_of(x) = '{}' $$;
create function pg_temp.readings_left(x text) returns bigint language sql as $$
  select count(*) from public.readings where plant_id = pg_temp.pid(x) $$;
create function pg_temp.purged(x text) returns boolean language sql as $$
  select exists (select 1 from billing.plant_facts where plant = pg_temp.pid(x) and history_purged_at is not null) $$;
create function pg_temp.as_user(x text) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', pg_temp.uid(x), 'role', 'authenticated')::text, false) $$;
create function pg_temp.nobody() returns void language sql as $$ select set_config('request.jwt.claims', '', false) $$;
-- every table holding a text, as {table: rows}
create function pg_temp.scan(p_like text) returns jsonb language plpgsql as $$
declare r record; n bigint; out jsonb := '{}';
begin
  for r in select n.nspname || '.' || quote_ident(c.relname) as t from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where c.relkind in ('r', 'p') and not c.relispartition
              and n.nspname in ('auth', 'billing', 'history', 'msg', 'plants', 'private', 'public', 'storage', 'vault') loop
    execute format('select count(*) from %s x where x::text like $1', r.t) into n using '%' || p_like || '%';
    if n > 0 then out := out || jsonb_build_object(r.t, n); end if;
  end loop;
  return out;
end $$;
create function pg_temp.clean() returns void language plpgsql as $$
declare ps bigint[] := array(select id from plants.plants where vendor_id like 'letgo749-%'); r record;
begin
  perform set_config('request.jwt.claims', '', false);
  for r in select c.table_schema || '.' || c.table_name as t, c.column_name as col
             from information_schema.columns c join pg_class k on k.relname = c.table_name and k.relnamespace = to_regnamespace(c.table_schema)
            where c.table_schema in ('history', 'plants', 'private', 'public') and c.data_type = 'bigint'
              and c.column_name in ('plant', 'plant_id') and k.relkind in ('r', 'p') and not k.relispartition
              and c.table_name <> 'history_delete_log' loop
    execute format('delete from %s where %I = any ($1)', r.t, r.col) using ps;
  end loop;
  delete from private.history_delete_log where plant_id = any (ps);
  delete from billing.seats where plant = any (ps);
  delete from billing.payment_attempts where invoice in (select id from billing.invoices where plants && ps);
  delete from billing.invoices where plants && ps;
  -- by value: a user removed outside the app (A13) leaves its token with no login to find it by
  delete from vault.secrets where id in (select id from vault.decrypted_secrets where decrypted_secret = 'letgo749-refresh');
  delete from billing.account_events where account in (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '%@letgo749.test');
  delete from billing.account_events where after::text like '%letgo749%' or after::text like '%Zebra749%' or before::text like '%letgo749%';
  delete from billing.subscriptions where account in (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '%@letgo749.test');
  delete from public.email_queue where to_email like '%@letgo749.test';
  delete from private.admin_snapshot where at = '2000-01-01';
  delete from plants.logins where username like 'letgo749-%';
  delete from auth.users where email like '%@letgo749.test';
  delete from plants.plants where id = any (ps);
end $$;
select pg_temp.clean();
-- the share login: the database's own, else one made here
select pg_temp.mk('share');
insert into plants.logins (user_id, brand, kind, username, status)
select pg_temp.uid('share'), 'sunsynk', 'share', 'letgo749-share', 'ok'
 where not exists (select 1 from plants.logins where kind = 'share' and brand = 'sunsynk');

select pg_temp.ok('A0 the migration leaves it off', public.cfg('LET_GO_ON') = 0);
-- G every table with a plant column is emptied by the delete (its run, plants.purge or history.forget),
-- or is one we keep on purpose: a new table holding a plant must be added to one or the other
select pg_temp.ok('G every plant table is deleted from or kept on purpose', count(*) = 0, string_agg(t, ', '))
  from (select c.table_schema || '.' || c.table_name as t
          from information_schema.columns c join pg_class k on k.relname = c.table_name and k.relnamespace = to_regnamespace(c.table_schema)
         where c.table_schema in ('billing', 'history', 'msg', 'plants', 'private', 'public') and c.data_type = 'bigint'
           and c.column_name in ('plant', 'plant_id') and k.relkind in ('r', 'p') and not k.relispartition) x
 where x.t not in ('public.readings', 'public.strings',   -- by day partition in the run
                   -- cascade from public.plant_config, which plants.purge deletes (A1 shows them gone)
                   'private.plant_alert_state', 'private.inverter_alert_state', 'private.string_alert_state',
                   -- kept: the free-week record, the owner's own list, choice and claim (the account's rules
                   -- remove them), the delete's queue and log, error reports (a year), job bookkeeping with ids only
                   'billing.plant_facts', 'billing.seats', 'plants.claims', 'private.history_delete_queue', 'private.history_delete_log',
                   'public.client_errors', 'public.email_queue', 'private.nightly_plants', 'private.plant_wipe')
   and position(x.t in pg_get_functiondef('private.history_delete_run'::regproc)) = 0
   and position('delete from ' || x.t || ' ' in pg_get_functiondef('plants.purge'::regproc)) = 0
   and position('delete from ' || x.t || ' ' in pg_get_functiondef('history.forget'::regproc)) = 0;

-- A0 not turned on yet (as the migration leaves it): the readings go as before, no settings, and the list shows it
select pg_temp.mk('a0'), pg_temp.link('a0', '{a0x,a0y}'), pg_temp.choose('a0', '{a0x}');
select pg_temp.fill('a0x'), pg_temp.fill('a0y', false);
select pg_temp.as_user('a0');
select public.api_account_delete() \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select billing.delete_due() \g /dev/null
select pg_temp.ok('A0 ... the job lists nothing again', not private.history_deleting(pg_temp.pid('a0x')) and not private.history_deleting(pg_temp.pid('a0y')));
call private.history_delete_run();
select pg_temp.ok('A0 off: the readings went, the settings stay', pg_temp.settings_kept('a0x') and pg_temp.settings_kept('a0y') and pg_temp.readings_left('a0x') = 0,
  pg_temp.rows_of('a0x')::text);
select pg_temp.ok('A0 ... a person can read what will go', (select count(*) = 2 from plants.unkept() u where u in (pg_temp.pid('a0x'), pg_temp.pid('a0y'))));
update public.app_config set value = 1 where key = 'LET_GO_ON';
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A0 turned on: what waited goes', pg_temp.settings_gone('a0x') and pg_temp.settings_gone('a0y'), pg_temp.left_of('a0x')::text);

-- ... turned off again while a plant waits on the list
select pg_temp.mk('b0'), pg_temp.link('b0', '{b0x}'), pg_temp.choose('b0', '{b0x}');
select pg_temp.fill('b0x');
select pg_temp.as_user('b0');
select public.api_account_delete() \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
update public.app_config set value = 0 where key = 'LET_GO_ON';
call private.history_delete_run();
select pg_temp.ok('A0 turned off with a plant waiting: readings go, settings stay, off the list',
  pg_temp.settings_kept('b0x') and pg_temp.readings_left('b0x') = 0 and not private.history_deleting(pg_temp.pid('b0x')), pg_temp.rows_of('b0x')::text);
update public.app_config set value = 1 where key = 'LET_GO_ON';
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A0 ... on again: settings gone', pg_temp.settings_gone('b0x'), pg_temp.left_of('b0x')::text);

-- U every column holding a person's id goes with the person (a link to auth.users that deletes the
-- row or clears the id), or is one we keep on purpose: a new one fails here until put on one side
select pg_temp.ok('U every user id column goes with the person or is kept on purpose', count(*) = 0, string_agg(t, ', '))
  from (select c.table_schema || '.' || c.table_name || '.' || c.column_name as t
          from information_schema.columns c join pg_class k on k.relname = c.table_name and k.relnamespace = to_regnamespace(c.table_schema)
         where c.table_schema in ('billing', 'history', 'msg', 'plants', 'private', 'public') and c.data_type = 'uuid'
           and c.column_name ~ '(user|_by$|actor)' and k.relkind in ('r', 'p') and not k.relispartition
           and not exists (select 1 from pg_constraint x join pg_attribute a on a.attrelid = x.conrelid and a.attnum = any (x.conkey)
                            where x.contype = 'f' and x.conrelid = k.oid and a.attname = c.column_name
                              and x.confrelid in ('auth.users'::regclass, 'billing.accounts'::regclass)
                              and x.confdeltype in ('c', 'n') and x.convalidated)) x
 where x.t not in ('msg.outbox.user_id',                 -- goes with its email_queue row, which goes with the person
                   -- staff: who made or cancelled a link, and the staff log, append only
                   'billing.plan_links.created_by', 'billing.plan_links.cancelled_by', 'private.admin_actions.actor');
-- A1 account deleted: a chosen plant and a locked one, nobody else on them
select pg_temp.mk('a1'), pg_temp.link('a1', '{a1x,a1y}'), pg_temp.choose('a1', '{a1x}');
select pg_temp.fill('a1x'), pg_temp.fill('a1y', false);
-- the account's own rows, one in each table that holds a person (SOLAR-749, 6 Dec)
insert into public.profiles (user_id) values (pg_temp.uid('a1')) on conflict do nothing;
insert into public.email_prefs (user_id) values (pg_temp.uid('a1')) on conflict do nothing;
insert into public.push_prefs (user_id) values (pg_temp.uid('a1')) on conflict do nothing;
insert into public.push_subs (user_id, endpoint, p256dh, auth) values (pg_temp.uid('a1'), 'https://fcm.googleapis.com/letgo749-a1', 'k', 'a');
insert into private.feedback (user_id, message) values (pg_temp.uid('a1'), 'Zebra749 feedback');
insert into private.notice_reads (user_id, key) values (pg_temp.uid('a1'), 'letgo749');
insert into private.link_attempts (user_id) values (pg_temp.uid('a1'));
insert into private.plan_link_misses (user_id) values (pg_temp.uid('a1'));
insert into public.client_errors (user_id, message) values (pg_temp.uid('a1'), 'letgo749 error');
insert into public.email_queue (user_id, to_email, kind, key) values (pg_temp.uid('a1'), 'a1@letgo749.test', 'welcome', 'letgo749-a1-welcome');
insert into private.test_users (user_id) values (pg_temp.uid('a1'));
insert into private.admin_snapshot (at, db_bytes, data) values ('2000-01-01', 0, jsonb_build_object('quiet', jsonb_build_object('n', 2, 'rows',
  jsonb_build_array(jsonb_build_object('user', pg_temp.uid('a1'), 'plant', 'letgo749-a1x'), jsonb_build_object('user', 'letgo749-other')))));
-- a setting the person changed on a plant another account keeps (SOLAR-749, 10 Dec): the change stays, the id goes
select pg_temp.mk('a1b');   -- linked with no stored token: A1 counts the tokens left
select plants.link_login(pg_temp.acct('a1b'), 'sunsynk', 'letgo749-a1b', '[{"vendor_id": "letgo749-a1k", "name": "Zebra749 a1k"}]') \g /dev/null
select pg_temp.choose('a1b', '{a1k}');
insert into public.config_changes (plant_id, field, new_value, changed_by) values (pg_temp.pid('a1k'), 'tariff_import', '7.49', pg_temp.uid('a1'));
select pg_temp.ok('A1 before: the account''s id is in 10 tables or more', (select count(*) >= 10 from jsonb_object_keys(pg_temp.scan(pg_temp.uid('a1')::text))),
  pg_temp.scan(pg_temp.uid('a1')::text)::text);
create temp table t_a1 as select pg_temp.uid('a1') as uid, pg_temp.acct('a1') as acct;
select pg_temp.ok('A1 before: everything is there', pg_temp.settings_kept('a1x') and pg_temp.settings_kept('a1y') and pg_temp.readings_left('a1x') = 5);
\if :scan
select 'before ' || pg_temp.rows_of('a1x')::text;
select 'before, text "Zebra749 a1x": ' || pg_temp.scan('Zebra749 a1x')::text;
\endif
select pg_temp.as_user('a1');
select public.api_account_delete() \g /dev/null
select pg_temp.nobody();
select pg_temp.ok('A1 the last step before the readings are marked deleted: does nothing',
  plants.purge(pg_temp.pid('a1x')) is null and pg_temp.settings_kept('a1x'));
select billing.delete_due() \g /dev/null
call private.history_delete_run();
\if :scan
select 'after ' || pg_temp.rows_of('a1x')::text;
select 'after, text "Zebra749 a1x": ' || pg_temp.scan('Zebra749 a1x')::text;
select 'after, text "-33.749749": ' || pg_temp.scan('-33.749749')::text;
select 'after, text "a1@letgo749.test": ' || pg_temp.scan('a1@letgo749.test')::text;
select 'after, tokens in the vault: ' || (select count(*) from vault.decrypted_secrets where decrypted_secret = 'letgo749-refresh');
select 'after, storage files: ' || (select count(*) from storage.objects);
\endif
select pg_temp.ok('A1 account deleted: the chosen plant''s readings gone', pg_temp.readings_left('a1x') = 0);
select pg_temp.ok('A1 ... its settings, place, name, log, inverters, states gone', pg_temp.settings_gone('a1x'), pg_temp.left_of('a1x')::text);
select pg_temp.ok('A1 ... the locked plant''s too', pg_temp.settings_gone('a1y'), pg_temp.left_of('a1y')::text);
select pg_temp.ok('A1 ... its time zone is the market''s again', (select time_zone from plants.plants where id = pg_temp.pid('a1x')) = 'Africa/Johannesburg');
select pg_temp.ok('A1 ... the free-week record stays', (select trial_used_at is not null and trial_used_by is null from billing.plant_facts where plant = pg_temp.pid('a1x')));
select pg_temp.ok('A1 ... the name and place are left in the account''s log only', pg_temp.scan('Zebra749 a1x') - 'billing.account_events' = '{}' and pg_temp.scan('-33.749749') = '{}',
  pg_temp.scan('Zebra749 a1x')::text || pg_temp.scan('-33.749749')::text);
select pg_temp.ok('A1 ... the account''s id only in its log and its import record', pg_temp.scan((select acct::text from t_a1)) - 'billing.account_events' - 'history.import_accounts' = '{}',
  pg_temp.scan((select acct::text from t_a1))::text);
select pg_temp.ok('A1 ... the email address only in the "account deleted" mail, which deletes itself once sent',
  pg_temp.scan('a1@letgo749.test') = '{"msg.outbox": 1, "public.email_queue": 1}'
  and (select kind from public.email_queue where to_email = 'a1@letgo749.test') = 'account_deleted', pg_temp.scan('a1@letgo749.test')::text);
-- the mail settles (sent, dropped or failed: msg.email_settled deletes it either way)
update msg.outbox set status = 'dropped' where to_email = 'a1@letgo749.test' and status = 'queued';
select pg_temp.ok('A1 ... once it settles, the person''s id and email are in no table',
  pg_temp.scan((select uid::text from t_a1)) = '{}' and pg_temp.scan('a1@letgo749.test') = '{}',
  pg_temp.scan((select uid::text from t_a1))::text || pg_temp.scan('a1@letgo749.test')::text);
select pg_temp.ok('A1 ... its feedback and error text: feedback gone, the error kept without the person', pg_temp.scan('Zebra749 feedback') = '{}'
  and (select user_id is null from public.client_errors where message = 'letgo749 error'));
delete from public.client_errors where message = 'letgo749 error';
select pg_temp.ok('A1 ... the staff snapshot keeps its other quiet plants', (select data->'quiet' from private.admin_snapshot where at = '2000-01-01')
  = '{"n": 2, "rows": [{"user": "letgo749-other"}]}');
delete from private.admin_snapshot where at = '2000-01-01';
select pg_temp.ok('A1 ... the change on the plant another account keeps stays, without the person',
  (select count(*) = 1 and bool_and(changed_by is null) from public.config_changes where plant_id = pg_temp.pid('a1k') and field = 'tariff_import' and new_value = '7.49'));
select pg_temp.ok('A1 ... no token left',not exists (select 1 from vault.decrypted_secrets s where s.decrypted_secret = 'letgo749-refresh'));

-- A2 the last login removed: a chosen plant and a locked one
select pg_temp.mk('a2'), pg_temp.link('a2', '{a2x,a2y}'), pg_temp.choose('a2', '{a2x}');
select pg_temp.fill('a2x'), pg_temp.fill('a2y', false);
select pg_temp.as_user('a2');
select public.api_link_remove(pg_temp.lid('a2')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A2 login removed: the chosen plant''s readings gone', pg_temp.readings_left('a2x') = 0);
select pg_temp.ok('A2 ... its settings gone', pg_temp.settings_gone('a2x'), pg_temp.left_of('a2x')::text);
select pg_temp.ok('A2 ... the locked plant''s too', pg_temp.settings_gone('a2y'), pg_temp.left_of('a2y')::text);

-- A3 a shared plant (Visitor) let go by its owner in the app, the last plant the account had
select pg_temp.mk('a3');
select plants.claim(pg_temp.acct('a3'), 'sunsynk', 'letgo749-a3x', 'Zebra749 a3x') \g /dev/null
select pg_temp.choose('a3', '{a3x}'), pg_temp.fill('a3x');
select pg_temp.as_user('a3');
select public.api_link_remove((select id from plants.logins where kind = 'share' and brand = 'sunsynk')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A3 share let go: readings and settings gone, the share login''s row too', pg_temp.settings_gone('a3x'), pg_temp.left_of('a3x')::text);

-- A4 shared with B, who keeps it: nothing goes. B only lists it (locked): the readings go, the settings stay
select pg_temp.mk('a4'), pg_temp.mk('b4'), pg_temp.mk('c4');
select pg_temp.link('a4', '{a4x,a4y}'), pg_temp.choose('a4', '{a4x,a4y}');
select pg_temp.fill('a4x'), pg_temp.fill('a4y');
select pg_temp.link('b4', '{a4x}'), pg_temp.link('c4', '{a4y}');
insert into billing.seats (account, plant, chosen_at) values (pg_temp.acct('b4'), pg_temp.pid('a4x'), now());
select pg_temp.as_user('a4');
select public.api_account_delete() \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A4 another account keeps it: readings and settings stay', pg_temp.settings_kept('a4x') and pg_temp.readings_left('a4x') = 5, pg_temp.rows_of('a4x')::text);
select pg_temp.ok('A4 another account''s login lists it: readings go, settings stay', pg_temp.settings_kept('a4y') and pg_temp.readings_left('a4y') = 0, pg_temp.rows_of('a4y')::text);
-- ... and go when that login goes
select pg_temp.as_user('c4');
select public.api_link_remove(pg_temp.lid('c4')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A4 ... the last login gone: settings gone', pg_temp.settings_gone('a4y'), pg_temp.left_of('a4y')::text);
select pg_temp.ok('A4 ... the kept plant untouched', pg_temp.settings_kept('a4x') and pg_temp.readings_left('a4x') = 5);

-- A5 switched out, still on the login: as today, the readings go and the settings stay
select pg_temp.mk('a5'), pg_temp.link('a5', '{a5x,a5y}'), pg_temp.choose('a5', '{a5x}');
select pg_temp.fill('a5x');
select pg_temp.choose('a5', '{a5y}');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A5 switched out: readings gone, settings stay', pg_temp.settings_kept('a5x') and pg_temp.readings_left('a5x') = 0, pg_temp.rows_of('a5x')::text);

-- A6 never paid, 30 days over: as today, the readings go; login, settings and choice stay
select pg_temp.mk('a6'), pg_temp.link('a6', '{a6x}'), pg_temp.choose('a6', '{a6x}');
select pg_temp.fill('a6x');
update billing.seats set chosen_at = now() - interval '60 days' where account = pg_temp.acct('a6');
update billing.accounts set trial_started_at = now() - interval '60 days', trial_ends_at = now() - interval '53 days' where id = pg_temp.acct('a6');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A6 unpaid account, 30 days over: readings gone, settings, login and choice stay',
  pg_temp.settings_kept('a6x') and pg_temp.readings_left('a6x') = 0 and pg_temp.lid('a6') is not null, pg_temp.rows_of('a6x')::text);

-- A7 kept until a date: the week ended 5 days ago
select pg_temp.mk('a7'), pg_temp.link('a7', '{a7x}'), pg_temp.choose('a7', '{a7x}');
select pg_temp.fill('a7x');
update billing.seats set chosen_at = now() - interval '12 days' where account = pg_temp.acct('a7');
update billing.accounts set trial_started_at = now() - interval '12 days', trial_ends_at = now() - interval '5 days' where id = pg_temp.acct('a7');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A7 locked until its date: readings and settings stay', pg_temp.settings_kept('a7x') and pg_temp.readings_left('a7x') = 5, pg_temp.rows_of('a7x')::text);

-- A8 a chosen share the owner stopped in SunSynk: the claim goes, the open choice keeps everything
select pg_temp.mk('a8');
select plants.claim(pg_temp.acct('a8'), 'sunsynk', 'letgo749-a8x', 'Zebra749 a8x') \g /dev/null
select pg_temp.choose('a8', '{a8x}'), pg_temp.fill('a8x');
delete from plants.claims where plant = pg_temp.pid('a8x');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A8 an open choice with no route: readings and settings stay', pg_temp.settings_kept('a8x') and pg_temp.readings_left('a8x') = 5, pg_temp.rows_of('a8x')::text);
-- ... the plan 30 days over: the readings go, the choice still keeps the settings (as today)
update billing.seats set chosen_at = now() - interval '60 days' where account = pg_temp.acct('a8');
update billing.accounts set trial_started_at = now() - interval '60 days', trial_ends_at = now() - interval '53 days' where id = pg_temp.acct('a8');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A8 ... 30 days over: readings gone, settings stay', pg_temp.settings_kept('a8x') and pg_temp.readings_left('a8x') = 0, pg_temp.rows_of('a8x')::text);

-- A9 linked again while the delete waits: the settings stay; linked after it: as new
select pg_temp.mk('a9'), pg_temp.mk('b9'), pg_temp.link('a9', '{a9x}'), pg_temp.choose('a9', '{a9x}');
select pg_temp.fill('a9x');
select pg_temp.as_user('a9');
select public.api_link_remove(pg_temp.lid('a9')) \g /dev/null
select pg_temp.nobody();
select pg_temp.ok('A9 the plant waits for its delete', private.history_deleting(pg_temp.pid('a9x')));
select pg_temp.link('a9', '{a9x}');
call private.history_delete_run();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A9 linked again while it waited: settings stay', pg_temp.settings_kept('a9x') and not private.history_deleting(pg_temp.pid('a9x')), pg_temp.rows_of('a9x')::text);
select pg_temp.as_user('a9');
select public.api_link_remove(pg_temp.lid('a9')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A9 removed again: settings gone (the readings went the first time)', pg_temp.settings_gone('a9x'), pg_temp.left_of('a9x')::text);
select pg_temp.link('a9', '{a9x}');
select pg_temp.ok('A9 linked after the delete: asked for its settings again', pg_temp.pid('a9x') not in (select public.plants_configured(array[pg_temp.pid('a9x')])));
-- as the link function does: the paused plant's inverters and first settings, then the owner's choice
select public.inverters_seed(jsonb_build_array(jsonb_build_object('sn', 'SN749a9x', 'plant_id', pg_temp.pid('a9x'), 'account_id', pg_temp.lid('a9')))),
       public.plant_config_seed(jsonb_build_array(jsonb_build_object('plant_id', pg_temp.pid('a9x'), 'timezone', 'Africa/Lagos', 'lat', '-33.749749', 'lon', '18.749749', 'paused', true))),
       pg_temp.choose('a9', '{a9x}');
select pg_temp.ok('A9 ... read again', (billing.plant_state(pg_temp.pid('a9x'))->>'read_now')::boolean);
select pg_temp.ok('A9 ... its place and zone are back, the tariff is not',
  exists (select 1 from public.plant_config where plant_id = pg_temp.pid('a9x') and lat = -33.749749 and tariff_import is distinct from 7.49)
  and (select time_zone from plants.plants where id = pg_temp.pid('a9x')) = 'Africa/Lagos');
select pg_temp.ok('A9 ... its 60 days are asked for and its alerts count from now',
  exists (select 1 from history.imports where plant = pg_temp.pid('a9x') and status = 'open')
  and exists (select 1 from private.plant_alert_state where plant_id = pg_temp.pid('a9x') and started_at is not null));
call plants.now_due_run();
select pg_temp.ok('A9 ... its live state is built', exists (select 1 from plants.now where plant = pg_temp.pid('a9x')));
select pg_temp.link('b9', '{a9x}');
do $$
begin
  perform pg_temp.choose('b9', '{a9x}');
  perform pg_temp.ok('A9 ... another account cannot have its free week', false, 'no error');
exception when others then
  perform pg_temp.ok('A9 ... another account cannot have its free week', sqlerrm like '%already had its free week%', sqlerrm);
end $$;

-- A10 a late write puts a setting back after the delete (a sync that was under way): the next job takes it
select pg_temp.mk('a10'), pg_temp.link('a10', '{a10x}'), pg_temp.choose('a10', '{a10x}');
select pg_temp.fill('a10x');
select pg_temp.as_user('a10');
select public.api_account_delete() \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.fill('a10x', false);
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A10 written back after the delete: gone again', pg_temp.settings_gone('a10x'), pg_temp.left_of('a10x')::text);

-- A11 a card payment that names the plant is open: nothing goes until it is settled
select pg_temp.mk('a11'), pg_temp.link('a11', '{a11x}'), pg_temp.choose('a11', '{a11x}');
select pg_temp.fill('a11x');
do $$
declare inv uuid;
begin
  inv := (billing.start_checkout(pg_temp.acct('a11'), 'home', 'month', 0, array[pg_temp.pid('a11x')], now())->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page', now());
end $$;
select pg_temp.as_user('a11');
select public.api_link_remove(pg_temp.lid('a11')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A11 a payment is open: settings stay', pg_temp.settings_kept('a11x'), pg_temp.rows_of('a11x')::text);
update billing.payment_attempts set status = 'failed', settled_at = now() where invoice in (select id from billing.invoices where pg_temp.pid('a11x') = any (plants));
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A11 ... settled: settings gone', pg_temp.settings_gone('a11x'), pg_temp.left_of('a11x')::text);

-- A14 the same for a locked plant, its readings already gone: an open payment names it
select pg_temp.mk('a14'), pg_temp.link('a14', '{a14x,a14y}'), pg_temp.choose('a14', '{a14y}');
select pg_temp.fill('a14x', false);
select billing.delete_due() \g /dev/null
call private.history_delete_run();
do $$
declare inv uuid;
begin
  inv := (billing.start_checkout(pg_temp.acct('a14'), 'home', 'month', 0, array[pg_temp.pid('a14x')], now())->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page', now());
end $$;
select pg_temp.as_user('a14');
select public.api_link_remove(pg_temp.lid('a14')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A14 a locked plant a payment names: settings stay', pg_temp.purged('a14x') and pg_temp.settings_kept('a14x'), pg_temp.rows_of('a14x')::text);
update billing.payment_attempts set status = 'failed', settled_at = now() where invoice in (select id from billing.invoices where pg_temp.pid('a14x') = any (plants));
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A14 ... settled: settings gone', pg_temp.settings_gone('a14x'), pg_temp.left_of('a14x')::text);

-- A15 a share claimed and not chosen: the settings stay while it is claimed
select pg_temp.mk('a15');
select plants.claim(pg_temp.acct('a15'), 'sunsynk', 'letgo749-a15x', 'Zebra749 a15x') \g /dev/null
select pg_temp.fill('a15x', false);
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A15 claimed, not chosen: settings stay', pg_temp.purged('a15x') and pg_temp.settings_kept('a15x'), pg_temp.rows_of('a15x')::text);

-- A16 removed before its settings were ever stored: only its import is left, and goes
select pg_temp.mk('a16'), pg_temp.link('a16', '{a16x}'), pg_temp.choose('a16', '{a16x}');
select pg_temp.ok('A16 an import, no settings', exists (select 1 from history.imports where plant = pg_temp.pid('a16x'))
  and not exists (select 1 from public.plant_config where plant_id = pg_temp.pid('a16x')));
select pg_temp.as_user('a16');
select public.api_link_remove(pg_temp.lid('a16')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A16 ... the import goes', pg_temp.settings_gone('a16x'), pg_temp.left_of('a16x')::text);

-- A17 a claimed plant, not chosen, missing from the share login for 50 minutes (the poller releases the
-- claim): it may be SunSynk's fault, so the settings stay while that account is here
-- the share login's list as the poller sees it: every plant on it but this one
create function pg_temp.share_poll(x text) returns void language sql as $$
  select plants.list_seen(l.id, (select coalesce(jsonb_agg(jsonb_build_object('vendor_id', p.vendor_id)), '[]') from plants.login_plants lp
                                   join plants.plants p on p.id = lp.plant where lp.login = l.id and lp.plant <> pg_temp.pid(x)))
    from plants.logins l where l.kind = 'share' and l.brand = 'sunsynk' $$;
create function pg_temp.share_missing(x text) returns void language sql as $$
  update plants.login_plants set missing_since = now() - interval '2 hours' where plant = pg_temp.pid(x);
  select pg_temp.share_poll(x);
$$;
create function pg_temp.claim(x text, p text) returns void language sql as $$
  select public.share_claim_any(pg_temp.uid(x), (select id from plants.logins where kind = 'share' and brand = 'sunsynk'), 'letgo749-' || p, 'Zebra749 ' || p) $$;
create function pg_temp.share_out(x text) returns void language plpgsql as $$
begin
  perform pg_temp.as_user(x);
  perform public.api_link_remove((select id from plants.logins where kind = 'share' and brand = 'sunsynk'));
  perform pg_temp.nobody();
end $$;
select pg_temp.mk('a17'), pg_temp.claim('a17', 'a17x');
select pg_temp.fill('a17x', false), pg_temp.share_missing('a17x');
select pg_temp.ok('A17 the claim is gone, nothing else lists it', not exists (select 1 from plants.claims where plant = pg_temp.pid('a17x'))
  and not exists (select 1 from plants.user_plants where plant_id = pg_temp.pid('a17x')) and not exists (select 1 from billing.seats where plant = pg_temp.pid('a17x')));
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A17 share missing 50 minutes: settings stay', pg_temp.purged('a17x') and pg_temp.settings_kept('a17x'), pg_temp.rows_of('a17x')::text);
select pg_temp.as_user('a17');
select public.api_account_delete() \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A17 ... its account deleted: settings gone', pg_temp.settings_gone('a17x'), pg_temp.left_of('a17x')::text);

-- A18 the share came back, was claimed again, then given up in the app
select pg_temp.mk('a18'), pg_temp.claim('a18', 'a18x');
select pg_temp.fill('a18x', false), pg_temp.share_missing('a18x');
select pg_temp.claim('a18', 'a18x');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A18 claimed again: settings stay', pg_temp.settings_kept('a18x'), pg_temp.rows_of('a18x')::text);
select pg_temp.share_out('a18');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A18 ... given up by its owner: settings gone', pg_temp.settings_gone('a18x'), pg_temp.left_of('a18x')::text);

-- A19 moved from a share to the owner's own login (the share then ends), then that login removed
select pg_temp.mk('a19'), pg_temp.claim('a19', 'a19x'), pg_temp.link('a19', '{a19x}');
select pg_temp.fill('a19x', false);
update plants.login_plants lp set missing_since = now() - interval '2 hours' from plants.logins l
 where l.id = lp.login and l.kind = 'share' and lp.plant = pg_temp.pid('a19x');
select pg_temp.share_poll('a19x');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A19 the share ended, the own login stays: settings stay', pg_temp.settings_kept('a19x') and not exists (select 1 from plants.claims where plant = pg_temp.pid('a19x')), pg_temp.rows_of('a19x')::text);
select pg_temp.as_user('a19');
select public.api_link_remove(pg_temp.lid('a19')) \g /dev/null
select pg_temp.nobody();
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A19 ... the login removed: settings gone', pg_temp.settings_gone('a19x'), pg_temp.left_of('a19x')::text);

-- A20 A's share went missing, B claims the plant and gives it up: A's settings stay while A is here
select pg_temp.mk('a20'), pg_temp.mk('b20'), pg_temp.claim('a20', 'a20x');
select pg_temp.fill('a20x', false), pg_temp.share_missing('a20x');
select pg_temp.claim('b20', 'a20x');
select pg_temp.share_out('b20');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A20 another account claimed it and let go: settings stay for the first', pg_temp.settings_kept('a20x'), pg_temp.rows_of('a20x')::text);
delete from auth.users where email = 'a20@letgo749.test';
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A20 ... the first account gone too: settings gone', pg_temp.settings_gone('a20x'), pg_temp.left_of('a20x')::text);

-- A21 given up by its owner first, then missing from the share login: given up, so gone
select pg_temp.mk('a21'), pg_temp.claim('a21', 'a21x');
select pg_temp.fill('a21x', false), pg_temp.share_out('a21'), pg_temp.share_missing('a21x');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A21 given up, then missing: settings gone', pg_temp.settings_gone('a21x'), pg_temp.left_of('a21x')::text);

-- A22 given up, claimed again, then missing: the last one counts
select pg_temp.mk('a22'), pg_temp.claim('a22', 'a22x');
select pg_temp.fill('a22x', false), pg_temp.share_out('a22');
select pg_temp.claim('a22', 'a22x');
select pg_temp.share_missing('a22x');
select pg_temp.ok('A22 the second claim was released by the poller', not exists (select 1 from plants.claims where plant = pg_temp.pid('a22x'))
  and (select e.actor from billing.account_events e where e.account = pg_temp.acct('a22') and e.kind = 'unclaim' order by e.id desc limit 1) = 'share_gone');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A22 given up, claimed again, then missing: settings stay', pg_temp.settings_kept('a22x'), pg_temp.rows_of('a22x')::text);

-- A12 gone from the owner's SunSynk login, the login still here: kept, as today
select pg_temp.mk('a12'), pg_temp.link('a12', '{a12x}');
select pg_temp.fill('a12x', false);
update plants.login_plants set gone_at = now() where plant = pg_temp.pid('a12x');
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A12 off the SunSynk login, login still linked: settings stay', pg_temp.settings_kept('a12x'), pg_temp.rows_of('a12x')::text);

-- A13 the user removed outside the app (the dashboard): the same
select pg_temp.mk('a13'), pg_temp.link('a13', '{a13x}'), pg_temp.choose('a13', '{a13x}');
select pg_temp.fill('a13x');
delete from auth.users where email = 'a13@letgo749.test';
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A13 user removed outside the app: readings and settings gone', pg_temp.settings_gone('a13x'), pg_temp.left_of('a13x')::text);

-- A16 a free plan (SOLAR-767): kept while it runs; its account deleted, alone and with a plan booked for its end
select pg_temp.mk('f1', now() - interval '40 days', now() - interval '33 days'), pg_temp.mk('f2', now() - interval '40 days', now() - interval '33 days');
select billing.given_plan(pg_temp.acct(x), 'give', now() + interval '6 months', 5, 'test', false) from unnest('{f1,f2}'::text[]) x \g /dev/null
select pg_temp.link('f1', '{f1x}'), pg_temp.choose('f1', '{f1x}'), pg_temp.link('f2', '{f2x}'), pg_temp.choose('f2', '{f2x}');
select pg_temp.fill('f1x'), pg_temp.fill('f2x');
insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end)
select pg_temp.acct('f2'), 'home', 'ZAR', 'month', 9900, 'active', now() + interval '6 months', 1, now() + interval '6 months' - interval '1 month', now() + interval '6 months';
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A16 on a free plan: settings and readings kept', pg_temp.settings_kept('f1x') and pg_temp.settings_kept('f2x') and pg_temp.readings_left('f1x') = 5 and pg_temp.readings_left('f2x') = 5);
select pg_temp.as_user('f1');
select public.api_account_delete() \g /dev/null
select pg_temp.as_user('f2');
select public.api_account_delete() \g /dev/null
select pg_temp.nobody();
select pg_temp.ok('A16 ... its account and booked plan are gone', pg_temp.acct('f1') is null and pg_temp.acct('f2') is null
  and not exists (select 1 from billing.grants where reason = 'test') and not exists (select 1 from billing.subscriptions where started_at > now() and plan = 'home' and amount_minor = 9900));
select billing.delete_due() \g /dev/null
call private.history_delete_run();
select pg_temp.ok('A16 ... readings and settings gone', pg_temp.settings_gone('f1x') and pg_temp.settings_gone('f2x') and pg_temp.readings_left('f1x') = 0 and pg_temp.readings_left('f2x') = 0,
  pg_temp.left_of('f1x')::text || pg_temp.left_of('f2x')::text);

update public.app_config set value = 0 where key = 'LET_GO_ON';
select pg_temp.clean();
do $$
declare r record; f int; n int;
begin
  for r in select * from t_results order by n loop
    raise warning '%  %  (%)', case when r.pass then 'ok  ' else 'FAIL' end, r.label, r.detail;
  end loop;
  select count(*) filter (where not pass), count(*) into f, n from t_results;
  raise warning '% checks, % failed', n, f;
  if f > 0 then raise exception 'plant let go test failed'; end if;
end $$;
