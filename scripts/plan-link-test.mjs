#!/usr/bin/env node
// SOLAR-768 sign-up links. LOCAL database only (STATE_DB_URL, local-db.mjs): the checks in
// scripts/sql/plan-link-tests.sql, rolled back, then races in two live connections. In each the second is
// seen blocked on the first (pg_blocking_pids) before that one commits. Rows made here go at the end.
// Exit 0: all passed.
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { REPO, psql, said, session, STEP_MS } from './local-db.mjs';

const one = psql(['begin;', readFileSync(path.join(REPO, 'scripts/sql/plan-link-tests.sql'), 'utf8'), 'rollback;'].join('\n'));
console.log((one.stderr || '').split('\n').filter((l) => /FAIL|checks,|ERROR|CONTEXT|LINE/.test(l)).join('\n') || '(no output)');
const sqlOk = one.status === 0 && /\d+ checks, 0 failed/.test(one.stderr);

const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const sql = (q) => {
  const r = psql(q, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr.trim().split('\n')[0]);
  return r.stdout.trim().split('\n').pop();
};
const users = [], links = [];
const person = () => {
  const u = randomUUID();
  users.push(u);
  sql(`insert into auth.users (id, email, created_at) values ('${u}', 'race-${u}@links.test', now()); select billing.account_of('${u}')`);
  return u;
};
const as = (u) => `select set_config('request.jwt.claims', '{"sub":"${u}"}', false);`;
const acct = (u) => `(select id from billing.accounts where user_id = '${u}')`;
const claim = (u, t) => `${as(u)} select 'got:' || (public.api_plan_link_claim('${t}', '${u}')->>'result');`;
const cancel = (id) => `${as(admin)} select 'got:' || (public.admin_link_cancel('${id}')->'links'->0->>'status');`;
let nth = 992000000;
const linkup = (u) => `select 'got:' || (plants.link_login(${acct(u)}, 'sunsynk', 'race-${u}@mail.test', '[{"id":${++nth},"name":"R"}]') is not null);`;

const soon = (id) => sql(`update billing.plan_links set expires_at = clock_timestamp() + interval '2 seconds', link_by = case when claimed_at is not null then clock_timestamp() + interval '2 seconds' end where id = '${id}' returning 1`);

// hold: how long the first stays open once the second is seen waiting on it
async function overlap(first, second, hold = 0) {
  const f = session(), s = session();
  const limits = `set statement_timeout = '15s'; set lock_timeout = '10s';`;
  try {
    f.send(`${limits} begin;\n${first}\nselect 'first=' || pg_backend_pid();`);
    const fp = await said(f, 'first');
    s.send(`${limits} begin; select 'second=' || pg_backend_pid();`);
    const sp = await said(s, 'second');
    s.end(`${second}\ncommit;`);
    for (const end = Date.now() + STEP_MS; ; await wait(20)) {
      if (sql(`select ${fp} = any(pg_blocking_pids(${sp}))`) === 't') break;
      if (Date.now() > end) throw new Error('the second never waited for the first');
    }
    await wait(hold);
    f.end('commit;');
    await Promise.all([f.done, s.done]);
    const got = (x) => x.code === 0 ? (x.out.match(/^got:(.*)$/m) || [])[1] : x.err.trim().split('\n')[0].replace(/^.*ERROR:\s*/, '');
    return `${got(f)} | ${got(s)}`;
  } finally { await Promise.all([f.stop(), s.stop()]); }
}
const is = (got, want) => { if (got !== want) throw new Error(`got ${got}, want ${want}`); };
const grants = (u) => sql(`select count(*) from billing.grants where account = ${acct(u)}`);
const status = (id) => sql(`select billing.plan_link_status(l) || ':' || (l.started_at is not null) from billing.plan_links l where id = '${id}'`);

const admin = person();
sql(`insert into private.admins (user_id) values ('${admin}') returning 1`);
const make = () => {
  const id = randomUUID();
  links.push(id);
  return { id, t: sql(`${as(admin)} select split_part(public.admin_link_make('${id}', 'Race', 'family', 6, 7)->'links'->0->>'url', '#plan=', 2)`) };
};

