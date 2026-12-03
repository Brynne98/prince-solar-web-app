#!/usr/bin/env node
// given-plan.mjs --live: what it sends, and that a dry run cannot write. LOCAL database only
// (STATE_DB_URL, local-db.mjs). A stand-in `supabase`, alone on the script's PATH so the real one is out of reach, writes down each call and
// runs its SQL here as the hosted login would: --read-only as supabase_read_only_user (the local image's own login), else as postgres.
// Exit 0: every check held.
import { randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { psql, REPO } from './local-db.mjs';

const sql = (q) => {
  const r = psql(q, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr.trim().split('\n')[0]);
  return r.stdout.trim();
};
const dir = mkdtempSync(path.join(tmpdir(), 'given-plan-'));
const calls = path.join(dir, 'calls');
const bin = path.join(dir, 'supabase');
writeFileSync(bin, `#!${process.execPath}
import('node:fs').then(async (fs) => {
  process.env.PATH = ${JSON.stringify(process.env.PATH)};      // psql's
  const args = process.argv.slice(2), ro = args.includes('--read-only');
  fs.appendFileSync(${JSON.stringify(calls)}, JSON.stringify(args) + '\\n');
  if (ro) process.env.STATE_DB_URL = Object.assign(new URL(process.env.STATE_DB_URL), { username: 'supabase_read_only_user', password: 'postgres' }).href;
  const { psql } = await import(${JSON.stringify(path.join(REPO, 'scripts/local-db.mjs'))});
  const r = psql((ro ? 'begin read only;\\n' : '') + args.at(-1), ['-At']);
  if (r.status !== 0) { process.stderr.write(r.stderr); process.exit(1); }
  process.stdout.write(JSON.stringify({ rows: [{ out: r.stdout.trim() ? JSON.parse(r.stdout.trim()) : null }] }));
});
`);
chmodSync(bin, 0o755);

const a = randomUUID(), u = randomUUID(), email = `given-${u}@state.test`;
const kept = () => sql(`select (select count(*) from billing.grants) || ':' || (select count(*) from billing.account_events)
  || ':' || (select count(*) from billing.seats) || ':' || (select version from billing.accounts where id = '${a}')`);
// the script, and the calls it made
function live(...args) {
  writeFileSync(calls, '');
  const r = spawnSync(process.execPath, [path.join(REPO, 'scripts/given-plan.mjs'), ...args, '--live'],
    { encoding: 'utf8', env: { ...process.env, PATH: dir } });
  return { ...r, sent: readFileSync(calls, 'utf8').trim().split('\n').map((l) => JSON.parse(l)) };
}
const must = (ok, why) => { if (!ok) throw new Error(why); };
const same = (got, want) => must(JSON.stringify(got) === JSON.stringify(want), `got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
const FLAGS = (flag) => ['db', 'query', '--remote=pmakzojwhouamawgszrc', flag, '--output-format', 'json'];
const shape = /^begin read only;\nselect case when current_setting\('transaction_read_only'\) = 'on' then billing\.given_plan\([^;]*, true\) end as out;\nrollback;$/;

let dry;
const dryRun = (...args) => {
  const before = kept(), r = live(...args);
  must(r.status === 0, `exit ${r.status}: ${r.stderr.trim()}`);
  must(/Dry run: nothing changed/.test(r.stdout), r.stdout);
  const { action, dry: isDry } = JSON.parse(r.stdout.slice(r.stdout.indexOf('{'), r.stdout.lastIndexOf('}') + 1));
  same([action, isDry], [args[0], true]);
  must(!`${r.stdout}${r.stderr}`.includes(email), 'the email is printed');
  same(r.sent.map((s) => s.slice(0, -1)), [FLAGS('--read-only'), FLAGS('--yes')]);
  must(shape.test(r.sent[1].at(-1)), `not a read only, rolled back dry run: ${r.sent[1].at(-1)}`);
  same(kept(), before);
  return r.sent[1].at(-1);
};
const refusedReadOnly = (q) => {
  const before = kept(), r = psql(q, ['-At']);
  must(r.status !== 0 && /in a read-only transaction/.test(r.stderr), `not refused as read only: ${r.stderr.trim() || 'no error'}`);
  same(kept(), before);
};
const checks = {
  'give: a dry run, read only and rolled back': () => { dry = dryRun('give', email, '--months', '6'); },
  'a write in that transaction: refused, nothing changed': () => refusedReadOnly(dry.replace(', true) end as out', ', false) end as out')),
  'an insert in that transaction: refused too': () => refusedReadOnly(dry.replace(/select case[^;]*;/,
    `insert into billing.grants (account, places, reason, starts_at, ends_at) values ('${a}', 5, 'x', now(), now() + interval '1 day');`)),
  'outside a read only transaction the function is not called': () => {
    same(sql(`select coalesce((${dry.match(/select case[^;]*/)[0].replace(/'give'/, `'no such action'`)})::text, 'not called')`), 'not called');
  },
  '--write: the dry run first, then the same write as before': () => {
    const r = live('give', email, '--months', '6', '--write');
    must(r.status === 0, `exit ${r.status}: ${r.stderr.trim()}`);
    same(r.sent.map((s) => s.slice(0, -1)), [FLAGS('--read-only'), FLAGS('--yes'), FLAGS('--yes')]);
    must(shape.test(r.sent[1].at(-1)), 'the first is not a dry run');
    must(/^select billing\.given_plan\([^;]*, false\) as out$/.test(r.sent[2].at(-1)), r.sent[2].at(-1));
    same(sql(`select count(*) from billing.grants where account = '${a}'`), '1');
    sql(`update billing.grants set starts_at = now() - interval '1 day' where account = '${a}'`);
  },
  'extend: a dry run': () => { dryRun('extend', email, '--months', '6'); },
  'end: a dry run': () => { dryRun('end', email); },
};

let failed = 0;
try {
  sql(`insert into auth.users (id, email, created_at) values ('${u}', '${email}', now());
    insert into billing.accounts (id, user_id, market, created_at) values ('${a}', '${u}', 'ZA', now())`);
  for (const [name, run] of Object.entries(checks)) {
    try { run(); console.log(`ok    ${name}`); } catch (e) { failed++; console.log(`FAIL  ${name}: ${e.message}`); }
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
  sql(`delete from billing.accounts where id = '${a}'; delete from auth.users where id = '${u}'; delete from billing.account_events where account = '${a}'`);
}
console.log(`${Object.keys(checks).length} checks, ${failed} failed`);
process.exit(failed ? 1 : 0);
