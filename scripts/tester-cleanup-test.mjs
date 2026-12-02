#!/usr/bin/env node
// SOLAR-750: scripts/sql/go-live-tester-cleanup.sql on a local database at the newest migration
// (scripts/local-db.mjs refuses any other). Seeds test accounts with fake logins and plants beside
// real-like ones that carry the protected ids, a paying account among them, then checks: the dry run
// changes nothing, a real run takes the test rows and nothing else, a second run does nothing, and each
// thing that must refuse it does. Everything it makes is removed at the end.
// Exit 0: every check passed. Exit 1: a check failed or the SQL broke.
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { REPO, psql, PSQL, DB_ARGS, ENV } from './local-db.mjs';

const SCRIPT = readFileSync(path.join(REPO, 'scripts/sql/go-live-tester-cleanup.sql'), 'utf8');
let failed = 0;
const check = (pass, label, detail = '') => { if (!pass) failed++; console.log(`${pass ? 'ok  ' : 'FAIL'}  ${label}${pass || !detail ? '' : ': ' + detail}`); };
const run = (sql) => psql(sql, ['-At']);
const q = (sql) => { const r = run(sql); if (r.status !== 0) { console.error(r.stderr); process.exit(1); } return r.stdout.trim(); };
const cleanup = (code = '') => {
  const sql = SCRIPT.replace(/^  confirm constant text := ''/m, `  confirm constant text := '${code}'`);
  if (code && sql === SCRIPT) { console.error('the confirm line is not in the script'); process.exit(1); }
  const r = run(sql);
  return { ok: r.status === 0, text: r.stderr, left: r.stdout.trim(), code: (r.stderr.match(/Code: ([0-9a-f]{12})/) ?? [])[1] };
};

// users 1-3 are test accounts, 4 and 5 are real
const U = (n) => `00000750-0000-4000-8000-00000000000${n}`;
const REAL = ['d0adadfe-0000-4000-8000-000000000750', 'ac230374-0000-4000-8000-000000000750', '8b2d208c-0000-4000-8000-000000000750'];
const USERS = `array['${[1, 2, 3, 4, 5].map(U).join("','")}']::uuid[]`;
const FILL = (p) => `
  insert into public.readings (plant_id, sn, ts) select ${p}, 't750:' || ${p}, extract(epoch from date_trunc('minute', now()))::bigint - i * 60 from generate_series(1, 20) i;
  insert into public.strings (plant_id, sn, no, ts) select ${p}, 't750:' || ${p}, 1, extract(epoch from date_trunc('minute', now()))::bigint - i * 60 from generate_series(1, 20) i;
  insert into public.agg_minute (plant_id, ts) select ${p}, extract(epoch from date_trunc('minute', now()))::bigint - i * 60 from generate_series(1, 20) i;
  insert into public.agg_5m (plant_id, ts, n, n_poller) values (${p}, 1700000100, 5, 5);
  insert into public.plant_energy (plant_id, bucket, period) values (${p}, 'day', current_date);
  insert into public.plant_config (plant_id, tariff_import) values (${p}, 3.5) on conflict (plant_id) do update set tariff_import = 3.5;
  insert into public.config_changes (plant_id, field) values (${p}, 't750');
  insert into private.inverters (sn, plant_id) values ('t750:' || ${p}, ${p}) on conflict do nothing;
  insert into private.meta (sn, plant_id) values ('t750:' || ${p}, ${p}) on conflict do nothing;`;

// every table that names a plant, an account, a user or a login, and the column that does
const COLS = run(`select k.table_schema || '.' || k.table_name || ' ' || k.column_name || ' ' ||
    case when k.data_type = 'bigint' then 'plant' when k.column_name = 'user_id' then 'user'
         when k.column_name = 'login' or (k.table_name, k.column_name) in (('login_events', 'account_id'), ('inverters', 'account_id')) then 'login' else 'account' end
  from information_schema.columns k join pg_class c on c.oid = (quote_ident(k.table_schema) || '.' || quote_ident(k.table_name))::regclass
 where k.table_schema in ('public', 'private', 'billing', 'plants', 'history', 'msg') and c.relkind in ('r', 'p') and not c.relispartition
   and ((k.column_name in ('plant', 'plant_id') and k.data_type = 'bigint')
     or (k.column_name in ('account', 'user_id', 'login', 'account_id') and k.data_type = 'uuid'))`)
  .stdout.trim().split('\n').map((l) => l.split(' '));
