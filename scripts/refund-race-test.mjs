#!/usr/bin/env node
// SOLAR-765 one refund, two senders. LOCAL database only (STATE_DB_URL, local-db.mjs). Two connections
// claim one refund at once (the one sent with the payment and the daily job): the second is seen blocked
// on the first (pg_blocking_pids) before that one commits. Exactly one may send, from each state a refund
// can be sent from. Every race commits, on a refund made here and removed at the end. Exit 0: one sender.
import { randomUUID } from 'node:crypto';
import { psql, said, session, STEP_MS } from './local-db.mjs';

const sql = (q) => {
  const r = psql(q, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr.trim().split('\n')[0]);
  return r.stdout.trim().split('\n').pop();
};
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const id = randomUUID(), ref = `psh_race_${id}`;
const claim = `select 'sends=' || (billing.claim_refund('${id}') is not null)::int;`;
const states = {
  'just owed': `status = 'due', tries = 0, claimed_until = null`,
  'failed, due again': `status = 'failed', tries = 1, claimed_until = now() - interval '1 hour', next_try_at = now() - interval '1 minute'`,
  'left half sent': `status = 'sending', tries = 1, claimed_until = now() - interval '1 second'`,
};
let failed = 0;
try {
  sql(`insert into billing.refunds (id, reference, reason, status, created_at, updated_at) values ('${id}', '${ref}', 'stale', 'due', now(), now()) returning id`);
  for (const [name, set] of Object.entries(states)) {
    sql(`update billing.refunds set ${set} where id = '${id}' returning id`);
    const f = session(), s = session();
    try {
      f.send(`set lock_timeout = '10s'; begin;\n${claim}\nselect 'first=' || pg_backend_pid();`);
      const fp = await said(f, 'first');
      s.send(`set lock_timeout = '10s'; begin; select 'second=' || pg_backend_pid();`);
      const sp = await said(s, 'second');
      s.end(`${claim}\ncommit;`);
      for (const end = Date.now() + STEP_MS; sql(`select ${fp} = any(pg_blocking_pids(${sp}))`) !== 't'; await wait(20))
        if (Date.now() > end) throw new Error('the second never waited for the first');
      f.end('commit;');
      await Promise.all([f.done, s.done]);
      if (f.code || s.code) throw new Error((f.err + s.err).trim());
      const sends = [f, s].map((x) => x.out.match(/^sends=(\d)/m)?.[1]).join('');
      const listed = sql(`select billing.run()->'refunds' @> '[{"refund":"${id}"}]'`);
      const ok = sends === '10' && listed === 'f';
      if (!ok) failed++;
      console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}: first and second send ${sends}, the job then names it ${listed}`);
    } finally { await Promise.all([f.stop(), s.stop()]); }
  }
} catch (e) { failed++; console.log(`FAIL ${e.message}`); }
finally { sql(`delete from billing.refunds where id = '${id}' returning id`); }
process.exit(failed ? 1 : 0);
