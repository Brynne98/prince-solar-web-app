-- SOLAR-768 sign-up links: run by scripts/plan-link-test.mjs in one transaction, rolled back.
create temp table t_results (n serial, label text, pass boolean, detail text);
grant all on t_results to anon, authenticated; grant all on sequence t_results_n_seq to anon, authenticated;
create function pg_temp.eq(l text, got text, want text) returns void language sql as $$
  insert into t_results (label, pass, detail) values (l, got is not distinct from want, format('got %s, want %s', coalesce(got, 'null'), coalesce(want, 'null'))) $$;
create function pg_temp.ok(l text, c boolean) returns void language sql as $$
  insert into t_results (label, pass) values (l, coalesce(c, false)) $$;
create function pg_temp.fails(l text, q text, want text) returns void language plpgsql as $$
begin
  begin execute q; exception when others then
    insert into t_results (label, pass, detail) values (l, sqlstate || ' ' || sqlerrm = want or sqlerrm = want, sqlstate || ' ' || sqlerrm); return;
  end;
  insert into t_results (label, pass, detail) values (l, false, 'no error');
end $$;
-- who the calls come from
create function pg_temp.as_user(u uuid) returns void language sql as $$
  select set_config('request.jwt.claims', case when u is null then '' else jsonb_build_object('sub', u, 'role', 'authenticated')::text end, true) $$;
create function pg_temp.person(n text) returns uuid language plpgsql as $$
declare u uuid := gen_random_uuid();
begin insert into auth.users (id, email, created_at, email_confirmed_at) values (u, n || '@links.test', now(), now()); return u; end $$;
create function pg_temp.acct(u uuid) returns uuid language sql as $$ select billing.account_of(u) $$;
create function pg_temp.linkup(u uuid, n text, ids bigint[]) returns void language sql as $$
  select plants.link_login(billing.account_of(u), 'sunsynk', n, (select jsonb_agg(jsonb_build_object('id', x, 'name', 'P' || x)) from unnest(ids) x)) $$;
create temp table who (n text primary key, u uuid);
insert into who select n, pg_temp.person('pl-' || n) from unnest(array['admin', 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'm', 'n', 'o', 'p', 'q']) n;
insert into private.admins (user_id) select u from who where n = 'admin';
create function pg_temp.u(p text) returns uuid language sql as $$ select u from who where n = p $$;
-- an admin makes one; its token
create function pg_temp.make(p_plan text default 'family', p_months int default 6, p_days int default 7) returns text language plpgsql as $$
declare t text;
begin
  perform pg_temp.as_user(pg_temp.u('admin'));
  t := split_part(public.admin_link_make(gen_random_uuid(), 'Test person', p_plan, p_months, p_days)->'links'->0->>'url', '#plan=', 2);
  return t;
end $$;
create function pg_temp.claim(p text, t text) returns text language plpgsql as $$
begin perform pg_temp.as_user(pg_temp.u(p)); return public.api_plan_link_claim(t, pg_temp.u(p))->>'result'; end $$;
create function pg_temp.lid(t text) returns uuid language sql as $$ select id from billing.plan_links where token_hash = extensions.digest(t, 'sha256') $$;
create function pg_temp.row1(t text) returns jsonb language plpgsql as $$
begin perform pg_temp.as_user(pg_temp.u('admin'));
  return (select x from jsonb_array_elements(public.admin_links()->'links') x where x->>'id' = pg_temp.lid(t)::text); end $$;
create function pg_temp.state(p text) returns jsonb language plpgsql as $$
begin perform pg_temp.as_user(pg_temp.u(p)); return public.api_account_state(); end $$;

-- 1. the gate: not an admin, signed out, by role
do $$
declare f text; id uuid := gen_random_uuid();
begin
  foreach f in array array['public.admin_links()', format('public.admin_link_make(%L, ''x'', ''home'', 6, 7)', id),
                           format('public.admin_link_copy(%L)', id), format('public.admin_link_cancel(%L)', id)] loop
    perform pg_temp.as_user(pg_temp.u('a'));
    perform pg_temp.fails('1 not an admin: ' || f, 'select ' || f, '42501 not allowed');
    perform pg_temp.as_user(null);
    perform pg_temp.fails('1 nobody: ' || f, 'select ' || f, '42501 not allowed');
    perform pg_temp.ok('1 anon has no right to ' || f, not has_function_privilege('anon', (select p.oid from pg_proc p where p.proname = split_part(split_part(f, '.', 2), '(', 1)), 'execute'));
  end loop;
  perform pg_temp.fails('1 a claim signed out', 'select public.api_plan_link_claim(''x'', null)', '42501 sign in first');
  perform pg_temp.ok('1 anon may not claim', not has_function_privilege('anon', 'public.api_plan_link_claim(text, uuid)', 'execute'));
  perform pg_temp.ok('1 anon may read one link', has_function_privilege('anon', 'public.api_plan_link(text)', 'execute'));
  perform pg_temp.ok('1 no one reaches the tables', not exists (
    select 1 from unnest(array['anon', 'authenticated', 'service_role']) r, unnest(array['billing.plan_links', 'private.admin_actions', 'private.plan_link_misses']) t,
                  unnest(array['select', 'insert', 'update', 'delete', 'truncate']) pr where has_table_privilege(r, t, pr)));
  perform pg_temp.ok('1 no one reaches the inner functions', not exists (
    select 1 from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace, unnest(array['anon', 'authenticated', 'service_role']) r
     where (ns.nspname = 'billing' and p.proname like 'plan\_link%' or p.proname in ('admin_note', 'ever_paid')) and has_function_privilege(r, p.oid, 'execute')));
end $$;