const IDS = {
  plant: (only) => `(select id from plants.plants where vendor_id like 't750-${only}%')`,
  user: (only) => `(select id from auth.users where email like '${only === 'real' ? 't750-real%' : '%'}' and id = any (${USERS}))`,
  account: (only) => `(select a.id from billing.accounts a where a.user_id in ${IDS.user(only)})`,
  login: (only) => `(select l.id from plants.logins l where l.user_id in ${IDS.user(only)})`,
};
function clean() {
  const dels = [...COLS].sort((a, b) => (a[0] === 'plants.logins') - (b[0] === 'plants.logins'))
    .filter(([t]) => t !== 'billing.accounts' && t !== 'plants.logins');
  const r = run(`begin; set local session_replication_role = replica;
    delete from vault.secrets where id in (select refresh_secret_id from plants.logins where user_id = any (${USERS}));
    delete from billing.payment_attempts where invoice in (select id from billing.invoices where account in ${IDS.account('')});
    ${dels.map(([t, c, k]) => `delete from ${t} where ${c} in ${IDS[k]('')};`).join('\n')}
    delete from plants.logins where user_id = any (${USERS});
    delete from billing.accounts where user_id = any (${USERS});
    delete from plants.plants where vendor_id like 't750-%';
    delete from auth.users where id = any (${USERS});
    commit;`);
  if (r.status !== 0) { console.error('clean: ' + r.stderr); failed++; }
}
// the real side, row by row: every row of every table that names a real plant, account, user or login
const realRows = () => q(`select string_agg(x, e'\n' order by x) from (
  ${COLS.map(([t, c, k]) => `select '${t}.${c} ' || count(*) || ' ' || md5(coalesce(string_agg(r::text, e'\\n' order by r::text), '')) as x from ${t} r where r.${c} in ${IDS[k]('real')}`).join('\n union all ')}
  union all select 'plants ' || count(*) || md5(string_agg(p::text, '|' order by p.id)) from plants.plants p where vendor_id like 't750-real%'
  union all select 'attempts ' || count(*) || md5(string_agg(p::text, '|' order by p.id)) from billing.payment_attempts p
  union all select 'invoices ' || count(*) || md5(string_agg(p::text, '|' order by p.id)) from billing.invoices p
  union all select 'subscriptions ' || count(*) || md5(string_agg(p::text, '|' order by p.id)) from billing.subscriptions p
  union all select 'cards ' || count(*) || md5(string_agg(p::text, '|' order by p.id)) from billing.payment_methods p
  union all select 'users ' || count(*) || md5(string_agg(u::text, '|' order by u.id)) from auth.users u
  union all select 'secrets ' || count(*) || md5(string_agg(v::text, '|' order by v.id)) from vault.secrets v
    where v.id not in (select refresh_secret_id from plants.logins where brand = 'mock' and refresh_secret_id is not null)) y`);
const all = () => q(`select string_agg(x, e'\n' order by x) from (${[...new Set(COLS.map(([t]) => t))]
  .map((t) => `select '${t} ' || count(*) || ' ' || md5(coalesce(string_agg(r::text, e'\\n' order by r::text), '')) as x from ${t} r`).join('\n union all ')}) y`);
const testLeft = () => q(`select string_agg(x, ' ' order by x) from (
  ${COLS.filter(([t, , k]) => k === 'plant' && !['billing.plant_facts', 'billing.seats', 'private.history_delete_log', 'plants.now'].includes(t))
    .map(([t, c]) => `select '${t}' as x from ${t} r where r.${c} in ${IDS.plant('mock')}`).join('\n union ')}
  union select 'login' from plants.logins where brand = 'mock'
  union select 'secret' from vault.secrets where name like 'brand_refresh_%' and id not in (select refresh_secret_id from plants.logins where refresh_secret_id is not null)
  union select 'open choice' from billing.seats s where s.closed_at is null and s.plant in ${IDS.plant('mock')}) y`);

