#!/usr/bin/env node
// SOLAR-780: history.start leaves out days already fetched in full. LOCAL database only, at the
// newest migration (STATE_DB_URL, local-db.mjs). One plant read through one login:
//   1. no day done: the import asks for every day (60 days; one day step brings minutes and temperatures, SOLAR-790)
//   2. every day done: no import at all
//   3. half done: only the other half is asked for
//   4. done before the plant's history was deleted: every day again
//   5. done grid only: not counted as fetched
//   6. done by a gap or check row (no import, may be part of a day): not counted as fetched
//   7. nothing left: the kWh totals sweep is still queued
//   8. done but the day holds no reading: asked for again
// Each case runs in a transaction that is rolled back. Exit 0: all held. Exit 1: one did not.
import { randomUUID } from 'node:crypto';
import { psql } from './local-db.mjs';

const u = randomUUID(), a = randomUUID(), l = randomUUID();
const setup = `
  insert into billing.switch_over (switched_at) values (now()) on conflict do nothing;
  insert into auth.users (id, email, created_at) values ('${u}', 'skip-${u}@state.test', now());
  insert into billing.accounts (id, user_id, market, created_at, trial_started_at, trial_ends_at)
  values ('${a}', '${u}', 'ZA', now(), now(), now() + interval '7 days');
  insert into plants.logins (id, account, user_id, brand, username, status, kind) values ('${l}', '${a}', '${u}', 'sunsynk', 'skip-${u}', 'ok', 'login');
  create temp table p on commit drop as select plants.plant_for('sunsynk', 'skip-${u}') id;
  insert into plants.login_plants (login, plant, plant_name, last_seen_at) select '${l}', id, 'Skip', now() from p;
  insert into billing.seats (account, plant, chosen_at) select '${a}', id, now() from p;
  create temp table top on commit drop as select (now() at time zone plants.tz((select id from p)))::date - 1 d;
  -- the earlier import the done rows came from
  create temp table old on commit drop as with i as (
    insert into history.imports (plant, reason, status, requested_at, floor_day, top_day, finished_at)
    select id, 'link', 'done', now(), (select d from top) - 59, (select d from top), now() from p returning id) select id from i;`;
// done rows for the days the filter picks, closed at the given time
const done = (where, closed = 'now()', gridOnly = false, imp = '(select id from old)', readings = true) => `
  insert into history.days (plant, import, day, kind, why, status, grid_only, due_at, closed_at)
  select (select id from p), ${imp}, (select d from top) - g, k, 'import', 'done', ${gridOnly}, now(), ${closed}
    from generate_series(0, history.days_back() - 1) g cross join (values ('minutes'), ('extras')) x(k)
   where ${where};${readings ? `
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s, pv_wh)
  select (select id from p), public.day_start_epoch_tz((select d from top) - g, plants.tz((select id from p))) + 43200, 'SD1', 300, 300, 0, 0, 80
    from generate_series(0, history.days_back() - 1) g;` : ''}`;
// two statements: one statement's reads would not see the rows its own history.start wrote
const result = `
  create temp table r on commit drop as select coalesce(history.start((select id from p), '${a}', 'switch')::text, 'none') imp;
  select (select imp from r) || '|' ||
         (select count(*) from history.days d join history.imports i on i.id = d.import
           where i.plant = (select id from p) and d.status = 'queued') || '|' ||
         (select count(*) from history.totals t where t.plant = (select id from p) and t.full_sweep);`;

const run = (body) => {
  const r = psql(`begin;\nselect set_config('billing.guarded', 'on', true);\n${setup}\n${body}\n${result}\nrollback;`, ['-At', '-v', 'ON_ERROR_STOP=1']);
  if (r.status !== 0) { console.error(r.stderr); process.exit(1); }
  const [imp, queued, totals] = r.stdout.trim().split('\n').at(-1).split('|');
  return { imp, queued: Number(queued), totals: Number(totals) };
};

let failed = 0;
const check = (ok, what, got) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}${ok ? '' : ` (got ${JSON.stringify(got)})`}`); if (!ok) failed++; };

let r = run('');
check(r.imp !== 'none' && r.queued === 60, '1. no day done: every day asked for', r);
r = run(done('true'));
check(r.imp === 'none' && r.queued === 0, '2. every day done: no import', r);
check(r.totals === 1, '7. nothing left: the kWh totals sweep is still queued', r);
r = run(done('g % 2 = 0'));
check(r.imp !== 'none' && r.queued === 30, '3. half done: the other half only', r);
r = run(done('true', "now() - interval '1 hour'") + `
  insert into private.history_delete_log (at, xid, plant_id, caller, wait_ms, raw_ms, rest_ms, counts)
  values (now() - interval '1 minute', pg_current_xact_id(), (select id from p), 'test', 0, 0, 0, '{}');`);
check(r.imp !== 'none' && r.queued === 60, '4. done before the history was deleted: every day again', r);
r = run(done('true', 'now()', true));
check(r.imp !== 'none' && r.queued === 60, '5. done grid only: every day again', r);
r = run(done('true', 'now()', false, 'null'));
check(r.imp !== 'none' && r.queued === 60, '6. done by a gap or check row: every day again', r);
r = run(done('true', 'now()', false, '(select id from old)', false));
check(r.imp !== 'none' && r.queued === 60, '8. done but no reading that day: every day again', r);

process.exit(failed ? 1 : 0);