-- 2. make: values, the same id twice, copy, what is kept
do $$
declare link uuid := gen_random_uuid(); one jsonb; two jsonb; tok text;
begin
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform pg_temp.fails('2 no id', 'select public.admin_link_make(null, ''x'', ''home'', 6, 7)', 'bad_id');
  perform pg_temp.fails('2 no name', format('select public.admin_link_make(%L, ''  '', ''home'', 6, 7)', link), 'bad_name');
  perform pg_temp.fails('2 a long name', format('select public.admin_link_make(%L, repeat(''x'', 81), ''home'', 6, 7)', link), 'bad_name');
  perform pg_temp.fails('2 a plan', format('select public.admin_link_make(%L, ''x'', ''free'', 6, 7)', link), 'bad_plan');
  perform pg_temp.fails('2 months', format('select public.admin_link_make(%L, ''x'', ''home'', 7, 7)', link), 'bad_months');
  perform pg_temp.fails('2 no months', format('select public.admin_link_make(%L, ''x'', ''home'', null, 7)', link), 'bad_months');
  perform pg_temp.fails('2 days', format('select public.admin_link_make(%L, ''x'', ''home'', 6, 8)', link), 'bad_days');
  one := public.admin_link_make(link, ' Sam Nel ', 'home', 12, 30);
  perform pg_temp.eq('2 one link', jsonb_array_length(one->'links')::text, '1');
  one := one->'links'->0;
  perform pg_temp.eq('2 its values', concat_ws(' ', one->>'name', one->>'plan', one->>'places', one->>'months', one->>'days', one->>'status', one->>'created_by'), 'Sam Nel home 2 12 30 open pl-admin@links.test');
  perform pg_temp.eq('2 works 30 days', one->>'expires_at', to_jsonb(now() + interval '30 days')#>>'{}');
  perform pg_temp.ok('2 the link', one->>'url' ~ '^https://app\.princesolarhub\.co\.za/\?signup#plan=[A-Za-z0-9_-]{43}$');
  tok := split_part(one->>'url', '#plan=', 2);
  two := public.admin_link_make(link, 'Sam Nel', 'home', 12, 30)->'links'->0;
  perform pg_temp.eq('2 the same id again: the same link', two->>'url', one->>'url');
  perform pg_temp.fails('2 the same id, other values', format('select public.admin_link_make(%L, ''Sam Nel'', ''family'', 12, 30)', link), 'bad_id');
  perform pg_temp.eq('2 copy: the same link', public.admin_link_copy(link)->'links'->0->>'url', one->>'url');
  perform pg_temp.ok('2 the list has no link in it', pg_temp.row1(tok) ? 'url' and pg_temp.row1(tok)->>'url' is null);
  perform pg_temp.fails('2 copy: no such link', format('select public.admin_link_copy(%L)', gen_random_uuid()), 'no_link');
  perform pg_temp.fails('2 a bad status', 'select public.admin_links(''x'')', 'bad_status');
  perform pg_temp.ok('2 the token is nowhere in the row', position(tok in (select l::text from billing.plan_links l where l.id = pg_temp.lid(tok))) = 0);
  perform pg_temp.eq('2 recorded: once made, once copied', (select string_agg(action || ':' || (actor = pg_temp.u('admin')), ',' order by x.id) from private.admin_actions x where target = link), 'link_make:true,link_copy:true');
  perform pg_temp.ok('2 no name or token in the record', not exists (select 1 from private.admin_actions x where x::text like '%Sam%' or position(tok in x::text) > 0));
  perform pg_temp.fails('2 the record stays: update', 'update private.admin_actions set action = ''x''', '42501 admin actions are only added');
  perform pg_temp.fails('2 the record stays: delete', 'delete from private.admin_actions', '42501 admin actions are only added');
  perform pg_temp.fails('2 the record stays: truncate', 'truncate private.admin_actions', '42501 admin actions are only added');
  perform pg_temp.as_user(null);
  perform pg_temp.eq('2 read signed out', (public.api_plan_link(tok) - 'expires_at')::text, '{"mine": null, "plan": "home", "months": 12, "places": 2, "status": "open", "plan_name": "Home"}');
  perform pg_temp.eq('2 read: the row id is not a token', public.api_plan_link(link::text)->>'status', 'unknown');
  perform pg_temp.eq('2 read: the stored hash is not a token', public.api_plan_link((select translate(encode(token_hash, 'base64'), '+/=', '-_') from billing.plan_links l where l.id = pg_temp.lid(tok)))::text, '{"status": "unknown"}');
  perform pg_temp.eq('2 read: null', public.api_plan_link(null)->>'status', 'unknown');
  -- the rights a real caller has
  set local role anon;
  two := public.api_plan_link(tok);
  reset role;
  perform pg_temp.eq('2 read as anon', two->>'status', 'open');
end $$;

-- 3. a new sign-up: claimed, waits, starts with the inverter (no free week), ends 6 months on
do $$
declare t text := pg_temp.make(); acc uuid := pg_temp.acct(pg_temp.u('a')); s jsonb;
begin
  update auth.users set raw_user_meta_data = jsonb_build_object('plan_link', t, 'x', 1) where id = pg_temp.u('a');
  perform pg_temp.as_user(pg_temp.u('a'));
  set local role authenticated;
  s := public.api_plan_link_claim(t, auth.uid());
  reset role;
  perform pg_temp.eq('3 an inverter by the end of the 30th day', s->>'by', to_jsonb(((date_trunc('day', (now() + interval '30 days') at time zone 'Africa/Johannesburg') + interval '1 day') at time zone 'Africa/Johannesburg') - interval '1 second')#>>'{}');
  perform pg_temp.eq('3 claimed', (s - 'by' - 'time_zone')::text, '{"plan": "family", "months": 6, "places": 5, "result": "claimed", "ends_at": null, "started": false, "plan_name": "Family"}');
  perform pg_temp.eq('3 the token is off the user', (select raw_user_meta_data::text from auth.users where id = pg_temp.u('a')), '{"x": 1}');
  perform pg_temp.eq('3 waiting, until when', (pg_temp.state('a')->'plan_link'->>'by')::timestamptz::text, (select link_by::text from billing.plan_links where id = pg_temp.lid(t)));
  -- the link's own time is for claiming only
  update billing.plan_links set created_at = now() - interval '20 days', expires_at = now() - interval '13 days' where id = pg_temp.lid(t);
  perform pg_temp.eq('3 waiting', ((pg_temp.state('a')->'plan_link') - 'by')::text, '{"plan": "family", "months": 6, "places": 5, "plan_name": "Family"}');
  perform pg_temp.eq('3 no plan yet', pg_temp.state('a')->>'state', 'none');
  perform pg_temp.eq('3 admin: used, waiting', concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'stage', pg_temp.row1(t)->>'used_by', pg_temp.row1(t)->>'can_cancel', pg_temp.row1(t)->>'can_copy'), 'used waiting pl-a@links.test true false');
  perform pg_temp.eq('3 again: yours', pg_temp.claim('a', t), 'yours');
  perform pg_temp.eq('3 someone else: used', pg_temp.claim('b', t), 'used');
  perform pg_temp.fails('3 a used link is not copied', format('select public.admin_link_copy(%L) from (select pg_temp.as_user(pg_temp.u(''admin''))) x', pg_temp.lid(t)), 'not_open');
  -- a login that lists nothing yet: still waiting
  perform pg_temp.linkup(pg_temp.u('a'), 'pl-a@mail.test', '{}');
  perform pg_temp.eq('3 a login with no plant: waiting', pg_temp.row1(t)->>'stage', 'waiting');
  perform pg_temp.linkup(pg_temp.u('a'), 'pl-a@mail.test', '{991000001}');
  s := pg_temp.state('a');
  perform pg_temp.eq('3 started', concat_ws(' ', s->>'state', s->>'places', coalesce(s->>'trial_ends_at', 'no week'), coalesce(s->>'plan_link', 'none waiting')), 'active 5 no week none waiting');
  perform pg_temp.eq('3 the plan is billing''s own grant', (select concat_ws(' ', places, reason, starts_at = now(), ends_at = billing.given_end(acc, 6)) from billing.grants where account = acc), '5 sign-up link t t');
  perform pg_temp.eq('3 logged', (select string_agg(kind || ':' || actor, ',' order by id) from billing.account_events where account = acc and kind in ('plan_link_claim', 'given_plan_give')), 'plan_link_claim:owner,given_plan_give:plan_link');
  perform pg_temp.eq('3 admin: running, its dates', concat_ws(' ', pg_temp.row1(t)->>'stage', pg_temp.row1(t)->>'can_cancel', (pg_temp.row1(t)->>'ends_at')::timestamptz = billing.given_end(acc, 6)), 'running false t');
  perform pg_temp.fails('3 a started one is not cancelled', format('select public.admin_link_cancel(%L)', pg_temp.lid(t)), 'started');
  perform pg_temp.as_user(pg_temp.u('a'));
  perform billing.set_chosen_plants(acc, array(select billing.linked_plants(acc)));
  perform pg_temp.eq('3 plants chosen, no free week', (select concat_ws(' ', trial_started_at is null) from billing.accounts where id = acc), 't');
  -- extended: the admin's date follows; ended: the stage
  perform billing.given_plan(acc, 'extend', now() + interval '12 months', p_dry => false, p_at => now() + interval '1 minute');
  perform pg_temp.eq('3 extended', ((pg_temp.row1(t)->>'ends_at')::timestamptz = now() + interval '12 months')::text, 'true');
  update billing.grants set starts_at = now() - interval '9 months', ends_at = now() - interval '1 day' where account = acc;
  perform pg_temp.eq('3 ended', pg_temp.row1(t)->>'stage', 'ended');
  -- and a later link works again for them: never paid
  perform pg_temp.eq('3 a second link after the first ended', pg_temp.claim('a', pg_temp.make('home', 6)), 'claimed');
  perform pg_temp.eq('3 it starts at once: an inverter is linked', pg_temp.state('a')->>'places', '2');
end $$;

-- 4. used, cancelled, expired, unknown; tries
do $$
declare t text := pg_temp.make(); x text := pg_temp.make(); w text; i int;
begin
  perform public.admin_link_cancel(pg_temp.lid(t));
  perform pg_temp.eq('4 cancelled: read', public.api_plan_link(t)->>'status', 'cancelled');
  perform pg_temp.eq('4 cancelled: claim', pg_temp.claim('c', t), 'cancelled');
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform public.admin_link_cancel(pg_temp.lid(t));
  perform pg_temp.eq('4 cancelled twice: recorded once', (select count(*)::text from private.admin_actions where target = pg_temp.lid(t) and action = 'link_cancel'), '1');
  perform pg_temp.eq('4 who and why', concat_ws(' ', pg_temp.row1(t)->>'cancelled_by', pg_temp.row1(t)->>'cancel_reason'), 'pl-admin@links.test admin');
  update billing.plan_links set created_at = now() - interval '8 days', expires_at = now() where id = pg_temp.lid(x);
  perform pg_temp.eq('4 expired: read', public.api_plan_link(x)->>'status', 'expired');
  perform pg_temp.eq('4 expired: claim', pg_temp.claim('c', x), 'expired');
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform pg_temp.fails('4 expired: not cancelled', format('select public.admin_link_cancel(%L)', pg_temp.lid(x)), 'expired');
  perform pg_temp.fails('4 expired: not copied', format('select public.admin_link_copy(%L)', pg_temp.lid(x)), 'not_open');
  perform pg_temp.ok('4 the list by status', (select bool_and(v->>'status' = 'expired') and count(*) = 1 from jsonb_array_elements(public.admin_links('expired')->'links') v));
  -- waiting, then cancelled: the account is as it was
  w := pg_temp.make();
  perform pg_temp.eq('4 claimed', pg_temp.claim('c', w), 'claimed');
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform public.admin_link_cancel(pg_temp.lid(w));
  perform pg_temp.eq('4 a waiting one cancelled: gone from the owner', coalesce(pg_temp.state('c')->>'plan_link', 'gone'), 'gone');
  perform pg_temp.eq('4 opened again: cancelled', pg_temp.claim('c', w), 'cancelled');
  perform pg_temp.linkup(pg_temp.u('c'), 'pl-c@mail.test', '{991000003}');
  perform pg_temp.eq('4 an inverter linked after: no plan', (select count(*)::text from billing.grants where account = pg_temp.acct(pg_temp.u('c'))), '0');
  -- ten wrong tries an hour, theirs only
  for i in 1..10 loop perform pg_temp.eq('4 wrong try ' || i, pg_temp.claim('d', case when i % 2 = 0 then repeat('A', 43) else 'nonsense' end), 'unknown'); end loop;
  w := pg_temp.make();
  perform pg_temp.eq('4 then a good one too', pg_temp.claim('d', w), 'too_many_tries');
  perform pg_temp.eq('4 not for someone else', pg_temp.claim('e', w), 'claimed');
  update private.plan_link_misses set at = at - interval '2 hours';
  perform pg_temp.eq('4 an hour on: answered again', pg_temp.claim('d', w), 'used');
end $$;

-- 5. accounts that may not, and the link is not spent
do $$
declare t text := pg_temp.make('home'); acc uuid; inv uuid; pr billing.prices;
begin
  -- pays now
  acc := pg_temp.acct(pg_temp.u('f'));
  select * into pr from billing.prices where plan = 'home' and interval = 'month' and offer is null and active_until is null;
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end)
  values (acc, pr.id, 'home', 'ZAR', 'month', 9900, 'active', now() - interval '1 day', 1, now() - interval '1 day', now() + interval '29 days');
  perform pg_temp.eq('5 pays now', pg_temp.claim('f', t), 'paid');
  -- paid once, ended long ago
  update billing.subscriptions set status = 'ended', ended_at = now() - interval '1 hour' where account = acc;
  perform pg_temp.eq('5 paid before', pg_temp.claim('f', t), 'paid');
  -- a first charge after a free plan, refused and ended: never paid
  acc := pg_temp.acct(pg_temp.u('g'));
  insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end, ended_at)
  values (acc, pr.id, 'home', 'ZAR', 'month', 9900, 'ended', now() - interval '40 days', 1, now() - interval '50 days', now() - interval '40 days', now() - interval '20 days');
  perform pg_temp.ok('5 a refused first charge is not paying', not billing.ever_paid(acc));
  insert into billing.invoices (account, kind, status, amount_minor, currency, created_at, paid_at) values (acc, 'card_check', 'paid', 100, 'ZAR', now(), now());
  perform pg_temp.ok('5 a card check is not paying', not billing.ever_paid(acc));
  -- a plan of ours already: running, and one with no end
  acc := pg_temp.acct(pg_temp.u('h'));
  perform billing.given_plan(acc, 'give', now() + interval '6 months', p_dry => false);
  perform pg_temp.eq('5 has a given plan', pg_temp.claim('h', t), 'has_plan');
  update billing.grants set ends_at = null where account = acc;
  perform pg_temp.eq('5 has one with no end', pg_temp.claim('h', t), 'has_plan');
  -- another link waiting
  perform pg_temp.eq('5 claims one', pg_temp.claim('i', pg_temp.make()), 'claimed');
  perform pg_temp.eq('5 a second link: not spent', pg_temp.claim('i', t), 'has_link');
  -- a payment in flight
  acc := pg_temp.acct(pg_temp.u('j'));
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  perform pg_temp.eq('5 a payment in flight', pg_temp.claim('j', t), 'payment_open');
  perform pg_temp.as_user(pg_temp.u('j'));
  perform pg_temp.eq('5 a payment in flight: not their own link (SOLAR-777)', public.api_plan_link_claim(t, pg_temp.u('j'))->>'mine', 'false');
  -- more plants chosen than the plan has
  acc := pg_temp.acct(pg_temp.u('k'));
  perform pg_temp.linkup(pg_temp.u('k'), 'pl-k@mail.test', '{991000011,991000012,991000013}');
  perform billing.set_chosen_plants(acc, array(select billing.linked_plants(acc)));
  perform pg_temp.eq('5 the link is still open', public.api_plan_link(t)->>'status', 'open');
  -- in the free week: a Family link starts at once
  perform pg_temp.eq('5 in the free week', pg_temp.claim('k', t), 'claimed');
  perform pg_temp.eq('5 started', concat_ws(' ', pg_temp.state('k')->>'state', pg_temp.state('k')->>'places', pg_temp.state('k')->>'chosen', pg_temp.state('k')->>'must_choose'), 'active 2 3 true');