const others = q(`select (select count(*) from plants.logins where user_id <> all (${USERS})) + (select count(*) from plants.plants where vendor_id not like 't750-%')`);
if (others !== '0') { console.error('refusing to run: this database holds logins or plants that are not this test\'s'); process.exit(1); }

// SOLAR-749's off switch, when that migration is in: on while this runs, put back after
const letGo = q(`select value from public.app_config where key = 'LET_GO_ON'`);
const setLetGo = (v) => letGo !== '' && q(`update public.app_config set value = ${v} where key = 'LET_GO_ON'`);
setLetGo(1);

function seed() {
  clean();
  q(`begin;
    insert into auth.users (id, email, email_confirmed_at) values
      ('${U(1)}', 't750-listed@x.test', now()), ('${U(2)}', 'brynneprince98+test7@gmail.com', now()), ('${U(3)}', 'brynneprince98+test@gmail.com', now()),
      ('${U(4)}', 't750-real-paying@x.test', now()), ('${U(5)}', 't750-real-week@x.test', now());
    insert into private.test_users (user_id) values ('${U(1)}');
    -- the real plants, with the protected ids (a migration made those rows: the id guard is off here)
    set local session_replication_role = replica;
    insert into plants.plants (id, brand, vendor_id, time_zone, legacy) values
      (538820, 'sunsynk', 't750-real-1', 'Africa/Johannesburg', true), (495944, 'sunsynk', 't750-real-2', 'Africa/Johannesburg', true),
      (990750003, 'sunsynk', 't750-real-3', 'Africa/Johannesburg', true);
    set local session_replication_role = origin;
    select billing.account_of(u) from unnest(${USERS}) u;
    select plants.link_login(billing.account_of('${U(4)}'), 'sunsynk', 'real1@x.test', '[{"vendor_id":"t750-real-1","name":"Real 1"}]', p_id => '${REAL[0]}');
    select plants.link_login(billing.account_of('${U(5)}'), 'sunsynk', 'real2@x.test', '[{"vendor_id":"t750-real-2","name":"Real 2"}]', p_id => '${REAL[2]}');
    -- test accounts: one also has a real login with a real plant (it stays)
    select plants.link_login(billing.account_of('${U(1)}'), 'mock', 'export@mock', '[{"vendor_id":"t750-mock-1","name":"Fake 1"},{"vendor_id":"t750-mock-2","name":"Fake 2"}]');
    select plants.link_login(billing.account_of('${U(2)}'), 'mock', 'Solo@MOCK', '[{"vendor_id":"t750-mock-2","name":"Fake 2"}]');
    select plants.link_login(billing.account_of('${U(3)}'), 'mock', 'farm@mock', '[{"vendor_id":"t750-mock-3","name":"Fake 3"},{"vendor_id":"t750-mock-4","name":"Fake 4"}]');
    insert into plants.logins (id, account, user_id, brand, username) values
      ('${REAL[1]}', billing.account_of('${U(4)}'), '${U(4)}', 'sunsynk', 'real3@x.test'),
      ('00000750-0000-4000-8000-0000000000aa', billing.account_of('${U(1)}'), '${U(1)}', 'sunsynk', 'tester-real@x.test');
    insert into plants.login_plants (login, plant, plant_name) values ('${REAL[1]}', 495944, 'Real 2'), ('00000750-0000-4000-8000-0000000000aa', 990750003, 'Real 3');
    select private.refresh_store(id, 'token ' || id) from plants.logins where user_id = any (${USERS});
    -- choices: each account has its plants chosen
    insert into billing.seats (account, plant, chosen_at)
    select l.account, lp.plant, now() - interval '1 hour' from plants.logins l join plants.login_plants lp on lp.login = l.id
     where l.user_id = any (${USERS}) on conflict do nothing;
    update billing.accounts set trial_started_at = now() - interval '1 hour', trial_ends_at = now() + interval '6 days' where user_id in ('${U(5)}', '${U(2)}');
    update billing.accounts set trial_started_at = now() - interval '40 days', trial_ends_at = now() - interval '33 days' where user_id = '${U(1)}';
    -- the paying account, with its bill and payment; a test account whose cancelled plan is over, with its own payment
    with s as (insert into billing.subscriptions (account, plan, currency, interval, amount_minor, status, started_at, billing_day, period_start, period_end, cancel_at_period_end)
        select billing.account_of(u), 'home', 'ZAR', 'month', 9900, 'active', now() - interval '40 days', 1, now() - case when c then interval '40 days' else interval '3 days' end, now() + case when c then interval '-10 days' else interval '27 days' end, c
          from (values ('${U(4)}'::uuid, false), ('${U(3)}'::uuid, true)) v(u, c) returning id, account),
      i as (insert into billing.invoices (account, subscription, kind, status, plan, interval, amount_minor, currency, created_at, paid_at)
        select account, id, 'purchase', 'paid', 'home', 'month', 9900, 'ZAR', now() - interval '3 days', now() - interval '3 days' from s returning id, account),
      m as (insert into billing.payment_methods (account, provider, auth_ref, reusable, last4) select account, 'paystack', 't750-' || account, true, '4081' from s returning id, account)
    insert into billing.payment_attempts (invoice, reference, provider, channel, amount_minor, currency, status, created_at)
    select i.id, 't750-' || i.id, 'paystack', 'card_page', 9900, 'ZAR', 'success', now() - interval '3 days' from i;
    select set_config('billing.guarded', 'on', true);
    do $$ declare p bigint; begin
      for p in select id from plants.plants where vendor_id like 't750-%' order by id loop
        ${FILL('p')}
      end loop;
    end $$;
    commit;`);
}

