#!/usr/bin/env node
// SOLAR-934: a trigger that builds a plant's answer (plants.now_on_login, plants.now_on_config) never
// waits for the plant's build lock. 10 Dec 16:11 UTC an owner's re-link (link_login_live) held the
// plant's row (billing.lock_plants) when its status update fired now_on_login, which waited for the
// 'plants.now' lock; plants.now_due_run held that lock and waited for the plant's row: "deadlock
// detected". LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs).
//   1. login: S1 holds the plant row, S2 holds the build lock and waits for the row, S1 turns the login
//      back to ok. Neither session may fail; the plant is marked due now.
//   2. settings: the same with a plant_config change (now_on_config).
//   3. a build in its last write: the settings change waits for it (500 ms at most), then marks.
//   4. nobody building: the trigger builds at once (built_at moves).
// Rows made first, removed at the end. Exit 0: all held. Exit 1: one did not.
import { randomUUID } from 'node:crypto';
import { psql, said, session } from './local-db.mjs';

const U = randomUUID(), A = randomUUID(), L = randomUUID();
const V = `now934-${U.slice(0, 8)}`;
let P = 0;
const sql = (q) => psql(q, ['-At']);
function clean() {
  if (!P) return;
  const r = sql(`delete from plants.now where plant = ${P}; delete from billing.seats where account = '${A}';
    delete from plants.login_plants where login = '${L}'; delete from plants.logins where id = '${L}';
    delete from public.plant_config where plant_id = ${P}; delete from billing.plant_facts where plant = ${P};
    delete from billing.account_events where account = '${A}'; delete from billing.accounts where id = '${A}';
    delete from auth.users where id = '${U}'; delete from plants.plants where id = ${P};`);
  if (r.status !== 0) { console.error('clean-up:', r.stderr); process.exitCode = 1; }
}
const must = (q, what) => { const r = sql(q); if (r.status !== 0) { console.error(`${what}:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };

P = Number(must(`select plants.plant_for('sunsynk', '${V}')`, 'plant'));
must(`begin;
  insert into auth.users (id, email, created_at) values ('${U}', '${V}@state.test', now());
  insert into billing.accounts (id, user_id, market, created_at, trial_started_at, trial_ends_at)
  values ('${A}', '${U}', 'ZA', now(), now(), now() + interval '7 days');
  insert into plants.logins (id, account, user_id, brand, username, status, kind) values ('${L}', '${A}', '${U}', 'sunsynk', '${V}', 'needs_reconnect', 'login');
  insert into plants.login_plants (login, plant, plant_name, last_seen_at) values ('${L}', ${P}, 'Now934', now());
  insert into billing.seats (account, plant, chosen_at) values ('${A}', ${P}, now());
  insert into public.plant_config (plant_id) values (${P}) on conflict do nothing;
  commit;
  select plants.now_save(${P});`, 'setup');

let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
const notDue = () => must(`update plants.now set due_at = now() + interval '1 day', built_at = now() - interval '1 hour' where plant = ${P}`, 'not due');

// S1 holds the plant's row as a link does; S2 holds the build lock as plants.now_due_run does and
// waits for that row (a build's key-share on it); then S1 runs `change`, which fires the trigger.
async function race(change, what) {
  notDue();
  const s1 = session(), s2 = session();
  try {
    s1.send(`set lock_timeout = '10s'; begin; select billing.lock_plants(array[${P}::bigint]); select 'held=1';`);
    await said(s1, 'held');
    s2.send(`set lock_timeout = '10s'; begin; select pg_advisory_xact_lock(hashtext('plants.now'), hashtext('${P}'));
      select 'pid=' || pg_backend_pid(); select 1 from plants.plants where id = ${P} for key share; commit; select 'built=1';`);
    const pid = await said(s2, 'pid');
    for (let i = 0; i < 100 && must(`select count(*) from pg_locks where pid = ${pid} and not granted`, 'wait') === '0'; i++) await new Promise((r) => setTimeout(r, 20));
    check(must(`select count(*) from pg_locks where pid = ${pid} and not granted`, 'wait') !== '0', `${what}: the build waits for the plant row`);
    s1.end(`${change}; commit; select 'changed=1';`);
    s2.end('');
    await Promise.all([s1.done, s2.done]);
    check(s1.code === 0 && /changed=1/.test(s1.out), `${what}: the change went through${s1.code ? ` (${s1.err.split('\n')[0]})` : ''}`);
    check(s2.code === 0 && /built=1/.test(s2.out), `${what}: the build went through${s2.code ? ` (${s2.err.split('\n')[0]})` : ''}`);
    check(must(`select due_at <= now() from plants.now where plant = ${P}`, 'due') === 't', `${what}: the plant is due now`);
  } finally { await s1.stop(); await s2.stop(); }
}

// a build in its last write (holds the lock and the plants.now row, then commits): the settings
// change waits for that write and marks the plant due after it, so the build cannot drop the mark
async function lastWrite() {
  notDue();
  const s1 = session(), s2 = session();
  try {
    s2.send(`begin; select pg_advisory_xact_lock(hashtext('plants.now'), hashtext('${P}'));
      update plants.now set built_at = now() where plant = ${P}; select 'held=1';`);
    await said(s2, 'held');
    s1.send(`select 'pid=' || pg_backend_pid(); update public.plant_config set has_grid = not coalesce(has_grid, true) where plant_id = ${P}; select 'changed=1';`);
    const pid = await said(s1, 'pid');
    for (let i = 0; i < 100 && must(`select count(*) from pg_locks where pid = ${pid} and not granted`, 'wait') === '0'; i++) await new Promise((r) => setTimeout(r, 10));
    check(must(`select count(*) from pg_locks where pid = ${pid} and not granted`, 'wait') !== '0', 'build writing: the change waits for the row');
    s2.end('commit;');
    s1.end('');
    await Promise.all([s1.done, s2.done]);
    check(s1.code === 0 && /changed=1/.test(s1.out), `build writing: the change went through${s1.code ? ` (${s1.err.split('\n')[0]})` : ''}`);
    check(must(`select due_at <= now() from plants.now where plant = ${P}`, 'due') === 't', 'build writing: the plant is due now');
  } finally { await s1.stop(); await s2.stop(); }
}

try {
  await race(`update plants.logins set status = 'ok' where id = '${L}'`, 'login back to ok');
  must(`update plants.logins set status = 'needs_reconnect' where id = '${L}'`, 'login off');
  await race(`update public.plant_config set has_grid = not coalesce(has_grid, true) where plant_id = ${P}`, 'settings change');
  await lastWrite();

  notDue();
  must(`update plants.logins set status = 'ok' where id = '${L}'`, 'login on');
  check(must(`select built_at > now() - interval '1 minute' from plants.now where plant = ${P}`, 'built') === 't', 'nobody building: the trigger builds at once');
} catch (e) {
  check(false, e.message);
} finally {
  clean();
}
process.exit(failed ? 1 : 0);