end $$;

-- 6. the week over, the login removed: the link still lets them link; another owner's plant; a deleted account
do $$
declare t text := pg_temp.make('home'); acc uuid := pg_temp.acct(pg_temp.u('m')); s jsonb;
begin
  update billing.accounts set trial_started_at = now() - interval '20 days', trial_ends_at = now() - interval '13 days' where id = acc;
  perform pg_temp.eq('6 the week is over', concat_ws(' ', pg_temp.state('m')->>'state', pg_temp.state('m')->>'may_add_login'), 'ended false');
  perform pg_temp.fails('6 no login without a plan', 'select pg_temp.linkup(pg_temp.u(''m''), ''pl-m@mail.test'', ''{991000021}'')', 'no login can be added without a plan');
  perform pg_temp.eq('6 claimed', pg_temp.claim('m', t), 'claimed');
  perform pg_temp.eq('6 may link one now', pg_temp.state('m')->>'may_add_login', 'true');
  -- the plant another account reads, its free week used there
  perform pg_temp.linkup(pg_temp.u('n'), 'pl-n@mail.test', '{991000021}');
  perform billing.set_chosen_plants(pg_temp.acct(pg_temp.u('n')), array(select billing.linked_plants(pg_temp.acct(pg_temp.u('n')))));
  perform pg_temp.linkup(pg_temp.u('m'), 'pl-m@mail.test', '{991000021}');
  s := pg_temp.state('m');
  perform pg_temp.eq('6 a shared plant: the plan is theirs', concat_ws(' ', s->>'state', s->>'places'), 'active 2');
  perform pg_temp.eq('6 the other owner is as before', pg_temp.state('n')->>'state', 'trialing');
  perform billing.set_chosen_plants(acc, array(select billing.linked_plants(acc)));
  perform pg_temp.eq('6 and it is read for both', pg_temp.state('m')->>'chosen', '1');
  -- paid between claiming and linking
  t := pg_temp.make();
  perform pg_temp.eq('6 claimed, not linked', pg_temp.claim('o', t), 'claimed');
  insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end)
  values (pg_temp.acct(pg_temp.u('o')), 'home', 'ZAR', 'month', 9900, 'active', now(), 1, now(), now() + interval '30 days');
  perform pg_temp.linkup(pg_temp.u('o'), 'pl-o@mail.test', '{991000031}');
  perform pg_temp.eq('6 paid first: nothing given', (select count(*)::text from billing.grants where account = pg_temp.acct(pg_temp.u('o'))), '0');
  perform pg_temp.eq('6 admin: cancelled, paid', concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'cancel_reason', pg_temp.row1(t)->>'used_by'), 'cancelled paid pl-o@links.test');
  -- a payment in flight when they link: linked all the same, started on a later open
  t := pg_temp.make();
  perform pg_temp.eq('6 claimed 2', pg_temp.claim('p', t), 'claimed');
  acc := pg_temp.acct(pg_temp.u('p'));
  perform billing.begin_attempt((billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid, 'card_page');
  perform pg_temp.linkup(pg_temp.u('p'), 'pl-p@mail.test', '{991000041}');
  perform pg_temp.eq('6 in flight: waits, says why', concat_ws(' ', pg_temp.row1(t)->>'stage', pg_temp.row1(t)->>'why_waiting'), 'waiting a payment is in progress');
  update billing.payment_attempts pa set status = 'failed' from billing.invoices i where i.id = pa.invoice and i.account = acc;
  perform pg_temp.eq('6 starts when the app is opened', concat_ws(' ', pg_temp.state('p')->>'state', pg_temp.state('p')->>'places'), 'active 5');
  -- claimed, then the account is deleted: never open again, the name gone
  t := pg_temp.make();
  perform pg_temp.eq('6 claimed 3', pg_temp.claim('q', t), 'claimed');
  perform pg_temp.as_user(pg_temp.u('q'));
  perform public.api_account_delete();
  perform pg_temp.eq('6 deleted', concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'stage', coalesce(pg_temp.row1(t)->>'name', 'no name'), coalesce(pg_temp.row1(t)->>'used_by', 'nobody')), 'used deleted no name nobody');
  perform pg_temp.eq('6 nobody else can use it', pg_temp.claim('e', t), 'used');
  perform pg_temp.fails('6 nor cancel it', format('select public.admin_link_cancel(%L) from (select pg_temp.as_user(pg_temp.u(''admin''))) x', pg_temp.lid(t)), 'started');