// ---- the refusals: each on a fresh seed with one thing wrong; nothing at all changes
const refuses = (label, setup, want) => {
  seed();
  q(setup);
  const before = all();
  const dry = cleanup();
  check(!dry.ok && dry.text.includes('REFUSED') && want.test(dry.text) && !dry.code, `${label}: refused`, dry.text.slice(0, 300));
  const real = cleanup('000000000000');
  check(!real.ok && real.text.includes('REFUSED') && all() === before, `${label}: nothing changed, also with a code`, real.text.slice(0, 200));
};
const mockLogin = `(select id from plants.logins where username = 'export@mock')`;
refuses('a protected plant among the test plants', `set session_replication_role = replica; update plants.plants set brand = 'mock' where id = 538820`, /plant 538820 is protected/);
refuses('a test login that lists a protected plant', `insert into plants.login_plants (login, plant) values (${mockLogin}, 495944)`, /lists protected plant 495944/);
for (const l of REAL) refuses(`protected login ${l.slice(0, 8)} with a test username`,
  `update plants.logins set username = 'x@mock' where id = '${l}'`, new RegExp(`login ${l} is protected`));
refuses('protected login of brand mock', `update plants.logins set brand = 'mock' where id = '${REAL[0]}'`, /is protected/);
refuses('a test login on an owner\'s account', `insert into plants.logins (account, user_id, brand, username) values (billing.account_of('${U(5)}'), '${U(5)}', 'mock', 'x@mock')`, /not on a test account/);
refuses('a tester\'s email not confirmed', `update auth.users set email_confirmed_at = null where id = '${U(2)}'`, /not on a test account/);
refuses('a test login that lists a real plant', `insert into plants.login_plants (login, plant) values (${mockLogin}, 990750003)`, /lists a real plant/);
refuses('a test plant on a real login', `insert into plants.login_plants (login, plant) select '${REAL[0]}', id from plants.plants where vendor_id = 't750-mock-1'`, /is on another login/);
refuses('a claimed test plant', `insert into plants.claims (account, plant) select billing.account_of('${U(5)}'), id from plants.plants where vendor_id = 't750-mock-1'`, /is claimed/);
refuses('a test plant chosen with no login', `insert into billing.seats (account, plant, chosen_at) select billing.account_of('${U(5)}'), id, now() from plants.plants where vendor_id = 't750-mock-1'`, /is still chosen/);
refuses('a tester\'s plan that renews', `update billing.subscriptions set cancel_at_period_end = false, period_end = now() + interval '5 days' where account = billing.account_of('${U(3)}')`, /a paid plan is running/);
refuses('a tester\'s cancelled plan with days left', `update billing.subscriptions set period_end = now() + interval '5 days' where account = billing.account_of('${U(3)}')`, /a paid plan is running/);
refuses('a test login on a real plant\'s inverter', `update private.inverters set account_id = ${mockLogin} where plant_id = 990750003`, /is on an inverter of plant 990750003/);
refuses('a tester\'s payment under way', `update billing.payment_attempts set status = 'unknown', channel = 'saved_card', created_at = now()
  where invoice in (select id from billing.invoices where account = billing.account_of('${U(3)}'))`, /a payment is under way/);
