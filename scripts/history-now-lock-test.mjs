#!/usr/bin/env node
// SOLAR-935: History's writes never wait for a plant's build lock (the 'plants.now' advisory lock,
// plants.now_save) while they hold rows. LOCAL database only, at the newest migration (STATE_DB_URL,
// local-db.mjs). One plant read through one login, a History step claimed on it:
//   1. a bank (history.bank_minutes) while a build holds the lock: before, the bank waited and hit
//      its 5 s lock_timeout, and the refill's minutes rolled back. It must end at once, the plant due.
//   2. a refill day ending (history.step_done, why 'gap') while a build holds the lock: S1 holds the
//      plant row (a login removed, billing.lock_plants) and waits for the day's row; the build then
//      waits for the plant row. Before: step_done held the day and waited for the lock, a three-way
//      "deadlock detected". All three must go through, the plant due.
// Rows made first, removed at the end. Exit 0: all held. Exit 1: one did not.
import { randomUUID } from 'node:crypto';
import { psql, said, session } from './local-db.mjs';

const sql = (q) => psql(q, ['-At']);
const u = randomUUID(), a = randomUUID(), l = randomUUID();
let P = 0;
function clean() {
  if (!P) return;
  const r = sql(`begin;
    select set_config('billing.guarded', 'on', true);
    delete from plants.now where plant = ${P};
    delete from plants.feed_minute where plant_id = ${P}; delete from plants.inverter_5m where plant_id = ${P};
    delete from plants.plant_5m where plant_id = ${P}; delete from plants.inverter_spans where plant_id = ${P};
    delete from history.days where plant = ${P}; delete from history.imports where plant = ${P}; delete from history.totals where plant = ${P};
    delete from billing.seats where account = '${a}';
    delete from plants.login_plants where login = '${l}'; delete from plants.logins where id = '${l}';
    delete from billing.account_events where account = '${a}'; delete from billing.accounts where id = '${a}';
    delete from auth.users where id = '${u}';
    delete from plants.plants where id = ${P};
    commit;`);
  if (r.status !== 0) { console.error('clean-up:', r.stderr); process.exitCode = 1; }
}
const must = (q, what) => { const r = sql(q); if (r.status !== 0) { console.error(`${what}:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };

P = Number(must(`select plants.plant_for('sunsynk', 'nowlock-${u}')`, 'plant'));
must(`begin;
  insert into billing.switch_over (switched_at) values (now()) on conflict do nothing;
  insert into auth.users (id, email, created_at) values ('${u}', 'nowlock-${u}@state.test', now());
  insert into billing.accounts (id, user_id, market, created_at, trial_started_at, trial_ends_at)
  values ('${a}', '${u}', 'ZA', now(), now(), now() + interval '7 days');
  insert into plants.logins (id, account, user_id, brand, username, status, kind) values ('${l}', '${a}', '${u}', 'sunsynk', 'nowlock-${u}', 'ok', 'login');
  insert into plants.login_plants (login, plant, plant_name, last_seen_at) values ('${l}', ${P}, 'NowLock', now());
  insert into billing.seats (account, plant, chosen_at) values ('${a}', ${P}, now());
  select history.start(${P}, '${a}', 'switch');
  delete from history.totals where plant = ${P};
  commit;
  select plants.now_save(${P});`, 'setup');
const step = JSON.parse(must(`select history.take(0, 1)::text`, 'take')).find((s) => s.plant === P);
if (!step) { console.error('no step handed out'); clean(); process.exit(1); }
// a refill day: its end builds the plant's answer (SOLAR-705 D5)
must(`update history.days set why = 'gap' where id = ${step.id}`, 'gap');
const dayStart = Number(must(`select public.day_start_epoch_tz('${step.day}'::date, plants.tz(${P}))`, 'day'));

let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
const notDue = () => must(`update plants.now set due_at = now() + interval '1 day' where plant = ${P}`, 'not due');
const due = () => must(`select due_at <= now() from plants.now where plant = ${P}`, 'due') === 't';
const waiting = async (pid) => {
  for (let i = 0; i < 150; i++) {
    if (must(`select count(*) from pg_locks where pid = ${pid} and not granted`, 'wait') !== '0') return true;
    await new Promise((r) => setTimeout(r, 20));
  }
  return false;
};
const first = (s) => s.err.split('\n').find((x) => /ERROR/.test(x)) ?? '';

try {
  // 1. a bank while a build holds the lock
  notDue();
  {
    const b = session(), s = session();
    try {
      b.send(`begin; select pg_advisory_xact_lock(hashtext('plants.now'), hashtext('${P}')); select 'held=1';`);
      await said(b, 'held');
      const rows = JSON.stringify(Array.from({ length: 30 }, (_, k) => ({ ts: dayStart + 36000 + k * 60, pv_w: 1, grid_w: 1, load_w: 1 })));
      const t0 = Date.now();
      s.end(`select history.bank_minutes(${step.id}, '${step.claim}', '${rows}'::jsonb, 'plantfeed'); select 'banked=1';`);
      await s.done;
      const ms = Date.now() - t0;
      b.end(`select pg_sleep(0.1); commit;`);
      await b.done;
      check(s.code === 0 && /banked=1/.test(s.out), `bank: went through${s.code ? ` (${first(s)})` : ''}`);
      check(ms < 2000, `bank: did not wait for the build (${ms} ms)`);
      check(must(`select count(*) from plants.feed_minute where plant_id = ${P}`, 'banked') === '30', 'bank: its 30 minutes are kept');
      check(due(), 'bank: the plant is due now');
    } finally { await b.stop(); await s.stop(); }
  }

  // 2. a refill day ends while a build holds the lock and a login removal holds the plant
  notDue();
  {
    const b = session(), d = session(), r = session();
    try {
      b.send(`set lock_timeout = '10s'; begin; select pg_advisory_xact_lock(hashtext('plants.now'), hashtext('${P}')); select 'held=1';`);
      await said(b, 'held');
      d.send(`set lock_timeout = '10s'; select 'pid=' || pg_backend_pid(); select history.step_done('day', ${step.id}, '${step.claim}', 'ok'); select 'done=1';`);
      const dpid = await said(d, 'pid');
      // before SOLAR-935 the day's end waits for the build lock, holding the day
      const dWaited = await waiting(dpid);
      r.send(`set lock_timeout = '10s'; begin; select billing.lock_plants(array[${P}::bigint]); select 'pid=' || pg_backend_pid();
        select 1 from history.days where id = ${step.id} for update; commit; select 'removed=1';`);
      const rpid = await said(r, 'pid');
      if (dWaited) await waiting(rpid);
      b.end(`select 1 from plants.plants where id = ${P} for key share; commit; select 'built=1';`);
      d.end(''); r.end('');
      await Promise.all([b.done, d.done, r.done]);
      check(d.code === 0 && /done=1/.test(d.out), `day end: went through${d.code ? ` (${first(d)})` : ''}`);
      check(r.code === 0 && /removed=1/.test(r.out), `day end: the removal went through${r.code ? ` (${first(r)})` : ''}`);
      check(b.code === 0 && /built=1/.test(b.out), `day end: the build went through${b.code ? ` (${first(b)})` : ''}`);
      check(due(), 'day end: the plant is due now');
    } finally { await b.stop(); await d.stop(); await r.stop(); }
  }
} catch (e) {
  check(false, e.message);
} finally {
  clean();
}
process.exit(failed ? 1 : 0);