end $$;

-- 7b. review: paid by a bill or an old reference only; ended with more plants than the link; a share; a choice made first; chosen plants
do $$
declare t text; acc uuid; sh uuid; su uuid; s jsonb; w text;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['r', 's', 't', 'v', 'w', 'x', 'y']) n;
  t := pg_temp.make('home');
  insert into billing.invoices (account, kind, status, plan, amount_minor, currency, created_at, paid_at)
  values (pg_temp.acct(pg_temp.u('r')), 'purchase', 'paid', 'home', 9900, 'ZAR', now(), now());
  perform pg_temp.eq('7b a paid bill only', pg_temp.claim('r', t), 'paid');
  insert into billing.old_references (reference, account, status, settled_at, kind, plan, interval, amount_minor, channel)
  values ('pl-old-1', pg_temp.acct(pg_temp.u('s')), 'paid', now() - interval '1 year', 'purchase', 'home', 'month', 9900, 'card_page'),
         ('pl-old-2', pg_temp.acct(pg_temp.u('t')), 'paid', now() - interval '1 year', 'card_check', null, 'month', 100, 'card_page');
  perform pg_temp.eq('7b an old payment only', pg_temp.claim('s', t), 'paid');
  perform pg_temp.ok('7b an old card check is not paying', not billing.ever_paid(pg_temp.acct(pg_temp.u('t'))));
  -- the week over with three chosen, a Home link: given, asked to choose
  acc := pg_temp.acct(pg_temp.u('v'));
  perform pg_temp.linkup(pg_temp.u('v'), 'pl-v@mail.test', '{991000051,991000052,991000053}');
  perform billing.set_chosen_plants(acc, array(select billing.linked_plants(acc)));
  update billing.accounts set trial_started_at = now() - interval '20 days', trial_ends_at = now() - interval '13 days' where id = acc;
  perform pg_temp.eq('7b ended, three chosen', pg_temp.claim('v', t), 'claimed');
  s := pg_temp.state('v');
  perform pg_temp.eq('7b must choose, nothing lost', concat_ws(' ', s->>'state', s->>'places', s->>'chosen', s->>'must_choose'), 'active 2 3 true');
  -- a plant chosen with no route, then linking: the link starts it only once the app reads the account
  t := pg_temp.make();
  acc := pg_temp.acct(pg_temp.u('w'));
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000061'), now() - interval '1 day');
  perform pg_temp.eq('7b claimed', pg_temp.claim('w', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('w'), 'pl-w@mail.test', '{991000062}');
  perform pg_temp.eq('7b not inside the link', pg_temp.row1(t)->>'stage', 'waiting');
  perform pg_temp.eq('7b on the next read', concat_ws(' ', pg_temp.state('w')->>'state', pg_temp.row1(t)->>'stage'), 'active running');
  -- a shared plant claimed starts it
  select id into sh from plants.logins where kind = 'share' and brand = 'sunsynk';
  if sh is null then
    su := pg_temp.person('pl-share');
    insert into plants.logins (user_id, brand, username, status, kind) values (su, 'sunsynk', 'pl-share', 'ok', 'share') returning id into sh;
  end if;
  t := pg_temp.make();
  perform pg_temp.eq('7b share: claimed', pg_temp.claim('x', t), 'claimed');
  perform public.share_claim_any(pg_temp.u('x'), sh, '991000071', 'Shared');
  perform pg_temp.eq('7b a shared plant starts it', pg_temp.row1(t)->>'stage', 'running');
  -- a plant found later by a poll, plants chosen before the account is read: the plan, not the week
  t := pg_temp.make();
  perform pg_temp.eq('7b poll: claimed', pg_temp.claim('y', t), 'claimed');
  acc := pg_temp.acct(pg_temp.u('y'));
  perform pg_temp.linkup(pg_temp.u('y'), 'pl-y@mail.test', '{}');
  perform plants.list_seen((select id from plants.logins where account = acc), '[{"id":991000081,"name":"P"}]');
  perform pg_temp.as_user(pg_temp.u('y'));
  perform public.api_choose_plants(array(select billing.linked_plants(acc)));
  perform pg_temp.eq('7b no free week', (select concat_ws(' ', trial_started_at is null, (select count(*) from billing.grants where account = acc)) from billing.accounts where id = acc), 't 1');
end $$;

-- 7c. names on links nobody used go after 90 days; the read says what the signed-in account may do
do $$
declare t text; c text; o text; k text;
begin
  insert into private.jobs_lease (until) select now() + interval '1 hour' where not exists (select 1 from private.jobs_lease);
  update private.jobs_lease set until = now() + interval '1 hour';
  t := pg_temp.make(); c := pg_temp.make(); o := pg_temp.make(); k := pg_temp.make();
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform public.admin_link_cancel(pg_temp.lid(c));
  perform pg_temp.eq('7c trim now: none', billing.plan_link_names_trim(now() + interval '89 days')::text, '0');
  update billing.plan_links set expires_at = now() - interval '91 days', created_at = now() - interval '98 days' where id = pg_temp.lid(t);
  update billing.plan_links set cancelled_at = now() - interval '91 days' where id = pg_temp.lid(c);
  perform pg_temp.eq('7c claimed', pg_temp.claim('b', k), 'claimed');
  update private.jobs_lease set until = now() - interval '1 hour';
  perform pg_temp.eq('7c a restored copy: none', billing.plan_link_names_trim()::text, '0');
  update private.jobs_lease set until = now() + interval '1 hour';
  perform pg_temp.eq('7c expired and cancelled', billing.plan_link_names_trim()::text, '2');
  perform pg_temp.eq('7c the others keep theirs', (select string_agg(coalesce(l.name, 'none'), ',' order by array_position(array[t, c, o, k], x)) from unnest(array[t, c, o, k]) x join billing.plan_links l on l.id = pg_temp.lid(x)), 'none,none,Test person,Test person');
  perform pg_temp.as_user(pg_temp.u('f'));
  perform pg_temp.eq('7c read by a payer', public.api_plan_link(o)->>'mine', 'paid');
  perform pg_temp.as_user(pg_temp.u('b'));
  perform pg_temp.eq('7c read by its own', public.api_plan_link(k)->>'mine', 'yours');
  perform pg_temp.eq('7c read by one with a link', public.api_plan_link(o)->>'mine', 'has_link');
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform pg_temp.eq('7c read by one who may', coalesce(public.api_plan_link(o)->>'mine', 'null'), 'null');
end $$;

-- 7d. claimed, no inverter by the end: nothing given, told once, free for another link
do $$
declare t text; acc uuid; s jsonb; w text; z text;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['la', 'lb', 'lc']) n;
  acc := pg_temp.acct(pg_temp.u('la'));
  t := pg_temp.make();
  perform pg_temp.eq('7d claimed', pg_temp.claim('la', t), 'claimed');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 second' where id = pg_temp.lid(t);
  perform pg_temp.eq('7d admin: expired, by whom kept', concat_ws(' ', pg_temp.row1(t)->>'status', coalesce(pg_temp.row1(t)->>'stage', 'no stage'), pg_temp.row1(t)->>'used_by', pg_temp.row1(t)->>'can_cancel'), 'expired no stage pl-la@links.test false');
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform pg_temp.fails('7d not cancelled', format('select public.admin_link_cancel(%L)', pg_temp.lid(t)), 'expired');
  perform pg_temp.ok('7d in the expired list', exists (select 1 from jsonb_array_elements(public.admin_links('expired')->'links') v where v->>'id' = pg_temp.lid(t)::text));
  perform pg_temp.ok('7d not in the used list', not exists (select 1 from jsonb_array_elements(public.admin_links('used')->'links') v where v->>'id' = pg_temp.lid(t)::text));
  -- linked late, before any job ran: no plan
  perform pg_temp.linkup(pg_temp.u('la'), 'pl-la@mail.test', '{991000091}');
  perform pg_temp.eq('7d linked after the end: nothing given', (select count(*)::text from billing.grants where account = acc), '0');
  s := pg_temp.state('la');
  perform pg_temp.eq('7d the account as with no link, told', concat_ws(' ', s->>'state', coalesce(s->>'plan_link', 'none'), s->>'plan_link_over'), 'none none true');
  perform pg_temp.eq('7d a second read: still to tell', pg_temp.state('la')->>'plan_link_over', 'true');
  perform pg_temp.as_user(pg_temp.u('la'));
  perform public.api_plan_link_told();
  perform pg_temp.eq('7d told once', pg_temp.state('la')->>'plan_link_over', 'false');
  perform pg_temp.eq('7d the link: expired', pg_temp.claim('la', t), 'expired');
  perform pg_temp.as_user(pg_temp.u('la'));
  perform billing.set_chosen_plants(acc, array(select billing.linked_plants(acc)));
  perform pg_temp.eq('7d the usual week', pg_temp.state('la')->>'state', 'trialing');
  perform pg_temp.eq('7d another link works', pg_temp.claim('la', pg_temp.make()), 'claimed');
  -- the week over and no login: the late claim does not open the door to one
  acc := pg_temp.acct(pg_temp.u('lb'));
  update billing.accounts set trial_started_at = now() - interval '20 days', trial_ends_at = now() - interval '13 days' where id = acc;
  t := pg_temp.make();
  perform pg_temp.eq('7d claimed 2', pg_temp.claim('lb', t), 'claimed');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 second' where id = pg_temp.lid(t);
  perform pg_temp.eq('7d no login after the end', (select (billing.account_state(acc)->>'may_add_login')), 'false');
  perform pg_temp.fails('7d nor by the link itself', 'select pg_temp.linkup(pg_temp.u(''lb''), ''pl-lb@mail.test'', ''{991000092}'')', 'no login can be added without a plan');
  -- told by the opened link: not again in the app
  perform pg_temp.as_user(pg_temp.u('lb'));
  perform pg_temp.eq('7d opened: expired', public.api_plan_link(t)->>'status', 'expired');
  perform pg_temp.eq('7d reading it tells nobody', pg_temp.state('lb')->>'plan_link_over', 'true');
  -- lapsed by the job first: still told; a second link claimed before coming back: not told of the first
  t := pg_temp.make(); z := pg_temp.make();
  perform pg_temp.eq('7d claimed 3', pg_temp.claim('lc', t), 'claimed');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 second' where id = pg_temp.lid(t);
  perform billing.plan_link_names_trim();
  perform pg_temp.ok('7d the job marks it', (select lapsed_at is not null and told_at is null from billing.plan_links where id = pg_temp.lid(t)));
  perform pg_temp.eq('7d claims another', pg_temp.claim('lc', z), 'claimed');
  perform pg_temp.eq('7d waiting on it, not told', concat_ws(' ', pg_temp.state('lc')->>'plan_link_over', pg_temp.state('lc')->'plan_link'->>'plan'), 'false family');