refuses('a tester\'s open dispute', `update billing.payment_attempts set dispute_open = true
  where invoice in (select id from billing.invoices where account = billing.account_of('${U(3)}'))`, /a dispute is open/);
refuses('money a tester owes', `insert into billing.invoices (account, kind, plan, amount_minor, currency, created_at) values (billing.account_of('${U(3)}'), 'owed', 'home', 9900, 'ZAR', now())`, /money is owed/);

// ---- the run
seed();
const real0 = realRows();
const all0 = all();
const dry = cleanup();
check(!dry.ok && /DRY RUN, nothing changed/.test(dry.text) && !!dry.code, 'the default is a dry run, which ends in an error and a code', dry.text.slice(0, 400));
check(/3 test logins, 4 test plants/.test(dry.text), 'the dry run lists 3 logins and 4 plants', dry.text.slice(0, 200));
check(all() === all0, 'the dry run changed nothing');
const wrong = cleanup('0123456789ab');
check(!wrong.ok && /REFUSED/.test(wrong.text) && all() === all0, 'a code from another list is refused, nothing changed');
const done = cleanup(dry.code);
check(done.ok && /DONE: 3 test logins, 4 test plants/.test(done.text), 'the real run finishes', done.text.slice(0, 400));
check(done.left === '0|0|4|0', 'it reports 0 logins, 0 listed, 4 waiting, 0 settings', done.left);
q('call private.history_delete_run()');
const left = testLeft();
check(left === '', 'test logins, tokens, lists, choices, readings and settings are gone', left);
const real1 = realRows();
check(real1 === real0, 'every real, protected and paying row is the same, counts and content',
  real1.split('\n').filter((l) => !real0.includes(l)).join('; '));
check(q(`select count(*) from plants.logins where username = 'tester-real@x.test' and refresh_secret_id in (select id from vault.secrets)`) === '1'
  && q(`select count(*) from public.readings where plant_id = 990750003`) === '20', 'a test account\'s real login, its token and its real plant\'s readings stay');
check(q(`select count(*) from billing.accounts where user_id = any (${USERS})`) === '5', 'the five accounts stay');

const all2 = all();
const again = cleanup();
check(again.ok && /Nothing to do/.test(again.text) && all() === all2, 'a second run does nothing', again.text.slice(0, 200));
const againCode = cleanup(dry.code);
check(againCode.ok && /Nothing to do/.test(againCode.text) && all() === all2, '... also with the old code');

// ---- a link under way when the clean-up starts: it waits for the link, then refuses (the plant is on a new login)
seed();
const before = all();
const linking = spawn(PSQL, ['-X', '-q', '-v', 'ON_ERROR_STOP=1', ...DB_ARGS], { env: ENV });
const linked = new Promise((ok) => linking.on('close', ok));
linking.stdin.end(`begin; select id from plants.plants where vendor_id = 't750-mock-1' for update;
  insert into plants.logins (id, account, user_id, brand, username) values ('00000750-0000-4000-8000-0000000000bb', billing.account_of('${U(5)}'), '${U(5)}', 'mock', 'late@mock');
  insert into plants.login_plants (login, plant) select '00000750-0000-4000-8000-0000000000bb', id from plants.plants where vendor_id = 't750-mock-1';
  select pg_sleep(2); commit;`);
await new Promise((ok) => setTimeout(ok, 700));
const raced = cleanup();
await linked;
check(!raced.ok && /REFUSED/.test(raced.text) && /a login is new|not on a test account/.test(raced.text), 'a link under way: the clean-up waits for it, then refuses', raced.text.slice(0, 300));
check(before !== all() && q(`select count(*) from private.history_delete_queue q where q.plant_id in ${IDS.plant('mock')}`) === '0', '... no reading is listed for delete');

clean();
setLetGo(letGo);
console.log(failed ? `tester clean-up: ${failed} FAILED` : 'tester clean-up: all held');
process.exit(failed ? 1 : 0);
