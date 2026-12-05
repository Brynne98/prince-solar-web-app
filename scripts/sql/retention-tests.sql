-- SOLAR-757: error reports go before they are a year old, and a removed user's brand tokens go with
-- the user. Not in one transaction: the job commits, and the user is removed as Supabase's own role.
-- Its rows are removed at the end. Each check prints ok or FAIL. Run by scripts/retention-test.mjs.

set client_min_messages = warning;
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language plpgsql as $$
begin
  raise warning '% %', case when p_cond then 'ok ' else 'FAIL' end, p_label || case when p_cond then '' else coalesce(': ' || p_detail, '') end;
end $$;
create function pg_temp.left_errors() returns text language sql as $$
  select coalesce(string_agg(distinct page, ' '), '') from public.client_errors where app_version = 't757'
$$;
create procedure pg_temp.many() language sql as $$
  insert into public.client_errors (at, app_version, page, message)
  select now() - interval '2 years', 't757', 'a-many', 'x' from generate_series(1, 23)
$$;
\set QUIET on
\o /dev/null
delete from vault.secrets s where s.name like 't757 %'
   or s.id in (select l.refresh_secret_id from plants.logins l where l.username like 't757%@mock');
delete from auth.users where email like 't757-%@x.test';
delete from public.client_errors where app_version = 't757';

-- E1: the nightly job, exactly as pg_cron gets it, deletes what is over 364 days old and keeps the rest
insert into public.client_errors (at, app_version, page, message)
select now() - a, 't757', p, 'x' from (values
  (interval '3 years', 'a-old'), (interval '366 days', 'b-old'), (interval '364 days 1 hour', 'c-old'),
  (interval '363 days 23 hours', 'd-keep'), (interval '1 minute', 'e-keep')) v(a, p);
call pg_temp.many();
select coalesce(substring(pg_get_functiondef('private.schedule_jobs'::regproc)
                          from '\(''client-errors-trim'',\s*''[^'']+'',\s*\$c\$([^$]*)\$c\$'), '') as job \gset
select pg_temp.ok('E1 a scheduled job clears client_errors', :'job' <> '');
select case when :'job' = '' then 'select 1' else :'job' end as job \gset
:job ;
select pg_temp.ok('E1 rows over 364 days go, newer rows stay', pg_temp.left_errors() = 'd-keep e-keep', pg_temp.left_errors());

-- E2: more rows than one batch: all go in one run; a second run changes nothing; no browser role can run it
call pg_temp.many();
select to_regprocedure('private.client_errors_trim(integer)') is not null as has_trim \gset
\if :has_trim
  call private.client_errors_trim(7);
\endif
select pg_temp.ok('E2 four batches of 7: none left, newer rows stay', pg_temp.left_errors() = 'd-keep e-keep', pg_temp.left_errors());
\if :has_trim
  call private.client_errors_trim(7);
\endif
select pg_temp.ok('E2 a second run changes nothing', pg_temp.left_errors() = 'd-keep e-keep', pg_temp.left_errors());
select pg_temp.ok('E2 no browser role can run it', :'has_trim'::boolean
  and not has_function_privilege('anon', to_regprocedure('private.client_errors_trim(integer)'), 'execute')
  and not has_function_privilege('authenticated', to_regprocedure('private.client_errors_trim(integer)'), 'execute'));

-- V: a user is removed in the Supabase dashboard (its own role deletes the auth.users row)
insert into auth.users (id, email) values ('00000757-0000-4000-8000-000000000001', 't757-a@x.test'), ('00000757-0000-4000-8000-000000000002', 't757-b@x.test');
select plants.link_login(billing.account_of('00000757-0000-4000-8000-000000000001'), 'mock', 't757a@mock', '[]') as la \gset
select plants.link_login(billing.account_of('00000757-0000-4000-8000-000000000002'), 'mock', 't757b@mock', '[]') as lb \gset
select private.refresh_store(:'la', 'token-a'), private.refresh_store(:'lb', 'token-b');
select refresh_secret_id as sa from plants.logins where id = :'la' \gset
select refresh_secret_id as sb from plants.logins where id = :'lb' \gset
select vault.create_secret('x', 't757 not a login');
select pg_temp.ok('V1 two tokens before', (select count(*) = 2 from vault.secrets where id in (:'sa', :'sb')));
select current_user as me \gset
\c - supabase_auth_admin
delete from auth.users where id = '00000757-0000-4000-8000-000000000001';
\c - :me
set client_min_messages = warning;
create function pg_temp.ok(p_label text, p_cond boolean, p_detail text default null)
returns void language plpgsql as $$
begin
  raise warning '% %', case when p_cond then 'ok ' else 'FAIL' end, p_label || case when p_cond then '' else coalesce(': ' || p_detail, '') end;
end $$;
select pg_temp.ok('V1 the login is gone', not exists (select 1 from plants.logins where id = :'la'));
select pg_temp.ok('V1 its token is gone from the vault', not exists (select 1 from vault.secrets where id = :'sa'));
select pg_temp.ok('V1 another user''s token stays', exists (select 1 from vault.secrets where id = :'sb'));
select pg_temp.ok('V1 a secret that is no login''s stays', exists (select 1 from vault.secrets where name = 't757 not a login'));

