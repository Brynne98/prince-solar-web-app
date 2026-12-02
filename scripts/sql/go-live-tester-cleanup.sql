-- Go-live clean-up (SOLAR-267, SOLAR-270, SOLAR-750): the test logins and the test plants go.
--
-- Picks: logins of brand mock whose username ends @mock; plants of brand mock (since 0283 they have
-- our own ids, no longer 900000000 to 900999999). Test accounts: users in private.test_users, or with
-- the confirmed email brynneprince98+test or +testN at gmail.com.
-- Goes, each by the app's own function: the logins with their plant lists, events, vault tokens and
-- unsent emails, and the choices on those plants (api_link_remove); the plants' readings
-- (billing.purge_now lists the plant, private.history_delete_run deletes in the background); the
-- plants' settings (plants.purge; from SOLAR-749 on, only while LET_GO_ON is 1).
-- Stays: the test accounts with any real login and plant, plans, bills, payments and cards (no table
-- tells a test-mode payment from a live one), and each plant's id row (SOLAR-749).
--
-- Refuses as a whole, and says why, when a pick or its effect touches plants 538820 or 495944 or logins
-- d0adadfe, ac230374, 8b2d208c; when a test login is not on a test account, or lists a real plant;
-- when anything else still reaches a test plant; when a picked account has a payment under way, money
-- owed, an open dispute, or a paid plan running (also one cancelled that has days left).
--
-- One statement, so all or nothing. The DRY RUN is the default: it does the whole job, then ends with
-- the error "DRY RUN, nothing changed", which undoes it and shows the report. For real, on a say-so only:
-- put the code that report ends with in `confirm`. It only runs for exactly the logins and plants the
-- dry run listed. Take the tester secrets off first (DEPLOY.md), or a tester can link again.
--   supabase db query --linked -f scripts/sql/go-live-tester-cleanup.sql
--   sed "s/^  confirm constant text := ''/  confirm constant text := '<code>'/" scripts/sql/go-live-tester-cleanup.sql > <a temp file>
--   supabase db query --linked -f <that file>
do $cleanup$
declare
  confirm constant text := '';
  keep_plants constant bigint[] := '{538820,495944}';
  keep_logins constant text := '^(d0adadfe|ac230374|8b2d208c)';
  -- every row of the kept plants and logins that must be the same after as before. Not here: what the
  -- reader itself writes each minute (readings, a login's tokens and times, a plant's version).
  kept_sql constant text := $q$
    select md5(coalesce(string_agg(x.r, e'\n' order by x.r), '')) || ' ' || count(*) from (
      select 'plant ' || p.id || p.brand || p.vendor_id as r from plants.plants p where p.id = any ($1)
      union all select 'login ' || l.id || coalesce(l.account::text, '') || l.user_id || l.username || l.kind || (l.refresh_secret_id is null)
        from plants.logins l where l.id::text ~ $2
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
  plant_ids bigint[];
  bad text;
  code text;
  report text;
  r record;
  n_listed int;
  n_settings int := 0;
  -- a plant with anything left to take
  todo_sql constant text := $q$
    select array(select p.id from plants.plants p where p.brand = 'mock'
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

  -- locked before anything is read, in the app's order (logins, accounts, plants, each by id): a link,
  -- a claim or a choice under way ends first, and a new one waits until this is over
  for r in select l.id from plants.logins l where l.brand = 'mock' or lower(l.username) like '%@mock' order by l.id loop
    perform pg_advisory_xact_lock(1, hashtext(r.id::text));
  end loop;
  accounts := array(select a.id from billing.accounts a
                     where a.id in (select l.account from plants.logins l where l.brand = 'mock' or lower(l.username) like '%@mock')
                        or a.id in (select s.account from billing.seats s join plants.plants p on p.id = s.plant where p.brand = 'mock' and s.closed_at is null)
                     order by a.id);
  for r in select x.id from unnest(accounts) x(id) loop perform billing.lock_account(r.id); end loop;
  perform billing.lock_plants(array(select p.id from plants.plants p where p.brand = 'mock'));

  logins := array(select l.id from plants.logins l where l.brand = 'mock' or lower(l.username) like '%@mock' order by l.id);
  execute todo_sql into plant_ids;
  if cardinality(logins) = 0 and cardinality(plant_ids) = 0 then
    raise notice 'Nothing to do: no test login, and no test plant with anything left.';
    return;
  end if;

  -- what the pick may not hold
  bad := (select string_agg(x.why, '; ' order by x.why) from (
    select 'login ' || l.id || ' is protected' as why from plants.logins l where l.id = any (logins) and l.id::text ~ keep_logins
    union all select 'plant ' || p.id || ' is protected' from plants.plants p where p.brand = 'mock' and p.id = any (keep_plants)
    union all select 'login ' || lp.login || ' lists protected plant ' || lp.plant from plants.login_plants lp
      where lp.login = any (logins) and lp.plant = any (keep_plants)
    union all select 'plant ' || p.id || ' has an old id' from plants.plants p where p.brand = 'mock' and p.legacy
    union all select 'login ' || l.id || ': brand, kind and username disagree' from plants.logins l
      where l.id = any (logins) and (l.brand <> 'mock' or l.kind <> 'login' or lower(l.username) not like '%@mock')
    union all select 'login ' || l.id || ' is not on a test account' from plants.logins l join auth.users u on u.id = l.user_id
      where l.id = any (logins) and u.id not in (select t.user_id from private.test_users t)
        and not (u.email_confirmed_at is not null and u.email ~* '^brynneprince98\+test[0-9]*@gmail\.com$')
    union all select 'login ' || l.id || ': its account is another user''s' from plants.logins l left join billing.accounts a on a.id = l.account
      where l.id = any (logins) and a.user_id is distinct from l.user_id
    union all select 'login ' || lp.login || ' lists a real plant, ' || lp.plant from plants.login_plants lp join plants.plants p on p.id = lp.plant
      where lp.login = any (logins) and p.brand <> 'mock'
    union all select 'test plant ' || lp.plant || ' is on another login, ' || lp.login from plants.login_plants lp join plants.plants p on p.id = lp.plant
      where p.brand = 'mock' and not (lp.login = any (logins))
    union all select 'login ' || i.account_id || ' is on an inverter of plant ' || coalesce(i.plant_id::text, '?') from private.inverters i
      where i.account_id = any (logins) and i.plant_id not in (select p.id from plants.plants p where p.brand = 'mock')
    union all select 'a login is new: do it again' where exists (select 1 from plants.logins l where l.id = any (logins) and not (l.account = any (accounts)))
    union all select 'test plant ' || c.plant || ' is claimed' from plants.claims c join plants.plants p on p.id = c.plant where p.brand = 'mock'
    ) x);
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;

  -- what each account's money says
  for r in select x.id from unnest(accounts) x(id) loop
    bad := concat_ws('; ', bad,
      case when billing.charge_open(r.id, now()) then 'account ' || r.id || ': a payment is under way' end,
      case when exists (select 1 from billing.invoices i where i.account = r.id and i.kind = 'owed' and i.status = 'open')
           then 'account ' || r.id || ': money is owed' end,
      case when exists (select 1 from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = r.id and pa.dispute_open)
           then 'account ' || r.id || ': a dispute is open' end,
      case when (billing.account_status(r.id, now())).sub is not null then 'account ' || r.id || ': a paid plan is running' end);
    bad := nullif(bad, '');
  end loop;
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;

  code := left(md5(logins::text || plant_ids::text), 12);
  if confirm not in ('', code) then
    raise exception 'REFUSED, nothing changed: the list is not the one code % was printed for. Do the dry run again.', confirm;
  end if;
  execute kept_sql into kept_before using keep_plants, keep_logins;

  -- the logins, as their owners would remove them
  for r in select l.id, l.user_id from plants.logins l where l.id = any (logins) order by l.id loop
    perform set_config('request.jwt.claims', jsonb_build_object('sub', r.user_id, 'role', 'authenticated')::text, true);
    perform public.api_link_remove(r.id);
  end loop;
  perform set_config('request.jwt.claims', '', true);
  -- the plants: readings to the background delete, then the settings
  bad := (select string_agg('test plant ' || s.plant || ' is still chosen by account ' || s.account, '; ')
            from billing.seats s join plants.plants p on p.id = s.plant where p.brand = 'mock' and s.closed_at is null);
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;
  for r in select x.id from unnest(plant_ids) x(id) order by x.id loop
    perform billing.purge_now(r.id, clock_timestamp());
    perform plants.purge(r.id);
  end loop;

  bad := (select string_agg('test plant ' || f.id || ' kept its readings: a payment is under way', '; ')
            from unnest(plant_ids) f(id) where not exists (select 1 from billing.plant_facts x where x.plant = f.id and x.history_purged_at is not null));
  if bad is not null then raise exception 'REFUSED, nothing changed: %', bad; end if;
  execute kept_sql into kept_after using keep_plants, keep_logins;
  if kept_after is distinct from kept_before then
    raise exception 'REFUSED, nothing changed: a row of a protected plant or login changed (% before, % after). It can be the owner''s own change at that moment: do it again.', kept_before, kept_after;
  end if;

  n_listed := (select count(*) from private.history_delete_queue q join plants.plants p on p.id = q.plant_id where p.brand = 'mock');
  n_settings := (select count(*) from public.plant_config x join plants.plants p on p.id = x.plant_id where p.brand = 'mock');
  report := format('%s test logins, %s test plants (%s waiting for the readings delete, %s with settings kept until LET_GO_ON is 1). Logins: %s. Plants: %s.',
                   cardinality(logins), cardinality(plant_ids), n_listed, n_settings, logins, plant_ids);
  if confirm = '' then raise exception 'DRY RUN, nothing changed. It would take: % Code: %', report, code; end if;
  raise notice 'DONE: %', report;
end $cleanup$;
-- what is left: 0 logins, and no plant to take, when the run above was for real
select (select count(*) from plants.logins where brand = 'mock') as test_logins,
       (select count(*) from plants.login_plants lp join plants.plants p on p.id = lp.plant where p.brand = 'mock') as listed_test_plants,
       (select count(*) from private.history_delete_queue q join plants.plants p on p.id = q.plant_id where p.brand = 'mock') as readings_waiting,
       (select count(*) from public.plant_config c join plants.plants p on p.id = c.plant_id where p.brand = 'mock') as settings_left;
