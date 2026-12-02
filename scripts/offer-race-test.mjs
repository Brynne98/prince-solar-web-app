#!/usr/bin/env node
// SOLAR-764 the last launch place. LOCAL database only (STATE_DB_URL, local-db.mjs). One place is
// left and two owners want it in two connections, every way a price can be promised: checkout
// against checkout, and an old quote taken up again (begin_attempt) against a checkout. Each race
// is a handshake: the waiting side is seen blocked on the other (pg_blocking_pids) before that one
// commits. Exactly one gets the launch price. Every race commits, on accounts made here and removed
// at the end. Exit 0: the cap held every time.
import { randomUUID } from 'node:crypto';
import { psql, said, session, STEP_MS } from './local-db.mjs';

const ROUNDS = 5;
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const sql = (q) => {
  const r = psql(q, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr.trim().split('\n')[0]);
  return r.stdout.trim().split('\n').pop();
};
const LIMITS = `set statement_timeout = '15s'; set lock_timeout = '10s';`;
const a = randomUUID(), b = randomUUID(), ua = randomUUID(), ub = randomUUID();
const both = `('${a}', '${b}')`;
const cap0 = sql(`select coalesce(max_members::text, 'null') from billing.offers where code = 'launch'`);
const until0 = sql(`select coalesce(quote_literal(valid_until), 'null') from billing.offers where code = 'launch'`);
const checkout = (acc) => `select 'bill=' || 1 from (select billing.start_checkout('${acc}', 'home', 'month', null, '{}')) x;`;
const launch = () => Number(sql(`select count(*) from billing.invoices where account in ${both} and status = 'open' and offer = 'launch'`));
const blocked = async (w, on) => {
  for (const end = Date.now() + STEP_MS; Date.now() < end; await wait(20))
    if (sql(`select ${on} = any(pg_blocking_pids(${w}))`) === 't') return;
  throw new Error('the second never waited for the first');
};
// a quote `age` old with no payment under way, which no longer holds its place
const oldQuote = (acc, age) => sql(`with i as (select (billing.start_checkout('${acc}', 'home', 'month', null, '{}')->>'invoice')::uuid as id)
  select id from i`) && sql(`update billing.invoices set created_at = now() - interval '${age}' where account = '${acc}' and status = 'open' returning id`);
const take = (inv, at = 'now()') => `select 'try=' || 1 from (select billing.begin_attempt('${inv}', 'card_page', ${at})) x;`;
// first runs its SQL and stays open; second is seen waiting on it; then first commits
async function overlap(first, second) {
  const f = session(), s = session();
  try {
    f.send(`${LIMITS} begin;\n${first}\nselect 'first=' || pg_backend_pid();`);
    const fp = await said(f, 'first');
    s.send(`${LIMITS} begin; select 'second=' || pg_backend_pid();`);
    const sp = await said(s, 'second');
    s.end(`${second}\ncommit;`);
    await blocked(sp, fp);
    f.end('commit;');
    await Promise.all([f.done, s.done]);
    if (f.code !== 0) throw new Error(f.err.trim());
    return s;
  } finally { await Promise.all([f.stop(), s.stop()]); }
}
const taken = () => Number(sql(`select count(*) from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice
  where i.account = '${a}' and pa.status in ('created', 'pending', 'unknown')`));