-- V2: a token two logins hold stays until the last of them goes
begin;
insert into plants.logins (id, account, user_id, brand, username, refresh_secret_id)
select '00000757-0000-4000-8000-0000000000cc', account, user_id, brand, 't757c@mock', refresh_secret_id from plants.logins where id = :'lb';
delete from plants.logins where id = '00000757-0000-4000-8000-0000000000cc';
select pg_temp.ok('V2 a token another login holds stays', exists (select 1 from vault.secrets where id = :'sb'));
-- V3: the same token on two logins removed together with the user
insert into plants.logins (id, account, user_id, brand, username, refresh_secret_id)
select '00000757-0000-4000-8000-0000000000cc', account, user_id, brand, 't757c@mock', refresh_secret_id from plants.logins where id = :'lb';
delete from auth.users where id = '00000757-0000-4000-8000-000000000002';
select pg_temp.ok('V3 ... and goes with the last of them', not exists (select 1 from vault.secrets where id = :'sb'));
rollback;

-- V4: the app's own three paths still clear it: a login removed, an account deleted, a login turned off
begin;
select plants.remove_login((select account from plants.logins where id = :'lb'), :'lb');
select pg_temp.ok('V4 remove a login', not exists (select 1 from vault.secrets where id = :'sb'));
rollback;
begin;
select set_config('request.jwt.claims', '{"sub":"00000757-0000-4000-8000-000000000002"}', true);
select public.api_account_delete();
select pg_temp.ok('V4 delete the account', not exists (select 1 from vault.secrets where id = :'sb')
                                       and not exists (select 1 from auth.users where email = 't757-b@x.test'));
rollback;
begin;
select public.account_disable(:'lb');
select pg_temp.ok('V4 turn a login off', not exists (select 1 from vault.secrets where id = :'sb'));
rollback;
select pg_temp.ok('V5 no browser role can run the trigger function', to_regprocedure('plants.login_secret_clear()') is not null
  and not has_function_privilege('anon', to_regprocedure('plants.login_secret_clear()'), 'execute')
  and not has_function_privilege('authenticated', to_regprocedure('plants.login_secret_clear()'), 'execute'));

-- R1 (SOLAR-794): messages finished over 364 days ago go with their outbox rows; a queued one, newer
-- ones, config changes under a year and gap marks under 90 days stay
insert into public.email_queue (to_email, kind, key, status, created_at) values
  ('t794@x.test', 't794', 't794-old', 'sent', now() - interval '400 days'),
  ('t794@x.test', 't794', 't794-queued', 'queued', now() - interval '400 days'),
  ('t794@x.test', 't794', 't794-new', 'sent', now() - interval '10 days');
insert into msg.outbox (event_id, channel, lane, kind, dedupe_key, expires_at, status, done_at)
select q.id, 'email', 'bulk', 't794', 't794-ob-' || q.key, now(), 'sent', q.created_at from public.email_queue q where q.kind = 't794';
insert into public.config_changes (plant_id, field, changed_at) values (-794, 't794-old', now() - interval '400 days'), (-794, 't794-new', now() - interval '10 days');
select set_config('billing.guarded', 'on', false);   -- a made-up plant, past the row guard
insert into private.gaps (plant_id, from_ts, to_ts) values
  (-794, extract(epoch from now() - interval '100 days')::bigint, extract(epoch from now() - interval '99 days')::bigint),
  (-794, extract(epoch from now() - interval '2 days')::bigint, extract(epoch from now() - interval '1 day')::bigint);
select set_config('billing.guarded', 'off', false);
select coalesce(substring(pg_get_functiondef('private.schedule_jobs'::regproc)
                          from '\(''retention-trim'',\s*''[^'']+'',\s*\$c\$([^$]*)\$c\$'), '') as rjob \gset
select pg_temp.ok('R1 a scheduled job trims the message, change and gap tables', :'rjob' <> '');
select case when :'rjob' = '' then 'select 1' else :'rjob' end as rjob \gset
:rjob ;
select pg_temp.ok('R1 old finished messages and their outbox rows go, the rest stay',
  (select string_agg(key, ' ' order by key) from public.email_queue where kind = 't794') = 't794-new t794-queued'
  and (select count(*) from msg.outbox where kind = 't794') = 2,
  (select string_agg(key, ' ' order by key) from public.email_queue where kind = 't794'));
select pg_temp.ok('R1 config changes over a year go', (select string_agg(field, ' ') from public.config_changes where plant_id = -794) = 't794-new');
select pg_temp.ok('R1 gap marks over 90 days go', (select count(*) from private.gaps where plant_id = -794) = 1);
select pg_temp.ok('R1 no browser role can run it', not has_function_privilege('authenticated', to_regprocedure('private.retention_trim()'), 'execute')
  and not has_function_privilege('anon', to_regprocedure('private.retention_trim()'), 'execute'));
delete from public.email_queue where kind = 't794';
delete from public.config_changes where plant_id = -794;
delete from private.gaps where plant_id = -794;

delete from vault.secrets s where s.id = :'sb' or s.name like 't757 %' or s.id = :'sa';
delete from auth.users where email like 't757-%@x.test';
delete from public.client_errors where app_version = 't757';
do $$ begin raise warning 'ok  end of checks'; end $$;
