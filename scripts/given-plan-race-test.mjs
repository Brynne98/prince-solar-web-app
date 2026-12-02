#!/usr/bin/env node
// SOLAR-767 the free plan's command in two live connections. LOCAL database only (STATE_DB_URL,
// local-db.mjs). Each race is a handshake: the second is seen blocked on the first
// (pg_blocking_pids) before that one commits. Accounts are made here and removed at the end.
// Exit 0: every race ended as it must.
import { randomUUID } from 'node:crypto';
import { psql, said, session, STEP_MS } from './local-db.mjs';

const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const sql = (q) => {
  const r = psql(q, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr.trim().split('\n')[0]);
  return r.stdout.trim().split('\n').pop();
};
const LIMITS = `set statement_timeout = '15s'; set lock_timeout = '10s';`;
const made = [];
const account = (card) => {
  const a = randomUUID(), u = randomUUID();
  made.push([a, u]);
  sql(`insert into auth.users (id, email, created_at) values ('${u}', 'given-${u}@state.test', now());
    insert into billing.accounts (id, user_id, market, created_at) values ('${a}', '${u}', 'ZA', now());
    ${card ? `insert into billing.payment_methods (account, provider, auth_ref, reusable, active, created_at) values ('${a}', 'paystack', 'A-${a}', true, true, now());` : ''} select 1`);
  return a;
};
const give = (a, action, ends = `now() + interval '6 months'`) =>
  `select 'done=' || 1 from (select billing.given_plan('${a}', '${action}', ${action === 'end' ? 'null' : ends}, 5, 'race', false)) x;`;
const checkout = (a) => `select 'done=' || 1 from (select billing.start_checkout('${a}', 'home', 'month', null, '{}')) x;`;
const started = (a) => { sql(give(a, 'give')); sql(`update billing.grants set starts_at = now() - interval '1 day' where account = '${a}' returning 1`); };

// (the plan is named as the screen names it, before either side runs)
const cancel = (a) => `select 'done=' || 1 from (select billing.cancel('${a}', p_unpaid => '${subOf(a)}')) x;`;
const subOf = (a) => sql(`select id from billing.subscriptions where account = '${a}'`);
const tries = (a) => `select count(*) from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = '${a}'`;
// booked, and its day came four days ago; pastDue: the first charge then refused
const due = (a) => { started(a); sql(checkout(a));
  sql(`update billing.grants set ends_at = now() - interval '4 days', starts_at = now() - interval '9 days' where account = '${a}';
    update billing.subscriptions set started_at = now() - interval '4 days', period_start = now() - interval '9 days', period_end = now() - interval '4 days' where account = '${a}' returning 1`); };
const pastDue = (a) => { due(a);
  const ref = sql(`select billing.run_one('${subOf(a)}', now())->'charge'->>'reference'`);
  sql(`select billing.apply_payment('${ref}', jsonb_build_object('status', 'failed', 'reference', '${ref}', 'gateway_response', 'Insufficient Funds'))`);
  is(`select status from billing.subscriptions where account = '${a}'`, 'past_due'); };
const success = (a) => `select billing.apply_payment(pa.reference, jsonb_build_object('status', 'success', 'reference', pa.reference, 'currency', pa.currency, 'amount', pa.amount_minor))
  from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice where i.account = '${a}';`;