const races = {
  'two people claim one link: one has it': async () => {
    const a = person(), b = person(), l = make();
    is(await overlap(claim(a, l.t), claim(b, l.t)), 'claimed | used');
    is(sql(`select claimed_by = ${acct(a)} from billing.plan_links where id = '${l.id}'`), 't');
  },
  'two people with inverters: one plan is given': async () => {
    const a = person(), b = person(), l = make();
    sql(linkup(a)); sql(linkup(b));
    is(await overlap(claim(a, l.t), claim(b, l.t)), 'claimed | used');
    is(grants(a) + grants(b), '10');
  },
  'one person, two tabs: once': async () => {
    const a = person(), l = make();
    is(await overlap(claim(a, l.t), claim(a, l.t)), 'claimed | yours');
  },
  'one person, two links: the second is not spent': async () => {
    const a = person(), l = make(), m = make();
    is(await overlap(claim(a, l.t), claim(a, m.t)), 'claimed | has_link');
    is(status(m.id), 'open:false');
  },
  'cancelled while it is claimed: the claim stands, then it is cancelled': async () => {
    const a = person(), l = make();
    is(await overlap(claim(a, l.t), cancel(l.id)), 'claimed | cancelled');
    is(status(l.id), 'cancelled:false');
  },
  'claimed while it is cancelled: no': async () => {
    const a = person(), l = make();
    is(await overlap(cancel(l.id), claim(a, l.t)), 'cancelled | cancelled');
    is(sql(`select claimed_by is null from billing.plan_links where id = '${l.id}'`), 't');
  },
  'cancelled while the inverter is linked: too late': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    is(await overlap(linkup(a), cancel(l.id)), 'true | started');
    is(grants(a), '1');
  },
  'the inverter linked while it is cancelled: linked, no plan': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    is(await overlap(cancel(l.id), linkup(a)), 'cancelled | true');
    is(grants(a), '0');
  },
  'claimed while the inverter is linked: started once': async () => {
    const a = person(), l = make();
    is(await overlap(linkup(a), claim(a, l.t)), 'true | claimed');
    is(grants(a), '1');
  },
  'the inverter linked while it is claimed: started once': async () => {
    const a = person(), l = make();
    is(await overlap(claim(a, l.t), linkup(a)), 'claimed | true');
    is(grants(a), '1');
  },
  'two opens of the app start it: once': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    // linked with the start held back, so the opens do it
    sql(`begin; select billing.begin_attempt((billing.start_checkout(${acct(a)}, 'home', 'month', null, '{}')->>'invoice')::uuid, 'card_page'); ${linkup(a)}
      update billing.payment_attempts pa set status = 'failed' from billing.invoices i where i.id = pa.invoice and i.account = ${acct(a)}; commit; select 1`);
    const open = `${as(a)} select 'got:' || (public.api_account_state()->>'state');`;
    is(await overlap(open, open), 'active | active');
    is(grants(a), '1');
  },
  'a plan given by hand while it is claimed: one plan': async () => {
    const a = person(), l = make(); sql(linkup(a));
    const give = `select 'got:' || (billing.given_plan(${acct(a)}, 'give', now() + interval '6 months', 5, 'race', false)->>'action');`;
    is(await overlap(give, claim(a, l.t)), 'give | has_plan');
    is(status(l.id), 'open:false');
  },
  'a checkout opens a card page while it is claimed: not spent': async () => {
    const a = person(), l = make();
    const inv = sql(`select billing.start_checkout(${acct(a)}, 'home', 'month', null, '{}')->>'invoice'`);
    is(await overlap(`select 'got:' || (billing.begin_attempt('${inv}', 'card_page') is not null);`, claim(a, l.t)), 'true | payment_open');
    is(status(l.id), 'open:false');
  },
  'the account is deleted while its link is cancelled': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    const r = await overlap(`${as(a)} select 'got:' || (public.api_account_delete()->>'deleted');`, cancel(l.id));
    is(r, 'true | started');
  },
  // the end passes while the second waits for a lock: what counts is the clock once it has it
  'the end passes while the inverter link waits: linked, no plan': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    soon(l.id);
    is(await overlap(`select 'got:held' from (select billing.lock_account(${acct(a)})) x;`, linkup(a), 2500), 'held | true');
    is(grants(a), '0'); is(status(l.id), 'expired:false');
  },
  'the end passes while a claim waits: expired': async () => {
    const a = person(), l = make();
    soon(l.id);
    is(await overlap(`select 'got:held' from billing.plan_links where id = '${l.id}' for update;`, claim(a, l.t), 2500), 'held | expired');
    is(sql(`select claimed_by is null from billing.plan_links where id = '${l.id}'`), 't');
  },
  'the end passes while a poll that finds the inverter waits: not started': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    // a login that lists nothing; a poll finds its plant
    sql(linkup(a).replace(/\[.*\]'/, "[]'"));
    const poll = `select 'got:' || (plants.list_seen((select id from plants.logins where account = ${acct(a)}), '[{"id":${++nth}}]') is not null);`;
    soon(l.id);
    is(await overlap(`select 'got:held' from (select billing.lock_account(${acct(a)})) x;`, poll, 2500), 'held | true');
    is(sql(`${as(a)} select public.api_account_state()->>'state'`), 'none');
    is(grants(a), '0');
  },
  'a poll finds the inverter in time, the app opened after the end: started': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    sql(linkup(a).replace(/\[.*\]'/, "[]'"));
    sql(`select plants.list_seen((select id from plants.logins where account = ${acct(a)}), '[{"id":${++nth}}]')`);
    sql(`update billing.plan_links set link_by = now() where id = '${l.id}' returning 1`);
    is(sql(`${as(a)} select public.api_account_state()->>'state'`), 'active');
    is(grants(a), '1');
  },
  'linked in time, a payment in flight, the app opened after the end: started': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    sql(`begin; select billing.begin_attempt((billing.start_checkout(${acct(a)}, 'home', 'month', null, '{}')->>'invoice')::uuid, 'card_page'); ${linkup(a)}
      update billing.payment_attempts pa set status = 'failed' from billing.invoices i where i.id = pa.invoice and i.account = ${acct(a)}; commit; select 1`);
    soon(l.id);
    is(await overlap(`select 'got:held' from (select billing.lock_account(${acct(a)})) x;`, `${as(a)} select 'got:' || (public.api_account_state()->>'state');`, 2500), 'held | active');
    is(grants(a), '1');
  },
  'linked just before the end, the job at the end: started, not lapsed': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    soon(l.id);
    const f = session();
    try {
      f.send(`begin; ${linkup(a)} select 'f=' || 1;`); await said(f, 'f');
      await wait(2200);
      sql('select billing.plan_link_names_trim()');     // past the end: steps over the row that is being linked
      f.end('commit;'); await f.done;
      is(`${f.code}`, '0');
    } finally { await f.stop(); }
    is(grants(a), '1'); is(status(l.id), 'used:true');
  },
  'the job marks the end while the inverter is linked: linked, no plan': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    sql(`update billing.plan_links set link_by = now() where id = '${l.id}' returning 1`);
    is(await overlap(`select 'got:' || (billing.plan_link_names_trim() >= 0);\nselect billing.lock_account(${acct(a)});`, linkup(a)), 'true | true');
    is(grants(a), '0');
  },
  'two tabs say it: told once, no error': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    sql(`update billing.plan_links set link_by = now() where id = '${l.id}' returning 1`);
    const tell = `${as(a)} select 'got:' || (public.api_plan_link_told() is not null);`;
    is(sql(`${as(a)} select public.api_account_state()->>'plan_link_over'`), 'true');
    is(await overlap(tell, tell), 'true | true');
    is(sql(`${as(a)} select public.api_account_state()->>'plan_link_over'`), 'false');
  },
  'two owners each try the other\'s ended link: no deadlock': async () => {
    const a = person(), b = person(), l = make(), m = make(); sql(claim(a, l.t)); sql(claim(b, m.t));
    sql(`update billing.plan_links set link_by = now() where id in ('${l.id}', '${m.id}') returning 1`);
    const f = session(), s = session();
    f.send(`begin; ${claim(a, m.t)} select 'first=' || 1;`); await said(f, 'first');
    s.send(`set lock_timeout = '3s'; begin; ${claim(b, l.t)} select 'second=' || 1;`); await said(s, 'second');
    f.end('commit;'); s.end('commit;'); await Promise.all([f.done, s.done]);
    is(`${f.code} ${s.code}`, '0 0');
  },
  'the name job and another locker in id order: no deadlock': async () => {
    // the higher id is the older row: a scan meets it first
    const lo = '00000000-0000-4000-8000-000000000001', hi = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
    for (const id of [hi, lo]) { links.push(id); sql(`${as(admin)} select public.admin_link_make('${id}', 'Race', 'home', 6, 7)`); }
    sql(`update billing.plan_links set created_at = now() - interval '200 days', expires_at = now() - interval '100 days' where id in ('${lo}', '${hi}') returning 1`);
    sql(`delete from private.jobs_lease returning 1`.replace(' returning 1', '; select 1'));
    const z = session(), j = session(), o = session();
    const blocked = async (pid) => { for (const end = Date.now() + STEP_MS; Date.now() < end; await wait(20)) if (sql(`select cardinality(pg_blocking_pids(${pid})) > 0`) === 't') return; throw new Error('never waited'); };
    try {
      z.send(`begin; select 1 from billing.plan_links where id = '${lo}' for update; select 'z=' || 1;`); await said(z, 'z');
      o.send(`begin; select 'o=' || pg_backend_pid();`); const op = await said(o, 'o');
      o.send(`select 1 from billing.plan_links where id in ('${lo}', '${hi}') order by id for update; commit;`); await blocked(op);
      j.send(`set enable_indexscan = off; set enable_bitmapscan = off; begin; select 'j=' || pg_backend_pid();`); await said(j, 'j');
      j.send(`select billing.plan_link_names_trim(); select 'through=' || 1; commit;`); await said(j, 'through');   // past the held rows, no wait
      z.end('commit;'); j.end(''); o.end('');
      await Promise.all([z.done, j.done, o.done]);
      is(`${j.code} ${o.code} ${(j.err + o.err).includes('deadlock')}`, '0 0 false');
    } finally { await Promise.all([z.stop(), j.stop(), o.stop()]); }
  },
  'an account is deleted while the name job runs: no deadlock': async () => {
    const a = person();
    const lo = '00000000-0000-4000-8000-000000000002', hi = 'ffffffff-ffff-4fff-8fff-fffffffffffe';
    for (const id of [lo, hi]) { links.push(id); sql(`${as(admin)} select public.admin_link_make('${id}', 'Race', 'home', 6, 7)`); }
    // lo: cancelled long ago (its name goes); hi: claimed, its time over (to be marked)
    sql(`update billing.plan_links set claimed_at = now() - interval '200 days', link_by = now() - interval '170 days', claimed_by = ${acct(a)},
           cancelled_at = now() - interval '100 days', cancelled_by = '${admin}', cancel_reason = 'admin' where id = '${lo}';
      update billing.plan_links set claimed_at = now() - interval '40 days', link_by = now() - interval '10 days', claimed_by = ${acct(a)} where id = '${hi}'; select 1`);
    const z = session(), j = session(), o = session();
    const blocked = async (pid) => { for (const end = Date.now() + STEP_MS; Date.now() < end; await wait(20)) if (sql(`select cardinality(pg_blocking_pids(${pid})) > 0`) === 't') return; throw new Error('never waited'); };
    try {
      z.send(`begin; select 1 from billing.plan_links where id = '${lo}' for update; select 'z=' || 1;`); await said(z, 'z');
      o.send(`begin; ${as(a)} select 'o=' || pg_backend_pid();`); const op = await said(o, 'o');
      o.send(`select public.api_account_delete(); commit;`); await blocked(op);
      j.send(`begin; select 'j=' || pg_backend_pid();`); await said(j, 'j');
      j.send(`select billing.plan_link_names_trim(); select 'through=' || 1; commit;`); await said(j, 'through');   // past the held rows, no wait
      z.end('commit;'); j.end(''); o.end('');
      await Promise.all([z.done, j.done, o.done]);
      is(`${j.code} ${o.code} ${(j.err + o.err).includes('deadlock')}`, '0 0 false');
    } finally { await Promise.all([z.stop(), j.stop(), o.stop()]); }
  },
  // the payment has marked the newer claim and wants the older; the job has the older and meets the newer
  'a payment ends claims while the name job runs: no deadlock, what it skips waits a day': async () => {
    const a = person();
    const lo = '00000000-0000-4000-8000-000000000003', hi = 'ffffffff-ffff-4fff-8fff-fffffffffffd';
    for (const id of [lo, hi]) { links.push(id); sql(`${as(admin)} select public.admin_link_make('${id}', 'Race', 'home', 6, 7)`); }
    sql(`update billing.plan_links set claimed_at = now() - interval '250 days', link_by = now() - interval '150 days', lapsed_at = now() - interval '150 days', claimed_by = ${acct(a)} where id = '${lo}';
      update billing.plan_links set claimed_at = now() - interval '240 days', link_by = now() - interval '210 days', claimed_by = ${acct(a)} where id = '${hi}'; select 1`);
    const p = session(), j = session();
    try {
      p.send(`begin; select billing.lock_account(${acct(a)}); select billing.plan_link_lapse(${acct(a)}, now() - interval '200 days'); select 'p=' || 1;`); await said(p, 'p');
      j.send(`begin; select billing.plan_link_names_trim(); select 'j=' || 1;`);
      await wait(700);                              // the old job is waiting for the newer by now; the new one is through
      p.end(`select billing.plan_link_end(${acct(a)}, now() - interval '200 days', 'paid'); commit;`);
      await wait(1500); j.end('commit;');
      await Promise.all([p.done, j.done]);
      is(`${p.code} ${j.code} ${(p.err + j.err).includes('deadlock')}`, '0 0 false');
    } finally { await Promise.all([p.stop(), j.stop()]); }
    is(sql(`select cancel_reason || (name is null) from billing.plan_links where id = '${lo}'`), 'paidtrue');
    is(sql(`select name from billing.plan_links where id = '${hi}'`), 'Race');
    sql('select billing.plan_link_names_trim()');
    is(sql(`select name is null from billing.plan_links where id = '${hi}'`), 't');
  },
  // a third holds H; the owner's choice waits for it, then another account takes L and waits for H
  'plants chosen as the plan starts, another account choosing the same: no deadlock': async () => {
    const a = person(), l = make(); sql(claim(a, l.t));
    const L = ++nth, H = ++nth;
    const [pl, ph] = sql(`select plants.plant_for('sunsynk', '${L}') || ',' || plants.plant_for('sunsynk', '${H}')`).split(',');
    sql(`insert into billing.seats (account, plant, chosen_at) values (${acct(a)}, ${ph}, now() - interval '1 day') returning 1`);
    sql(`select plants.link_login(${acct(a)}, 'sunsynk', 'race-${a}@mail.test', '[{"id":${L}},{"id":${H}}]')`);
    const z = session(), o = session(), b = session();
    const blocked = async (pid) => { for (const end = Date.now() + STEP_MS; Date.now() < end; await wait(20)) if (sql(`select cardinality(pg_blocking_pids(${pid})) > 0`) === 't') return; throw new Error('never waited'); };
    try {
      z.send(`begin; select billing.lock_plants(array[${ph}]); select 'z=' || 1;`); await said(z, 'z');
      o.send(`set lock_timeout = '10s'; begin; ${as(a)} select 'o=' || pg_backend_pid();`); const op = await said(o, 'o');
      o.send(`select 'got:' || (public.api_choose_plants(array[${pl}, ${ph}]) is not null); commit;`); await blocked(op);
      b.send(`set lock_timeout = '10s'; begin; select 'b=' || pg_backend_pid();`); const bp = await said(b, 'b');
      b.send(`select billing.lock_plants(array[${pl}, ${ph}]); commit;`); await blocked(bp);
      z.end('commit;'); o.end(''); b.end('');
      await Promise.all([z.done, o.done, b.done]);
      is(`${o.code} ${b.code} ${(o.err + b.err).includes('deadlock')}`, '0 0 false');
    } finally { await Promise.all([z.stop(), o.stop(), b.stop()]); }
    is(grants(a), '1');
  },
  'one link made twice at once: one': async () => {
    const id = randomUUID(); links.push(id);
    const q = `${as(admin)} select 'got:' || (public.admin_link_make('${id}', 'Race', 'home', 6, 7)->'links'->0->>'status');`;
    is(await overlap(q, q), 'open | open');
    is(sql(`select count(*) from private.admin_actions where target = '${id}'`), '1');
  },
};

