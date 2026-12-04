#!/usr/bin/env node
// A free plan for one account, by email (SOLAR-767): billing.given_plan does it and logs it.
// Dry run unless --write is there: it reads only, and prints what would change.
//
//   node scripts/given-plan.mjs give   <email> --months 3|6|12 [--places 5] [--reason "launch tester"] --live
//   node scripts/given-plan.mjs extend <email> --months 3|6|12 --live      from its end, at most 13 months from today
//   node scripts/given-plan.mjs end    <email> --live                    now: readings stop, history kept 30 days
//
// The owner signs up first. --live is the linked project named below, through the Supabase CLI;
// --local is STATE_DB_URL (scripts/local-db.mjs). The email is never printed whole.
import { spawnSync } from 'node:child_process';
import { parseArgs } from 'node:util';

const PROJECT = 'pmakzojwhouamawgszrc';
const USAGE = 'given-plan.mjs give|extend|end <email> [--months 3|6|12] [--places 2|5] [--reason text] --live|--local [--write]';
const stop = (why) => { console.error(why); process.exit(1); };

let args;
try {
  args = parseArgs({ allowPositionals: true, options: { months: { type: 'string' }, places: { type: 'string' },
    reason: { type: 'string' }, live: { type: 'boolean' }, local: { type: 'boolean' }, write: { type: 'boolean' } } });
} catch (e) { stop(`${e.message}\n${USAGE}`); }
const { values: v, positionals: [action, email, ...more] } = args;
if (!['give', 'extend', 'end'].includes(action) || !email || more.length || !!v.live === !!v.local) stop(USAGE);
if (!/^[^\s'"\\@]+@[^\s'"\\@]+\.[^\s'"\\@]+$/.test(email)) stop('that is not an email');
if (action === 'end' ? v.months : !['3', '6', '12'].includes(v.months)) stop(action === 'end' ? 'end takes no --months' : '--months 3, 6 or 12');
if (action !== 'give' && v.places) stop('--places goes with give');
if (v.places && !/^\d{1,2}$/.test(v.places)) stop('--places 2 or 5');

const local = v.local ? await import('./local-db.mjs') : null;
// one query, one JSON value back. The CLI's --read-only login may not call billing's functions, so a
// dry run ('dry') uses the login a write uses, in a transaction of its own that is read only and rolled back.
function query(sql, how) {
  const tx = `begin read only;\n${sql};\nrollback;`;
  const r = local
    ? local.psql(how === 'write' ? sql : tx, ['-At'])
    : spawnSync('supabase', ['db', 'query', `--remote=${PROJECT}`, how === 'read' ? '--read-only' : '--yes', '--output-format', 'json', how === 'dry' ? tx : sql],
      { encoding: 'utf8', maxBuffer: 1 << 24 });
  if (r.error) stop(String(r.error.message));
  if (r.status !== 0) stop((`${r.stderr}${r.stdout}`.split('\n').find((l) => /ERROR|error/.test(l)) || 'the query failed').replaceAll(email, masked));
  if (local) return JSON.parse(r.stdout.trim());
  const out = JSON.parse(r.stdout).rows[0].out;
  return typeof out === 'string' ? JSON.parse(out) : out;
}
const mask = (s) => s.slice(0, Math.min(2, s.length - 1)) + '***';
const [box, host] = [email.slice(0, email.lastIndexOf('@')), email.slice(email.lastIndexOf('@') + 1)];
const masked = `${mask(box)}@${mask(host)}`;
const text = (s) => `'${s.replaceAll("'", "''")}'`;

const ids = query(`select coalesce(json_agg(a.id), '[]') as out from auth.users u join billing.accounts a on a.user_id = u.id
  where lower(u.email) = lower(${text(email)})`, 'read');
if (ids.length !== 1) stop(`${masked}: ${ids.length} accounts. They sign up and open the app once first.`);
const acct = text(ids[0]);
const ends = action === 'end' ? 'null'
  : action === 'give' ? `billing.given_end(${acct}, ${v.months})`
  : `(select billing.given_end(${acct}, ${v.months}, g.ends_at) from billing.grants g where g.account = ${acct} and g.starts_at <= now() and g.ends_at > now()
        order by g.ends_at desc limit 1)`;
const call = (dry) => {
  const run = `billing.given_plan(${acct}::uuid, '${action}', ${ends}, ${v.places || 5}, ${text(v.reason || 'launch tester')}, ${dry})`;
  if (!dry) return query(`select ${run} as out`, 'write');
  return query(`select case when current_setting('transaction_read_only') = 'on' then ${run} end as out`, 'dry')
    ?? stop('the dry run was not read only: nothing was called');
};

console.log(`${masked} (${v.live ? 'LIVE' : 'local'})`);
console.log(JSON.stringify(call(true), null, 1));
if (!v.write) console.log('Dry run: nothing changed. Add --write to do it.');
else console.log('Done:\n' + JSON.stringify(call(false), null, 1));