end $$;

-- 7e. made again; three months; the link's hour passes with an inverter linked in time
do $$
declare t text; n1 uuid := gen_random_uuid(); n2 uuid := gen_random_uuid(); v jsonb; old uuid;
begin
  t := pg_temp.make('home', 3, 30); old := pg_temp.lid(t);
  perform pg_temp.fails('7e an open one', format('select public.admin_link_again(%L, %L)', n1, old), 'not_ended');
  perform public.admin_link_cancel(old);
  v := public.admin_link_again(n1, old)->'links'->0;
  perform pg_temp.eq('7e the same again', concat_ws(' ', v->>'name', v->>'plan', v->>'months', v->>'days', v->>'status', v->>'made_from' = old::text), 'Test person home 3 30 open t');
  perform pg_temp.ok('7e a new token', split_part(v->>'url', '#plan=', 2) <> t);
  perform pg_temp.eq('7e the old one stays cancelled', public.api_plan_link(t)->>'status', 'cancelled');
  perform pg_temp.eq('7e the same id again: one', public.admin_link_again(n1, old)->'links'->0->>'url', v->>'url');
  perform pg_temp.eq('7e recorded once', (select string_agg(x.action || ':' || (x.detail->>'from'), ',') from private.admin_actions x where target = n1), 'link_again:' || old);
  perform pg_temp.fails('7e that id is not a new link', format('select public.admin_link_make(%L, ''Test person'', ''home'', 3, 30)', n1), 'bad_id');
  update billing.plan_links set name = null where id = old;
  perform pg_temp.fails('7e its name cleared', format('select public.admin_link_again(%L, %L)', n2, old), 'no_name');
  perform pg_temp.eq('7e with a name', public.admin_link_again(n2, old, ' Sam ')->'links'->0->>'name', 'Sam');
  perform pg_temp.fails('7e no such link', format('select public.admin_link_again(%L, %L)', gen_random_uuid(), gen_random_uuid()), 'no_link');
  perform pg_temp.as_user(pg_temp.u('a'));
  perform pg_temp.fails('7e not an admin', format('select public.admin_link_again(%L, %L)', gen_random_uuid(), old), '42501 not allowed');
  insert into who select 'le', pg_temp.person('pl-le');
  t := split_part(v->>'url', '#plan=', 2);
  perform pg_temp.eq('7e claimed', pg_temp.claim('le', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('le'), 'pl-le@mail.test', '{991000095}');
  perform pg_temp.eq('7e three months', (pg_temp.row1(t)->>'ends_at')::timestamptz::text, billing.given_end(pg_temp.acct(pg_temp.u('le')), 3)::text);
end $$;

-- 7f. linked in time, started late; the payment that ends a waiting link
do $$
declare t text; acc uuid; inv uuid; pa uuid;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['lf', 'lg', 'lh']) n;
  acc := pg_temp.acct(pg_temp.u('lf')); t := pg_temp.make();
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000101'), now() - interval '1 day');
  perform pg_temp.eq('7f claimed', pg_temp.claim('lf', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('lf'), 'pl-lf@mail.test', '{991000102}');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 second' where id = pg_temp.lid(t);
  perform billing.plan_link_names_trim();
  perform pg_temp.eq('7f the job leaves it', pg_temp.row1(t)->>'stage', 'waiting');
  perform pg_temp.eq('7f starts after the end', concat_ws(' ', pg_temp.state('lf')->>'state', pg_temp.row1(t)->>'stage'), 'active running');
  -- linked in time, taken out again, the end passes: over
  acc := pg_temp.acct(pg_temp.u('lh')); t := pg_temp.make();
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000103'), now() - interval '1 day');
  perform pg_temp.eq('7f claimed 2', pg_temp.claim('lh', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('lh'), 'pl-lh@mail.test', '{991000104}');
  perform plants.list_seen((select id from plants.logins where account = acc), '[]', now(), 'relink');
  perform pg_temp.state('lh');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 second' where id = pg_temp.lid(t);
  perform pg_temp.eq('7f taken out: expired', pg_temp.row1(t)->>'status', 'expired');
  -- paid: the link ends with the payment itself, the app closed
  acc := pg_temp.acct(pg_temp.u('lg')); t := pg_temp.make();
  perform pg_temp.eq('7f claimed 3', pg_temp.claim('lg', t), 'claimed');
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  perform billing.apply_payment(x.reference, jsonb_build_object('status', 'success', 'reference', x.reference, 'currency', x.currency, 'amount', x.amount_minor))
    from billing.payment_attempts x where x.invoice = inv;
  perform pg_temp.eq('7f paid: spent at once', concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'cancel_reason'), 'cancelled paid');
  -- SOLAR-777: opened again, it was used, not cancelled: its owner goes on to the app, anyone else is
  -- told it was used; admin still reads cancelled, paid
  perform pg_temp.as_user(pg_temp.u('lg'));
  perform pg_temp.eq('7f paid: read by its owner', concat_ws(' ', public.api_plan_link(t)->>'status', public.api_plan_link(t)->>'mine'), 'used yours');
  perform pg_temp.eq('7f paid: claimed again by its owner', pg_temp.claim('lg', t), 'yours');
  perform pg_temp.as_user(null);
  perform pg_temp.eq('7f paid: read signed out', public.api_plan_link(t)->>'status', 'used');
  perform pg_temp.eq('7f paid: claimed by someone else', pg_temp.claim('lh', t), 'used');
end $$;

-- SOLAR-777: their own link, its time over, a payment going through: payment_open, marked as theirs
do $$
declare t text; acc uuid; inv uuid; r jsonb;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['lp']) n;
  acc := pg_temp.acct(pg_temp.u('lp')); t := pg_temp.make();
  perform pg_temp.eq('7f own: claimed', pg_temp.claim('lp', t), 'claimed');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 second' where id = pg_temp.lid(t);
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  perform pg_temp.as_user(pg_temp.u('lp'));
  r := public.api_plan_link_claim(t, pg_temp.u('lp'));
  perform pg_temp.eq('7f own: a payment going through, theirs', concat_ws(' ', r->>'result', r->>'mine'), 'payment_open true');
  -- read too: payment_open, not used (the app keeps the link for after the payment; Sol)
  r := public.api_plan_link(t);
  perform pg_temp.eq('7f own read: a payment going through', concat_ws(' ', r->>'status', r->>'mine'), 'expired payment_open');