let failed = 0;
for (const [name, run] of Object.entries(races)) {
  try { await run(); console.log(`ok    ${name}`); } catch (e) { failed++; console.log(`FAIL  ${name}: ${e.message}`); }
}
const list = (xs) => xs.map((x) => `'${x}'`).join(',') || 'null';
sql(`delete from billing.plan_links where id in (${list(links)});
  alter table private.admin_actions disable trigger admin_actions_keep; delete from private.admin_actions where actor = '${admin}'; alter table private.admin_actions enable trigger admin_actions_keep;
  delete from private.admins where user_id = '${admin}';
  delete from billing.payment_attempts where invoice in (select i.id from billing.invoices i join billing.accounts a on a.id = i.account where a.user_id in (${list(users)}));
  delete from billing.invoices where account in (select id from billing.accounts where user_id in (${list(users)}));
  delete from billing.account_events where account in (select id from billing.accounts where user_id in (${list(users)}));
  select plants.user_logins_delete(x) from unnest(array[${list(users)}]::uuid[]) x;
  delete from auth.users where id in (${list(users)});
  delete from public.email_queue where to_email like 'race-%@links.test';
  delete from plants.plants where vendor_id ~ '^992000\\d{3}$'; select 1`);
console.log(`${Object.keys(races).length} races, ${failed} failed`);
process.exit(sqlOk && !failed ? 0 : 1);