const races = {
  // now() is the transaction's start: the one that began first asks after the other has sold the place
  'a checkout that began first and asks last': async () => {
    const f = session();
    try {
      f.send(`${LIMITS} begin; select now() is null; select 'began=' || pg_backend_pid();`);
      await said(f, 'began');
      sql(checkout(b));
      f.end(`${checkout(a)}\ncommit;`);
      await f.done;
      if (f.code !== 0) throw new Error(f.err.trim());
    } finally { await f.stop(); }
    if (launch() !== 1) throw new Error(`${launch()} launch prices for one place`);
  },
  'a checkout that waits on another': async () => {
    const s = await overlap(checkout(a), checkout(b));
    if (s.code !== 0) throw new Error(s.err.trim());
    if (launch() !== 1) throw new Error(`${launch()} launch prices for one place`);
  },
  'an old quote taken up while a checkout buys its place': async () => {
    const inv = oldQuote(a, '31 minutes');
    const s = await overlap(checkout(b), take(inv));
    if (s.code === 0 || !/price has ended/.test(s.err) || taken()) throw new Error('the old quote was taken up too');
  },
  'a checkout while an old quote is taken up': async () => {
    const inv = oldQuote(a, '31 minutes');
    const s = await overlap(take(inv), checkout(b));
    if (s.code !== 0) throw new Error(s.err.trim());
    if (taken() !== 1 || launch() !== 1) throw new Error('two launch prices for one place');
  },
  // begun under the 30 minutes (28:59, 29:59), asked after another checkout got the place at 30
  ...Object.fromEntries(['28 minutes 59 seconds', '29 minutes 59 seconds'].map((age) => [`a quote begun at ${age}, asked past 30`, async () => {
    const inv = oldQuote(a, '31 minutes');
    sql(checkout(b));
    const s = session();
    s.end(`${LIMITS} ${take(inv, `(select created_at + interval '${age}' from billing.invoices where id = '${inv}')`)}`);
    await s.done;
    if (s.code === 0 || !/price has ended/.test(s.err)) throw new Error('both hold the last place');
  }])),
  // the hold is the owner's to the end of its 30 minutes, offer over or not, and no one else's
  'a quote 29:15 old, the offer over meanwhile': async () => {
    const inv = oldQuote(a, '29 minutes 15 seconds');
    sql(checkout(b));
    if (launch() !== 1) throw new Error('the held place was given away');
    sql(`update billing.offers set valid_until = now() - interval '1 second' where code = 'launch'`);
    try { sql(take(inv)); } finally { sql(`update billing.offers set valid_until = ${until0} where code = 'launch'`); }
    if (taken() !== 1) throw new Error('the owner lost a held price');
  },
};

let failed = 0;
try {
  sql(`insert into auth.users (id, email) values ('${ua}', 'offer-${ua}@state.test'), ('${ub}', 'offer-${ub}@state.test');
       insert into billing.accounts (id, user_id, market) values ('${a}', '${ua}', 'ZA'), ('${b}', '${ub}', 'ZA');`);
  for (const [name, race] of Object.entries(races)) {
    let why = '', bad = 0;
    for (let i = 0; i < ROUNDS; i++) {
      sql(`delete from billing.payment_attempts where invoice in (select id from billing.invoices where account in ${both});
           delete from billing.invoices where account in ${both};
           -- the smallest cap that gives a price: one place left, whatever else is on this database
           do $$ declare n int := -1; begin loop n := n + 1;
             update billing.offers set max_members = n where code = 'launch';
             exit when billing.offer_for('${a}', now()) = 'launch';
             if n > 100000 then raise exception 'no launch place'; end if;
           end loop; end $$;`);
      try { await race(); } catch (e) { bad++; why = e.message.split('\n')[0]; }
    }
    if (bad) failed++;
    console.log(`${bad ? 'FAIL' : 'ok  '}  ${name}: ${ROUNDS - bad} of ${ROUNDS}${why ? ': ' + why : ''}`);
  }
} finally {
  sql(`update billing.offers set max_members = ${cap0}, valid_until = ${until0} where code = 'launch';
       delete from billing.payment_attempts where invoice in (select id from billing.invoices where account in ${both});
       delete from billing.account_events where account in ${both};
       delete from billing.invoices where account in ${both};
       delete from billing.accounts where id in ${both}; delete from auth.users where id in ('${ua}', '${ub}');`);
}
console.log(`${Object.keys(races).length} launch-place races, ${failed} failed`);
process.exit(failed ? 1 : 0);