end $$;

-- 7g. the last reviews
do $$
declare t text; acc uuid; lg uuid; v jsonb; ref text; inv uuid; sid uuid; sh uuid; x timestamptz := clock_timestamp(); seal text;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['g1', 'g2', 'g3', 'g4', 'g5', 'g6', 'g7', 'g8', 'g9', 'ga', 'gb', 'gc', 'gd', 'ge', 'gf']) n;
  -- 1 a payment under way while an inverter is linked: the payment stands (SOLAR-776), and as when
  --   paid before linking (7f) the link is spent: never both, never charged twice
  acc := pg_temp.acct(pg_temp.u('g1')); t := pg_temp.make();
  perform pg_temp.eq('7g1 claimed', pg_temp.claim('g1', t), 'claimed');
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  perform pg_temp.linkup(pg_temp.u('g1'), 'pl-g1@mail.test', '{991000201}');
  select jsonb_build_object('r', billing.apply_payment(pa.reference, jsonb_build_object('status', 'success', 'reference', pa.reference, 'currency', pa.currency, 'amount', pa.amount_minor)))
    into v from billing.payment_attempts pa where pa.invoice = inv;
  perform pg_temp.eq('7g1 the payment stands, once', concat_ws(' ', v->'r'->>'action', (select count(*) from billing.refunds where account = acc), (select count(*) from billing.subscriptions where account = acc)), 'applied 0 1');
  perform pg_temp.eq('7g1 the bought plan runs, the link is spent', concat_ws(' ', pg_temp.state('g1')->>'state', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'cancel_reason'), 'active cancelled paid');
  perform pg_temp.ok('7g1 ... no free months given', not exists (select 1 from billing.grants where account = acc));
  -- 3 inverter A in time and gone, B after the end: nothing; in one list, and by a removed login
  acc := pg_temp.acct(pg_temp.u('g2')); t := pg_temp.make();
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000210'), now() - interval '1 day');
  perform pg_temp.eq('7g3 claimed', pg_temp.claim('g2', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('g2'), 'pl-g2@mail.test', '{991000211}');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = x where id = pg_temp.lid(t);
  lg := (select id from plants.logins where account = acc);
  perform plants.list_seen(lg, '[{"id":991000212}]', now(), 'relink');
  perform pg_temp.eq('7g3 swapped in one list: expired', pg_temp.row1(t)->>'status', 'expired');
  perform pg_temp.eq('7g3 nothing given', (pg_temp.state('g2')->>'plan_link_over') || (select count(*) from billing.grants where account = acc), 'true0');
  acc := pg_temp.acct(pg_temp.u('g3')); t := pg_temp.make();
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000210'), now() - interval '1 day');
  perform pg_temp.eq('7g3 claimed 2', pg_temp.claim('g3', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('g3'), 'pl-g3@mail.test', '{991000213}');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = x where id = pg_temp.lid(t);
  perform plants.remove_login(acc, (select id from plants.logins where account = acc));
  perform pg_temp.eq('7g3 its login removed: expired at once', pg_temp.row1(t)->>'status', 'expired');
  -- the same by a share let go
  select id into sh from plants.logins where kind = 'share' and brand = 'sunsynk';
  acc := pg_temp.acct(pg_temp.u('g4')); t := pg_temp.make();
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000210'), now() - interval '1 day');
  perform pg_temp.eq('7g3 claimed 3', pg_temp.claim('g4', t), 'claimed');
  perform public.share_claim_any(pg_temp.u('g4'), sh, '991000214', 'S');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = x where id = pg_temp.lid(t);
  perform plants.unclaim(acc, array[plants.plant_for('sunsynk', '991000214')]);
  perform pg_temp.eq('7g3 its share let go: expired at once', pg_temp.row1(t)->>'status', 'expired');
  -- 4 in the free week, no inverter left: waits, and the app is told
  acc := pg_temp.acct(pg_temp.u('g5')); t := pg_temp.make();
  update billing.accounts set trial_started_at = now() - interval '1 day', trial_ends_at = now() + interval '6 days' where id = acc;
  perform pg_temp.eq('7g4 claimed', pg_temp.claim('g5', t), 'claimed');
  perform pg_temp.eq('7g4 waiting in the week', concat_ws(' ', pg_temp.state('g5')->>'state', pg_temp.state('g5')->'plan_link'->>'plan', pg_temp.state('g5')->>'linked'), 'trialing family 0');
  -- 6 what an email sign-up carries opens for that email only
  t := pg_temp.make();
  perform pg_temp.as_user(null);
  seal := public.api_plan_link_seal(t, ' PL-G6@links.test ');
  perform pg_temp.ok('7g6 sealed: no token in it', position(t in seal) = 0 and public.api_plan_link(seal)->>'status' = 'unknown');
  perform pg_temp.eq('7g6 a dead link is not sealed', coalesce(public.api_plan_link_seal(repeat('A', 43), 'pl-g6@links.test'), 'none'), 'none');
  perform pg_temp.eq('7g6 another account', pg_temp.claim('g7', seal), 'unknown');
  update auth.users set raw_user_meta_data = jsonb_build_object('plan_link', seal) where id = pg_temp.u('g6');
  insert into private.plan_link_misses (user_id) select pg_temp.u('g6') from generate_series(1, 10);
  perform pg_temp.eq('7g6 too many tries', pg_temp.claim('g6', seal), 'too_many_tries');
  perform pg_temp.ok('7g6 kept: to be tried again', (select raw_user_meta_data ? 'plan_link' from auth.users where id = pg_temp.u('g6')));
  delete from private.plan_link_misses where user_id = pg_temp.u('g6');
  update auth.users set raw_user_meta_data = jsonb_build_object('plan_link', seal) where id = pg_temp.u('g6');
  acc := pg_temp.acct(pg_temp.u('g6'));
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  perform pg_temp.eq('7g6 a payment open', pg_temp.claim('g6', seal), 'payment_open');
  perform pg_temp.ok('7g6 kept too', (select raw_user_meta_data ? 'plan_link' from auth.users where id = pg_temp.u('g6')));
  update billing.payment_attempts set status = 'failed' where invoice = inv;
  perform pg_temp.eq('7g6 its own email', pg_temp.claim('g6', seal), 'claimed');
  perform pg_temp.ok('7g6 cleared by the answer', not (select raw_user_meta_data ? 'plan_link' from auth.users where id = pg_temp.u('g6')));
  perform pg_temp.eq('7g6 once', pg_temp.claim('g7', t), 'used');
  perform pg_temp.eq('7g6 spoilt seals', concat_ws(' ', pg_temp.claim('g7', left(seal, -1) || 'A'), pg_temp.claim('g7', 'x.y'), pg_temp.claim('g7', '.')), 'unknown unknown unknown');
  -- 7 a name is kept while its plan is still to start
  acc := pg_temp.acct(pg_temp.u('g8')); t := pg_temp.make();
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000210'), now() - interval '1 day');
  perform pg_temp.eq('7g7 claimed', pg_temp.claim('g8', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('g8'), 'pl-g8@mail.test', '{991000215}');
  update billing.plan_links set claimed_at = now() - interval '200 days', link_by = now() - interval '100 days' where id = pg_temp.lid(t);
  perform billing.plan_link_names_trim();
  perform pg_temp.eq('7g7 kept', pg_temp.row1(t)->>'name', 'Test person');
  -- 8 paid after the end, never linked: expired, not paid
  acc := pg_temp.acct(pg_temp.u('g9')); t := pg_temp.make();
  perform pg_temp.eq('7g8 claimed', pg_temp.claim('g9', t), 'claimed');
  x := now() - interval '1 minute';
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = x where id = pg_temp.lid(t);
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  perform billing.apply_payment(pa.reference, jsonb_build_object('status', 'success', 'reference', pa.reference, 'currency', pa.currency, 'amount', pa.amount_minor))
    from billing.payment_attempts pa where pa.invoice = inv;
  perform pg_temp.eq('7g8 expired', concat_ws(' ', pg_temp.row1(t)->>'status', coalesce(pg_temp.row1(t)->>'cancel_reason', 'none')), 'expired none');
  -- 9 an old payment of no known kind is a payment
  acc := pg_temp.acct(pg_temp.u('ga'));
  insert into billing.old_references (reference, account, status, settled_at, kind, plan, interval, amount_minor, channel)
  values ('pl-old-3', acc, 'paid', now() - interval '1 year', null, 'home', 'month', 9900, 'card_page');
  perform pg_temp.ok('7g9 an old payment with no kind', billing.ever_paid(acc));
  -- 10 no actor is no way round the seat check
  acc := pg_temp.acct(pg_temp.u('gb'));
  perform pg_temp.linkup(pg_temp.u('gb'), 'pl-gb@mail.test', '{991000221,991000222,991000223}');
  perform billing.set_chosen_plants(acc, array(select billing.linked_plants(acc)));
  perform pg_temp.fails('7g10 no actor', format('select billing.given_plan(%L, ''give'', now() + interval ''6 months'', 2, ''x'', true, p_actor => null)', acc), '3 plants are chosen');
  -- 11 a plan given by hand while one waits: the link ends, recorded
  acc := pg_temp.acct(pg_temp.u('gc')); t := pg_temp.make();
  perform pg_temp.eq('7g11 claimed', pg_temp.claim('gc', t), 'claimed');
  perform billing.given_plan(acc, 'give', now() + interval '6 months', 5, 'launch tester', true);
  perform pg_temp.eq('7g11 a dry run ends nothing', pg_temp.row1(t)->>'stage', 'waiting');
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform billing.given_plan(acc, 'give', now() + interval '6 months', 5, 'launch tester', false, p_actor => 'admin:' || pg_temp.u('admin'));
  perform pg_temp.eq('7g11 ended', concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'cancel_reason'), 'cancelled given');
  perform pg_temp.eq('7g11 recorded', concat_ws(' ', (select count(*) from billing.account_events where account = acc and kind = 'plan_link_end'), (select string_agg(action, ',') from private.admin_actions where target = pg_temp.lid(t) and action <> 'link_make')), '1 link_end_given');
  -- 12 ended, a link waiting, a login that lists nothing: no second login, as with no link
  acc := pg_temp.acct(pg_temp.u('gd')); t := pg_temp.make();
  update billing.accounts set trial_started_at = now() - interval '20 days', trial_ends_at = now() - interval '13 days' where id = acc;
  perform pg_temp.eq('7g12 claimed', pg_temp.claim('gd', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('gd'), 'pl-gd@mail.test', '{}');
  perform pg_temp.eq('7g12 no second', billing.account_state(acc)->>'may_add_login', 'false');
  perform pg_temp.fails('7g12 nor by the link itself', 'select pg_temp.linkup(pg_temp.u(''gd''), ''pl-gd2@mail.test'', ''{}'')', 'no login can be added without a plan');
  perform plants.remove_login(acc, (select id from plants.logins where account = acc limit 1));
  perform pg_temp.eq('7g12 the empty one removed: may add', billing.account_state(acc)->>'may_add_login', 'true');
  -- 15 a booked plan's first charge, by the job and the card's answer, ends a waiting link
  acc := pg_temp.acct(pg_temp.u('ge')); t := pg_temp.make();
  insert into billing.payment_methods (account, provider, auth_ref, reusable, active, created_at) values (acc, 'paystack', 'PL-GE', true, true, now());
  perform billing.given_plan(acc, 'give', now() + interval '6 months', 5, 'launch tester', false);
  update billing.grants set starts_at = now() - interval '9 days' where account = acc;
  perform billing.start_checkout(acc, 'home', 'month', null, '{}');
  -- its link: waiting beside the booking (held from before rule 11)
  update billing.plan_links set claimed_at = now(), claimed_by = acc, link_by = now() + interval '30 days' where id = pg_temp.lid(t);
  update billing.grants set ends_at = now() - interval '4 days' where account = acc;
  update billing.subscriptions set started_at = now() - interval '4 days', period_start = now() - interval '9 days', period_end = now() - interval '4 days' where account = acc returning id into sid;
  ref := billing.run_one(sid, now())->'charge'->>'reference';
  perform pg_temp.ok('7g15 the job tries the card', ref is not null);
  perform pg_temp.eq('7g15 not ended by the try', pg_temp.row1(t)->>'stage', 'waiting');
  perform billing.apply_payment(ref, (select jsonb_build_object('status', 'success', 'reference', ref, 'currency', pa.currency, 'amount', pa.amount_minor) from billing.payment_attempts pa where pa.reference = ref));
  perform pg_temp.eq('7g15 a renewal, paid, the link ended', concat_ws(' ', (select i.kind || ':' || i.status from billing.invoices i join billing.payment_attempts pa on pa.invoice = i.id where pa.reference = ref), pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'cancel_reason'), 'renewal:paid cancelled paid');
end $$;

-- 7h. the second round
do $$
declare t text; z text; acc uuid; inv uuid; seal text;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['h1', 'h2', 'h3', 'h4', 'h5']) n;
  -- 1 another link's claim leaves what the sign-up carried
  t := pg_temp.make(); z := pg_temp.make();
  perform public.admin_link_cancel(pg_temp.lid(t));
  seal := billing.plan_link_seal(pg_temp.lid(z), 'pl-h1@links.test');
  update auth.users set raw_user_meta_data = jsonb_build_object('plan_link', seal) where id = pg_temp.u('h1');
  perform pg_temp.eq('7h1 the other link', pg_temp.claim('h1', t), 'cancelled');
  perform pg_temp.eq('7h1 its own stays', (select raw_user_meta_data->>'plan_link' from auth.users where id = pg_temp.u('h1')), seal);
  perform pg_temp.eq('7h1 and is used', pg_temp.claim('h1', seal), 'claimed');
  -- 2 linked in time, then cancelled: the name goes 90 days on
  t := pg_temp.make(); acc := pg_temp.acct(pg_temp.u('h2'));
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000310'), now() - interval '1 day');
  perform pg_temp.eq('7h2 claimed', pg_temp.claim('h2', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('h2'), 'pl-h2@mail.test', '{991000311}');
  perform pg_temp.as_user(pg_temp.u('admin'));
  perform public.admin_link_cancel(pg_temp.lid(t));
  update billing.plan_links set cancelled_at = now() - interval '91 days' where id = pg_temp.lid(t);
  perform billing.plan_link_names_trim();
  perform pg_temp.eq('7h2 gone', coalesce(pg_temp.row1(t)->>'name', 'no name'), 'no name');
  -- 4 paid before the end, told to us after (and after the job marked it): paid
  t := pg_temp.make(); acc := pg_temp.acct(pg_temp.u('h3'));
  perform pg_temp.eq('7h4 claimed', pg_temp.claim('h3', t), 'claimed');
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  update billing.payment_attempts set created_at = now() - interval '2 hours' where invoice = inv;
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '30 minutes' where id = pg_temp.lid(t);
  perform billing.plan_link_names_trim();
  perform pg_temp.eq('7h4 marked over', pg_temp.row1(t)->>'status', 'expired');
  perform billing.apply_payment(pa.reference, jsonb_build_object('status', 'success', 'reference', pa.reference, 'currency', pa.currency, 'amount', pa.amount_minor,
            'paid_at', to_char((now() - interval '1 hour') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')))
    from billing.payment_attempts pa where pa.invoice = inv;
  perform pg_temp.eq('7h4 paid in time', concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'cancel_reason'), 'cancelled paid');
  -- 5 a claim that ran out long ago is not told
  t := pg_temp.make(); acc := pg_temp.acct(pg_temp.u('h4'));
  perform pg_temp.eq('7h5 claimed', pg_temp.claim('h4', t), 'claimed');
  update billing.plan_links set claimed_at = now() - interval '59 days', link_by = now() - interval '29 days' where id = pg_temp.lid(t);
  perform pg_temp.eq('7h5 29 days on', pg_temp.state('h4')->>'plan_link_over', 'true');
  update billing.plan_links set claimed_at = now() - interval '61 days', link_by = now() - interval '31 days' where id = pg_temp.lid(t);
  perform pg_temp.eq('7h5 31 days on', pg_temp.state('h4')->>'plan_link_over', 'false');
  -- 5 ran out while a plan ran: that plan's start counts as told
  t := pg_temp.make(); acc := pg_temp.acct(pg_temp.u('h5'));
  perform pg_temp.eq('7h5 claimed 2', pg_temp.claim('h5', t), 'claimed');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 minute' where id = pg_temp.lid(t);
  perform billing.given_plan(acc, 'give', now() + interval '6 months', 5, 'launch tester', false);
  update billing.grants set starts_at = now() - interval '2 hours', ends_at = now() - interval '1 hour' where account = acc;
  perform pg_temp.eq('7h5 not told after that plan', pg_temp.state('h5')->>'plan_link_over', 'false');
end $$;

-- 7i. the third round
do $$
declare t text; acc uuid; inv uuid; lg uuid;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['i1', 'i2']) n;
  -- 1 the screen named another account: nothing spent, cleared or counted
  t := pg_temp.make();
  update auth.users set raw_user_meta_data = jsonb_build_object('plan_link', billing.plan_link_seal(pg_temp.lid(t), 'pl-i1@links.test')) where id = pg_temp.u('i1');
  perform pg_temp.as_user(pg_temp.u('i1'));
  perform pg_temp.eq('7i1 another account', public.api_plan_link_claim(t, pg_temp.u('i2'))->>'result', 'other_account');
  perform pg_temp.eq('7i1 nor with no account named', public.api_plan_link_claim(t, null)->>'result', 'other_account');
  perform pg_temp.eq('7i1 nor by a seal', public.api_plan_link_claim((select raw_user_meta_data->>'plan_link' from auth.users where id = pg_temp.u('i1')), pg_temp.u('i2'))->>'result', 'other_account');
  perform pg_temp.eq('7i1 nor a wrong one counted', public.api_plan_link_claim('x', pg_temp.u('i2'))->>'result' || (select count(*) from private.plan_link_misses where user_id = pg_temp.u('i1')), 'other_account0');
  perform pg_temp.ok('7i1 the link open, the seal there', public.api_plan_link(t)->>'status' = 'open' and (select raw_user_meta_data ? 'plan_link' from auth.users where id = pg_temp.u('i1')));
  -- 3 a payment still open: nothing said until it is answered
  t := pg_temp.make(); acc := pg_temp.acct(pg_temp.u('i1'));
  perform pg_temp.eq('7i3 claimed', pg_temp.claim('i1', t), 'claimed');
  inv := (billing.start_checkout(acc, 'home', 'month', null, '{}')->>'invoice')::uuid;
  perform billing.begin_attempt(inv, 'card_page');
  update billing.plan_links set claimed_at = now() - interval '31 days', link_by = now() - interval '1 minute' where id = pg_temp.lid(t);
  perform pg_temp.eq('7i3 a payment open: not told', pg_temp.state('i1')->>'plan_link_over', 'false');
  perform pg_temp.as_user(pg_temp.u('i1'));
  -- payment_open: the app opens with no card and keeps the link (SOLAR-777, Sol)
  perform pg_temp.eq('7j2 the link opened again: a payment going through', concat_ws(' ', public.api_plan_link(t)->>'status', public.api_plan_link(t)->>'mine'), 'expired payment_open');
  perform pg_temp.eq('7j2 nor tried again', pg_temp.claim('i1', t), 'payment_open');
  perform public.api_plan_link_told();
  perform pg_temp.ok('7j2 nor told by the way', (select told_at is null from billing.plan_links where id = pg_temp.lid(t)));
  update billing.payment_attempts set status = 'failed' where invoice = inv;
  perform pg_temp.as_user(pg_temp.u('i1'));
  perform pg_temp.eq('7j2 answered: expired', public.api_plan_link(t)->>'status', 'expired');
  perform pg_temp.eq('7i3 answered: told', pg_temp.state('i1')->>'plan_link_over', 'true');
  -- 5 held past the end by an inverter: the windows start when it goes
  t := pg_temp.make(); acc := pg_temp.acct(pg_temp.u('i2'));
  insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000310'), now() - interval '1 day');
  perform pg_temp.eq('7i5 claimed', pg_temp.claim('i2', t), 'claimed');
  perform pg_temp.linkup(pg_temp.u('i2'), 'pl-i2@mail.test', '{991000411}');
  update billing.plan_links set claimed_at = now() - interval '130 days', link_by = now() - interval '100 days' where id = pg_temp.lid(t);
  lg := (select id from plants.logins where account = acc);
  perform plants.list_seen(lg, '[]', now(), 'relink');
  perform pg_temp.eq('7i5 over now', pg_temp.row1(t)->>'status', 'expired');
  perform pg_temp.eq('7i5 told, though link_by is 100 days back', pg_temp.state('i2')->>'plan_link_over', 'true');
  perform billing.plan_link_names_trim();
  perform pg_temp.eq('7i5 its name stays 90 days from now', coalesce(pg_temp.row1(t)->>'name', 'no name'), 'Test person');
  update billing.plan_links set lapsed_at = now() - interval '91 days' where id = pg_temp.lid(t);
  perform billing.plan_link_names_trim();
  perform pg_temp.eq('7i5 then goes', coalesce(pg_temp.row1(t)->>'name', 'no name'), 'no name');
end $$;

-- 7k. held past link_by by an inverter, paid before it went, told after: paid. Paid after it went: expired
do $$
declare t text; acc uuid; w text;
begin
  insert into who select n, pg_temp.person('pl-' || n) from unnest(array['k1', 'k2']) n;
  foreach w in array array['k1', 'k2'] loop
    t := pg_temp.make(); acc := pg_temp.acct(pg_temp.u(w));
    insert into billing.seats (account, plant, chosen_at) values (acc, plants.plant_for('sunsynk', '991000310'), now() - interval '1 day');
    perform pg_temp.eq('7k claimed ' || w, pg_temp.claim(w, t), 'claimed');
    perform pg_temp.linkup(pg_temp.u(w), 'pl-' || w || '@mail.test', case w when 'k1' then '{991000511}' else '{991000512}' end::bigint[]);
    update billing.plan_links set claimed_at = now() - interval '40 days', link_by = now() - interval '10 days' where id = pg_temp.lid(t);
    perform plants.list_seen((select id from plants.logins where account = acc), '[]', now(), 'relink');
    update billing.plan_links set lapsed_at = now() - interval '2 days' where id = pg_temp.lid(t);
    perform billing.lock_account(acc);
    perform billing.plan_link_end(acc, now() - case w when 'k1' then interval '3 days' else interval '1 day' end, 'paid');
    perform pg_temp.eq('7k ' || w, concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'cancel_reason'), case w when 'k1' then 'cancelled paid' else 'expired' end);
  end loop;
end $$;

-- 7. a protected household: refused, the link not spent
do $$
declare t text := pg_temp.make(); u uuid := ('d0adadfe' || substr(gen_random_uuid()::text, 9))::uuid;
begin
  insert into auth.users (id, email, created_at) values (u, 'pl-protected@links.test', now());
  perform pg_temp.as_user(u);
  perform pg_temp.eq('7 protected', public.api_plan_link_claim(t, u)->>'result', 'refused');
  perform pg_temp.eq('7 still open', public.api_plan_link(t)->>'status', 'open');
end $$;

-- 8. a new key ends the open links; the read is POST only
do $$
declare t text := pg_temp.make();
begin
  perform set_config('request.method', 'GET', true);
  perform pg_temp.fails('8 POST only', format('select public.api_plan_link(%L)', t), 'PT405 post only');
  perform set_config('request.method', 'POST', true);
  perform vault.update_secret((select id from vault.secrets where name = 'plan_link_key'), 'another key');
  perform pg_temp.eq('8 read', public.api_plan_link(t)->>'status', 'unknown');
  perform pg_temp.eq('8 claim', pg_temp.claim('b', t), 'unknown');
  perform pg_temp.eq('8 admin: not open', concat_ws(' ', pg_temp.row1(t)->>'status', pg_temp.row1(t)->>'can_copy', pg_temp.row1(t)->>'can_make_again'), 'expired false true');
  perform pg_temp.fails('8 copy', format('select public.admin_link_copy(%L) from (select pg_temp.as_user(pg_temp.u(''admin''))) x', pg_temp.lid(t)), 'not_open');
end $$;

do $$
declare r record; f int; n int;
begin
  for r in select * from t_results where not pass order by n loop raise warning 'FAIL  %  (%)', r.label, r.detail; end loop;
  select count(*) filter (where not pass), count(*) into f, n from t_results;
  raise notice '% checks, % failed', n, f;
  if f > 0 then raise exception 'plan link test failed'; end if;
end $$;
