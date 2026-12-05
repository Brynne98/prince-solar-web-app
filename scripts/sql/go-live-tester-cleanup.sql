-- Go-live clean-up (SOLAR-267, SOLAR-270, SOLAR-750): the test logins, plants and accounts go.
--
-- Test logins: brand mock, username ending @mock. Test plants: brand mock (since 0283 they have our own
-- ids, no longer 900000000 to 900999999).
-- Test accounts: the confirmed email is brynneprince98+test or +testN at gmail.com. The secrets TESTER_USERS
-- and TESTER_EMAIL_PATTERN can't be read from SQL: this is the pattern DEPLOY.md gives, and TESTER_USERS is
-- the +test account (scripts/set-test-users.sh), which it covers.
-- Real testers (SOLAR-750, 6 Dec 2026): any other address is a person, also one with only test logins or in
-- private.test_users. Their accounts and test logins are left whole, and the report lists them as kept. A test
-- plant one of their logins lists (or once listed) is not purged. When a test login that goes lists it too, the
-- app's own rules apply to it, as when a co-owner leaves: a choice nobody else holds lets its readings go, and
-- links to the deleted login or account on its inverter, free week or settings are cleared.
-- A test account stays, and the report says why, when it: is an admin or Brynne's or the company's own
-- address (as its email or a sign-in); has a login that is not a test login; or has, or ever had, a real
-- plant (list, claim, choice, free week, its settings). Only its test logins go then.
-- Goes, each by the app's own function: the logins with their plant lists, events, vault tokens and
-- unsent emails, and the choices on those plants (api_link_remove); the plants' readings
-- (billing.purge_now lists the plant, private.history_delete_run deletes in the background); the
-- plants' settings (plants.purge; from SOLAR-749 on, only while LET_GO_ON is 1); the accounts
-- (api_account_delete: it keeps bills, payments, refunds, cards and the account log, with no account, and
-- queues the app's "account deleted" email to each address).
-- Stays: each plant's id row (SOLAR-749), and private.test_users.
--
-- Refuses as a whole, and says why, when a pick or its effect touches plants 538820 or 495944 or logins
-- d0adadfe, ac230374, 8b2d208c; when a test account's test login can't go, or lists a real plant;
-- when anything else still reaches a test plant; when a picked account has a payment under way, money
-- owed, an open dispute, a plan running (also one cancelled that has days left), or money taken or a payment with no final answer since
-- 10 Nov 2026, the day the live key went in (SOLAR-208): nothing else tells live payments from test ones. The
-- accounts in test_card paid with Paystack's test card (Brynne, 6 Dec 2026), so that last rule skips them.
--
-- One statement, so all or nothing. The DRY RUN is the default: it does the whole job, then ends with
-- the error "DRY RUN, nothing changed", which undoes it and shows the report: every account it would
-- delete (id, masked email, rule) and every one it keeps. For real, on a say-so only: put the code that
-- report ends with in `confirm`. It only runs for exactly the accounts, logins and plants the dry run
-- listed. Take the tester secrets off first (DEPLOY.md), or a tester can link again.
--   supabase db query --linked -f scripts/sql/go-live-tester-cleanup.sql
--   sed "s/^  confirm constant text := ''/  confirm constant text := '<code>'/" scripts/sql/go-live-tester-cleanup.sql > <a temp file>
--   supabase db query --linked -f <that file>
do $cleanup$
declare
  confirm constant text := '';
  keep_plants constant bigint[] := '{538820,495944}';
  keep_logins constant text := '^(d0adadfe|ac230374|8b2d208c)';
  live_since constant timestamptz := '2026-11-10 00:00 Africa/Johannesburg';
  -- +test, +test2, +test4, +test5: their payments from live_since to test_card_until were test-card payments; a later one still refuses
  test_card constant uuid[] := '{6f6f1014-9ade-4bd2-bb3d-dc2e2914a3c4,683c7607-50d5-4168-82ef-3dc9bca6e482,ebd1036b-c456-47d0-8b7d-8088755928eb,5683b938-9a3c-4ecf-a6eb-0cc4a8721c81}';
  test_card_until constant timestamptz := '2026-12-06 00:00 Africa/Johannesburg';
  since timestamptz;
  test_address constant text := '^brynneprince98\+test[0-9]*@gmail\.com$';
  -- every row of the kept plants and logins, and their owners, that must be the same after as before. Not here: what the
  -- reader itself writes each minute (readings, a login's tokens and times, a plant's version).
  kept_sql constant text := $q$
    select md5(coalesce(string_agg(x.r, e'\n' order by x.r), '')) || ' ' || count(*) from (
      select 'plant ' || p.id || p.brand || p.vendor_id as r from plants.plants p where p.id = any ($1)
      union all select 'login ' || l.id || coalesce(l.account::text, '') || l.user_id || l.username || l.kind || (l.refresh_secret_id is null)
        from plants.logins l where l.id::text ~ $2
      union all select 'owner ' || u.id || coalesce(u.email, '') from auth.users u where u.id in (select l.user_id from plants.logins l where l.id::text ~ $2)
      union all select 'account ' || a.id || a.user_id from billing.accounts a where a.user_id in (select l.user_id from plants.logins l where l.id::text ~ $2)
      union all select 'secret ' || l.id || (s.id is null) from plants.logins l left join vault.secrets s on s.id = l.refresh_secret_id where l.id::text ~ $2
      union all select 'list ' || lp.login || lp.plant || coalesce(lp.gone_at::text, '') from plants.login_plants lp where lp.plant = any ($1) or lp.login::text ~ $2
      union all select 'claim ' || c.account || c.plant from plants.claims c where c.plant = any ($1)
      union all select 'seat ' || s::text from billing.seats s where s.plant = any ($1)
      union all select 'facts ' || f::text from billing.plant_facts f where f.plant = any ($1)
      union all select 'delete ' || q.plant_id from private.history_delete_queue q where q.plant_id = any ($1)
      union all select 'config ' || c.plant_id from public.plant_config c where c.plant_id = any ($1)
      union all select 'change ' || c.id from public.config_changes c where c.plant_id = any ($1)
      union all select 'inverter ' || i.sn || coalesce(i.account_id::text, '') from private.inverters i where i.plant_id = any ($1) or i.account_id::text ~ $2
      union all select 'meta ' || m.sn from private.meta m where m.plant_id = any ($1)) x $q$;
  kept_before text;
  kept_after text;
  logins uuid[];
  accounts uuid[];
  locked uuid[];                -- the logins locked
  users uuid[];                 -- the accounts that go
  real_logins uuid[];
  tester_logins uuid[];         -- a real tester's test logins: left whole
  tester_plants bigint[];       -- the test plants those list or once listed: left whole
  other_users uuid[];
  gone_list text;
  kept_list text;
  plant_ids bigint[];
  bad text;
  code text;
  report text;
  r record;
  n_listed int;
  n_settings int := 0;
  -- every account of a rule, with why it stays (null: it goes)
  who_sql constant text := $q$
    with c as (
      select u.id, u.email, u.created_at,
             coalesce(u.email ~* '^brynneprince98\+test[0-9]*@gmail\.com$', false) as test_address,
             u.email_confirmed_at is not null and coalesce(u.email ~* '^brynneprince98\+test[0-9]*@gmail\.com$', false) as by_email,
             exists (select 1 from plants.logins l where l.user_id = u.id)
               and not exists (select 1 from plants.logins l where l.user_id = u.id
                                and not (l.brand = 'mock' and l.kind = 'login' and lower(l.username) like '%@mock')) as only_mock,
             exists (select 1 from private.test_users t where t.user_id = u.id) as listed
        from auth.users u
    )
    select c.id, c.by_email, c.only_mock, c.listed,
           c.id || ' ' || case when c.email !~ '^[^@"]+@[^@"]+$' or c.email is null then '***'
               else left(c.email, 1) || '***' || case when length(split_part(c.email, '@', 1)) > 5 then right(split_part(c.email, '@', 1), 2) else '' end
                    || '@' || split_part(c.email, '@', 2) end
             || ' (' || concat_ws(', ', case when c.by_email then 'email' end, case when c.only_mock then 'only @mock' end,
                                        case when c.listed then 'test_users' end, 'made ' || c.created_at::date) || ')' as label,
           case when exists (select 1 from private.admins x where x.user_id = c.id) then 'an admin'
                when exists (select 1 from (select c.email as e union all
                               select i.identity_data->>'email' from auth.identities i where i.user_id = c.id) m
                              where not (c.by_email and lower(m.e) = lower(c.email))
                                and (lower(m.e) ~ '@(googlemail|gmail)\.com$' and replace(split_part(split_part(lower(m.e), '@', 1), '+', 1), '.', '') = 'brynneprince98'
                                     or lower(m.e) ~ '@((.*\.)?theronprince\.co\.za|(.*\.)?princesolarhub\.(co\.za|com))$')) then 'Brynne''s or the company''s own address'
                when exists (select 1 from plants.logins l where l.user_id = c.id and not (l.brand = 'mock' and l.kind = 'login' and lower(l.username) like '%@mock')) then 'has a real login'
                when exists (select 1 from plants.logins l join plants.login_plants lp on lp.login = l.id join plants.plants p on p.id = lp.plant where l.user_id = c.id and p.brand <> 'mock')
                  or exists (select 1 from billing.accounts a join plants.claims x on x.account = a.id where a.user_id = c.id)
                  or exists (select 1 from billing.accounts a join billing.seats x on x.account = a.id join plants.plants p on p.id = x.plant where a.user_id = c.id and p.brand <> 'mock')
                  or exists (select 1 from billing.accounts a join billing.plant_facts x on x.trial_used_by = a.id join plants.plants p on p.id = x.plant where a.user_id = c.id and p.brand <> 'mock')
                  or exists (select 1 from public.plant_config x left join plants.plants p on p.id = x.plant_id where x.updated_by = c.id and p.brand is distinct from 'mock')
                  or exists (select 1 from public.config_changes x left join plants.plants p on p.id = x.plant_id where x.changed_by = c.id and p.brand is distinct from 'mock')
                  or exists (select 1 from billing.accounts a join billing.invoices x on x.account = a.id join plants.plants p on p.id = any (x.plants) where a.user_id = c.id and p.brand <> 'mock')
                  or exists (select 1 from billing.accounts a join history.import_accounts x on x.account = a.id join history.imports h on h.id = x.import
                              join plants.plants p on p.id = h.plant where a.user_id = c.id and p.brand <> 'mock')
                  -- any number in the account's log that is a real plant's id, whatever the event calls it
                  or exists (select 1 from billing.accounts a join billing.account_events x on x.account = a.id
                              cross join lateral jsonb_path_query(jsonb_build_array(x.before, x.after), 'strict $.**') v
                              join plants.plants p on p.id::text = v #>> '{}' where a.user_id = c.id and p.brand <> 'mock') then 'has or had a real plant'
                when not c.test_address then 'not a test address: a real tester'
           end as stays
      from c where c.by_email or c.only_mock or c.listed $q$;
  -- a plant with anything left to take
  todo_sql constant text := $q$
    select array(select p.id from plants.plants p where p.brand = 'mock' and not (p.id = any ($1))
        and (not exists (select 1 from billing.plant_facts f where f.plant = p.id and f.history_purged_at is not null)
             or exists (select 1 from public.plant_config x where x.plant_id = p.id)
             or exists (select 1 from public.config_changes x where x.plant_id = p.id)
             or exists (select 1 from private.meta x where x.plant_id = p.id)
             or exists (select 1 from private.inverters x where x.plant_id = p.id)) order by p.id) $q$;
begin
  perform set_config('lock_timeout', '10s', true);
  if not billing.is_live() then raise exception 'REFUSED: billing is not live here, so the delete path does nothing'; end if;
  -- a billing run waits, so no plan or payment changes between the checks and the deletes
  perform pg_advisory_xact_lock_shared(3, 0);

  -- found once to know what to lock, and again under the locks
  execute 'create temp table cleanup_who on commit drop as ' || who_sql;

  -- locked before anything is read, in the app's order (logins, accounts, plants, each by id): a link,
  -- a claim or a choice under way ends first, and a new one waits until this is over
  locked := array(select l.id from plants.logins l where (l.brand = 'mock' or lower(l.username) like '%@mock') and exists (select 1 from auth.users u where u.id = l.user_id and u.email ~* test_address) order by l.id);
  for r in select x.id from unnest(locked) x(id) order by x.id loop
    perform pg_advisory_xact_lock(1, hashtext(r.id::text));
  end loop;
  accounts := array(select a.id from billing.accounts a
                     where a.id in (select l.account from plants.logins l where (l.brand = 'mock' or lower(l.username) like '%@mock') and exists (select 1 from auth.users u where u.id = l.user_id and u.email ~* test_address))
                        or a.id in (select s.account from billing.seats s join plants.plants p on p.id = s.plant where p.brand = 'mock' and s.closed_at is null)
                        or a.user_id in (select w.id from pg_temp.cleanup_who w where w.stays is null)
                     order by a.id);
  for r in select x.id from unnest(accounts) x(id) loop perform billing.lock_account(r.id); end loop;
  perform billing.lock_plants(array(select p.id from plants.plants p where p.brand = 'mock'));

  -- no account is made for one of these users, and no email changes, until this is over
  perform 1 from auth.users u where u.id in (select w.id from pg_temp.cleanup_who w where w.stays is null)
     or u.id in (select l.user_id from plants.logins l where l.id = any (locked)) order by u.id for update;
  create temp table cleanup_locked on commit drop as select w.id from pg_temp.cleanup_who w where w.stays is null;
  drop table pg_temp.cleanup_who;
  execute 'create temp table cleanup_who on commit drop as ' || who_sql;
  users := array(select w.id from pg_temp.cleanup_who w where w.stays is null order by w.id);

  logins := array(select l.id from plants.logins l where (l.brand = 'mock' or lower(l.username) like '%@mock') and exists (select 1 from auth.users u where u.id = l.user_id and u.email ~* test_address) order by l.id);
  tester_logins := array(select l.id from plants.logins l where (l.brand = 'mock' or lower(l.username) like '%@mock') and not (l.id = any (logins)) order by l.id);
  tester_plants := array(select distinct lp.plant from plants.login_plants lp join plants.plants p on p.id = lp.plant
                          where p.brand = 'mock' and lp.login = any (tester_logins) order by 1);
  execute todo_sql into plant_ids using tester_plants;
  if cardinality(logins) = 0 and cardinality(plant_ids) = 0 and cardinality(users) = 0
     and not exists (select 1 from plants.logins l where l.id = any (tester_logins) and l.id::text ~ keep_logins) then
    raise notice 'Nothing to do: no test login, no test account, and no test plant with anything left.';
    return;
  end if;

  -- what the pick may not hold
  bad := (select string_agg(x.why, '; ' order by x.why) from (
    select 'login ' || l.id || ' is protected' as why from plants.logins l where l.id = any (logins || tester_logins) and l.id::text ~ keep_logins
    union all select 'plant ' || p.id || ' is protected' from plants.plants p where p.brand = 'mock' and p.id = any (keep_plants)
    union all select 'login ' || lp.login || ' lists protected plant ' || lp.plant from plants.login_plants lp
      where lp.login = any (logins) and lp.plant = any (keep_plants)
    union all select 'plant ' || p.id || ' has an old id' from plants.plants p where p.brand = 'mock' and p.legacy
    union all select 'login ' || l.id || ': brand, kind and username disagree' from plants.logins l
      where l.id = any (logins) and (l.brand <> 'mock' or l.kind <> 'login' or lower(l.username) not like '%@mock')
    union all select 'login ' || l.id || ' is not on a test account' from plants.logins l left join pg_temp.cleanup_who w on w.id = l.user_id
      where l.id = any (logins) and not (coalesce(w.stays is null, false) and w.id is not null)
        and not (coalesce(w.by_email or w.listed, false) and coalesce(w.stays, '') in ('has a real login', 'has or had a real plant'))
    union all select 'account ' || w.id || ' owns a protected login or plant' from pg_temp.cleanup_who w where w.stays is null
        and (exists (select 1 from plants.logins l where l.user_id = w.id and l.id::text ~ keep_logins)
             or exists (select 1 from plants.user_plants up where up.user_id = w.id and up.plant_id = any (keep_plants)))
    union all select 'an account is new: do it again' where exists (select 1 from pg_temp.cleanup_who w where w.stays is null and w.id not in (select k.id from pg_temp.cleanup_locked k))
       or exists (select 1 from billing.accounts a where a.user_id = any (users) and not (a.id = any (accounts)))
    union all select 'login ' || l.id || ': its account is another user''s' from plants.logins l left join billing.accounts a on a.id = l.account
      where l.id = any (logins) and a.user_id is distinct from l.user_id
    union all select 'login ' || lp.login || ' lists a real plant, ' || lp.plant from plants.login_plants lp join plants.plants p on p.id = lp.plant
      where lp.login = any (logins) and p.brand <> 'mock'
    union all select 'test plant ' || lp.plant || ' is on another login, ' || lp.login from plants.login_plants lp join plants.plants p on p.id = lp.plant
      where p.brand = 'mock' and not (p.id = any (tester_plants)) and not (lp.login = any (logins))
    union all select 'login ' || i.account_id || ' is on an inverter of plant ' || coalesce(i.plant_id::text, '?') from private.inverters i
      where i.account_id = any (logins) and i.plant_id not in (select p.id from plants.plants p where p.brand = 'mock')
    union all select 'a login is new: do it again' where exists (select 1 from plants.logins l where l.id = any (logins) and not (l.account = any (accounts) and l.id = any (locked)))
    union all select 'test plant ' || c.plant || ' is claimed' from plants.claims c join plants.plants p on p.id = c.plant where p.brand = 'mock' and not (p.id = any (tester_plants))
    ) x);
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;

  -- what each account's money says
  for r in select a.id from billing.accounts a where a.id = any (accounts)
             and (a.user_id = any (users) or a.id in (select l.account from plants.logins l where l.id = any (logins))) order by a.id loop
    since := case when r.id = any (test_card) then test_card_until else live_since end;
    bad := concat_ws('; ', bad,
      case when billing.charge_open(r.id, now()) then 'account ' || r.id || ': a payment is under way' end,
      case when exists (select 1 from billing.invoices i where i.account = r.id and i.kind = 'owed' and i.status = 'open')
           then 'account ' || r.id || ': money is owed' end,
      case when exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = r.id and pa.dispute_open)
           then 'account ' || r.id || ': a dispute is open' end,
      case when (billing.account_status(r.id, now())).state in ('active', 'past_due') then 'account ' || r.id || ': a paid plan is running' end,
      case when (exists (select 1 from billing.invoices i where i.account = r.id and i.amount_minor > 0 and i.paid_at >= since)
             or exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
                         where i.account = r.id and pa.status not in ('failed', 'void') and coalesce(pa.settled_at, pa.created_at) >= since)
             or exists (select 1 from billing.old_references o where o.account = r.id and o.status <> 'failed' and o.settled_at >= since)
             or exists (select 1 from billing.refunds f where f.account = r.id and f.created_at >= since))
           then 'account ' || r.id || ': money taken on the live key, or a payment since then with no final answer' end);
    bad := nullif(bad, '');
  end loop;
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;

  code := left(md5(users::text || logins::text || plant_ids::text), 12);
  if confirm not in ('', code) then
    raise exception 'REFUSED, nothing changed: the list is not the one code % was printed for. Do the dry run again.', confirm;
  end if;
  execute kept_sql into kept_before using keep_plants, keep_logins;

  real_logins := array(select l.id from plants.logins l where not (l.id = any (logins)));
  other_users := array(select u.id from auth.users u where not (u.id = any (users)));
  gone_list := coalesce((select string_agg(w.label, e'\n  ' order by w.id) from pg_temp.cleanup_who w where w.stays is null), 'none');
  kept_list := coalesce((select string_agg(w.label || ': ' || w.stays, e'\n  ' order by w.id) from pg_temp.cleanup_who w where w.stays is not null), 'none');

  -- the logins, as their owners would remove them
  for r in select l.id, l.user_id from plants.logins l where l.id = any (logins) order by l.id loop
    perform set_config('request.jwt.claims', jsonb_build_object('sub', r.user_id, 'role', 'authenticated')::text, true);
    perform public.api_link_remove(r.id);
  end loop;
  perform set_config('request.jwt.claims', '', true);
  -- the plants: readings to the background delete, then the settings
  bad := (select string_agg('test plant ' || s.plant || ' is still chosen by account ' || s.account, '; ')
            from billing.seats s join plants.plants p on p.id = s.plant where p.brand = 'mock' and s.closed_at is null
             and not (p.id = any (tester_plants)));
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;
  for r in select x.id from unnest(plant_ids) x(id) order by x.id loop
    perform billing.purge_now(r.id, clock_timestamp());
    perform plants.purge(r.id);
  end loop;

  bad := (select string_agg('test plant ' || f.id || ' kept its readings: a payment is under way', '; ')
            from unnest(plant_ids) f(id) where not exists (select 1 from billing.plant_facts x where x.plant = f.id and x.history_purged_at is not null));
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;
  -- the accounts, as their owners would delete them
  for r in select x.id from unnest(users) x(id) order by x.id loop
    perform set_config('request.jwt.claims', jsonb_build_object('sub', r.id, 'role', 'authenticated')::text, true);
    perform public.api_account_delete();
  end loop;
  perform set_config('request.jwt.claims', '', true);
  if exists (select 1 from auth.users u where u.id = any (users)) then raise exception 'REFUSED, nothing changed: an account was not deleted'; end if;
  if (select count(*) from plants.logins l where l.id = any (real_logins)) <> cardinality(real_logins)
     or (select count(*) from auth.users u where u.id = any (other_users)) <> cardinality(other_users) then
    raise exception 'REFUSED, nothing changed: another login or account went at the same moment. Do it again.';
  end if;

  execute kept_sql into kept_after using keep_plants, keep_logins;
  if kept_after is distinct from kept_before then
    raise exception 'REFUSED, nothing changed: a row of a protected plant or login changed (% before, % after). It can be the owner''s own change at that moment: do it again.', kept_before, kept_after;
  end if;

  n_listed := (select count(*) from private.history_delete_queue q join plants.plants p on p.id = q.plant_id where p.brand = 'mock' and not (p.id = any (tester_plants)));
  n_settings := (select count(*) from public.plant_config x join plants.plants p on p.id = x.plant_id where p.brand = 'mock' and not (p.id = any (tester_plants)));
  report := format(e'%s test accounts, %s test logins, %s test plants (%s waiting for the readings delete, %s with settings kept until LET_GO_ON is 1).\nAccounts:\n  %s\nKept accounts:\n  %s\nLogins: %s.\nPlants: %s.\nKept, real testers: test logins %s, test plants %s.\n',
                   cardinality(users), cardinality(logins), cardinality(plant_ids), n_listed, n_settings, gone_list, kept_list, logins, plant_ids, tester_logins, tester_plants);
  if confirm = '' then raise exception 'DRY RUN, nothing changed. It would take: % Code: %', report, code; end if;
  raise notice 'DONE: %', report;
end $cleanup$;
-- what is left: 0 logins, and no plant to take, when the run above was for real. A real tester's test logins and
-- the test plants they list are not counted: they stay.
with tester as (select l.id from plants.logins l where (l.brand = 'mock' or lower(l.username) like '%@mock')
                  and not exists (select 1 from auth.users u where u.id = l.user_id and u.email ~* '^brynneprince98\+test[0-9]*@gmail\.com$')),
     test_plant as (select p.id from plants.plants p where p.brand = 'mock'
                     and not exists (select 1 from plants.login_plants lp where lp.plant = p.id and lp.login in (select id from tester)))
select (select count(*) from plants.logins where brand = 'mock' and id not in (select id from tester)) as test_logins,
       (select count(*) from plants.login_plants lp where lp.plant in (select id from test_plant)) as listed_test_plants,
       (select count(*) from private.history_delete_queue q where q.plant_id in (select id from test_plant)) as readings_waiting,
       (select count(*) from public.plant_config c where c.plant_id in (select id from test_plant)) as settings_left;