// first runs its SQL and stays open; second is seen waiting on it; then first commits. Answers both.
async function overlap(first, second) {
  const f = session(), s = session();
  try {
    f.send(`${LIMITS} begin;\n${first}\nselect 'first=' || pg_backend_pid();`);
    const fp = await said(f, 'first');
    s.send(`${LIMITS} begin; select 'second=' || pg_backend_pid();`);
    const sp = await said(s, 'second');
    s.end(`${second}\ncommit;`);
    for (const end = Date.now() + STEP_MS; ; await wait(20)) {
      if (sql(`select ${fp} = any(pg_blocking_pids(${sp}))`) === 't') break;
      if (Date.now() > end) throw new Error('the second never waited for the first');
    }
    f.end('commit;');
    await Promise.all([f.done, s.done]);
    if (f.code !== 0) throw new Error(f.err.trim());
    return s;
  } finally { await Promise.all([f.stop(), s.stop()]); }
}
const refused = (s, re) => { if (s.code === 0 || !re.test(s.err)) throw new Error(`not refused as it must be: ${s.err.trim() || 'no error'}`); };
const is = (q, want) => { const got = sql(q); if (got !== want) throw new Error(`${q}: got ${got}, want ${want}`); };

const races = {
  'given twice at once: one': async () => {
    const a = account();
    refused(await overlap(give(a, 'give'), give(a, 'give')), /already running/);
    is(`select count(*) || ':' || (select version from billing.accounts where id = '${a}') from billing.grants where account = '${a}'`, '1:1');
  },
  'given while a checkout starts: the checkout is booked, never charged now': async () => {
    const a = account(true);
    const s = await overlap(give(a, 'give', `now() + interval '6 months'`), checkout(a));
    if (s.code !== 0) throw new Error(s.err);
    is(`select count(*) from billing.invoices where account = '${a}' and kind = 'purchase'`, '0');
    is(`select started_at = (select ends_at from billing.grants where account = '${a}') from billing.subscriptions where account = '${a}'`, 't');
  },
  'a card page opens first: not given': async () => {
    const a = account();
    const inv = sql(`select billing.start_checkout('${a}', 'home', 'month', null, '{}')->>'invoice'`);
    refused(await overlap(`select billing.begin_attempt('${inv}', 'card_page');`, give(a, 'give')), /in progress/);
  },
  'given first: the open bill takes no payment': async () => {
    const a = account();
    const inv = sql(`select billing.start_checkout('${a}', 'home', 'month', null, '{}')->>'invoice'`);
    refused(await overlap(give(a, 'give'), `select billing.begin_attempt('${inv}', 'card_page');`), /no longer due/);
  },
  'extended while it is booked: it starts at the new end': async () => {
    const a = account(true); started(a);
    const s = await overlap(checkout(a), give(a, 'extend', `now() + interval '12 months'`));
    if (s.code !== 0) throw new Error(s.err);
    is(`select started_at = (select ends_at from billing.grants where account = '${a}') from billing.subscriptions where account = '${a}'`, 't');
  },
  'booked while it is extended: the same': async () => {
    const a = account(true); started(a);
    const s = await overlap(give(a, 'extend', `now() + interval '12 months'`), checkout(a));
    if (s.code !== 0) throw new Error(s.err);
    is(`select started_at = (select ends_at from billing.grants where account = '${a}') from billing.subscriptions where account = '${a}'`, 't');
  },
  'ended by us while it is booked: refused': async () => {
    const a = account(true); started(a);
    refused(await overlap(checkout(a), give(a, 'end')), /booked/);
  },
  'booked twice at once: one': async () => {
    const a = account(true); started(a);
    const s = await overlap(checkout(a), checkout(a));
    if (s.code !== 0) throw new Error(s.err);
    is(`select count(*) from billing.subscriptions where account = '${a}'`, '1');
  },
  'cancelled while it is booked again: nothing left': async () => {
    const a = account(true); started(a); sql(checkout(a));
    const s = await overlap(checkout(a), `select billing.cancel('${a}');`);
    if (s.code !== 0) throw new Error(s.err);
    is(`select count(*) from billing.subscriptions where account = '${a}'`, '0');
  },
  'cancelled under the job: the run goes on': async () => {
    const a = account(true); started(a); sql(checkout(a));
    const id = sql(`select id from billing.subscriptions where account = '${a}'`);
    const s = await overlap(`select billing.cancel('${a}');`, `select billing.run_one('${id}', now());`);
    if (s.code !== 0) throw new Error(s.err);
  },
  'the job charges it while the owner cancels: refused': async () => {
    const a = account(true); due(a);
    refused(await overlap(`select billing.run_one('${subOf(a)}', now());`, cancel(a)), /in progress/);
    is(`select cancel_at_period_end from billing.subscriptions where account = '${a}'`, 'f');
  },
  'cancelled first, the job after: no try': async () => {
    const a = account(true); due(a);
    const s = await overlap(cancel(a), `select billing.run_one('${subOf(a)}', now());`);
    if (s.code !== 0) throw new Error(s.err);
    is(tries(a), '0');
  },
  'a retry starts while the owner cancels: refused': async () => {
    const a = account(true); pastDue(a); sql(`update billing.payment_attempts pa set created_at = now() - interval '5 days' from billing.invoices i where i.id = pa.invoice and i.account = '${a}'; select 1`);
    refused(await overlap(`select billing.run_one('${subOf(a)}', now());`, cancel(a)), /in progress/);
    is(tries(a), '2');
  },
  'cancelled first, a retry after: none': async () => {
    const a = account(true); pastDue(a); sql(`update billing.payment_attempts pa set created_at = now() - interval '5 days' from billing.invoices i where i.id = pa.invoice and i.account = '${a}'; select 1`);
    const s = await overlap(cancel(a), `select billing.run_one('${subOf(a)}', now());`);
    if (s.code !== 0) throw new Error(s.err);
    is(tries(a), '1');
  },
  'Pay now opens a page while the owner cancels: refused': async () => {
    const a = account(true); pastDue(a);
    const inv = sql(`select billing.pay_now('${a}')->>'invoice'`);
    refused(await overlap(`select billing.begin_attempt('${inv}', 'card_page');`, cancel(a)), /in progress/);
  },
  'cancelled first, Pay now after: no page': async () => {
    const a = account(true); pastDue(a);
    const inv = sql(`select billing.pay_now('${a}')->>'invoice'`);
    refused(await overlap(cancel(a), `select billing.begin_attempt('${inv}', 'card_page');`), /no longer due/);
    is(tries(a), '1');
  },
  'a late success lands while the owner cancels: paid, not cancelled': async () => {
    const a = account(true); pastDue(a);
    refused(await overlap(success(a), cancel(a)), /already been made/);
    is(`select status || cancel_at_period_end from billing.subscriptions where account = '${a}'`, 'activefalse');
  },
  'cancelled first, a late success after: sent back': async () => {
    const a = account(true); pastDue(a);
    const s = await overlap(cancel(a), success(a));
    if (s.code !== 0) throw new Error(s.err);
    is(`select count(*) from billing.refunds where account = '${a}' and reason = 'stale'`, '1');
    is(`select count(*) from billing.subscriptions where account = '${a}'`, '0');
  },
  'cancelled twice at once: once': async () => {
    const a = account(true); pastDue(a);
    const s = await overlap(cancel(a), cancel(a));
    if (s.code !== 0) throw new Error(s.err);
    is(`select count(*) from billing.account_events where account = '${a}' and kind = 'booking_cancelled'`, '1');
  },
};

let failed = 0;
for (const [name, run] of Object.entries(races)) {
  try { await run(); console.log(`ok    ${name}`); } catch (e) { failed++; console.log(`FAIL  ${name}: ${e.message}`); }
}
for (const [a, u] of made) {
  sql(`delete from billing.refunds where account = '${a}'; delete from billing.payment_attempts where invoice in (select id from billing.invoices where account = '${a}');
    delete from billing.invoices where account = '${a}'; delete from billing.accounts where id = '${a}'; delete from auth.users where id = '${u}';
    delete from billing.account_events where account = '${a}' returning 1`);
}
console.log(`${Object.keys(races).length} races, ${failed} failed`);
process.exit(failed ? 1 : 0);
