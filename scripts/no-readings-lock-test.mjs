#!/usr/bin/env node
// SOLAR-772: the minute's alert step and email_sweep in two connections, on a plant whose one
// inverter is 60 minutes quiet. LOCAL database only (STATE_DB_URL, local-db.mjs). Exit 0: no false
// notice, no deadlock. The rows are made first and removed at the end.
import { psql, said, session } from './local-db.mjs';

const U = '00000000-0000-0000-0000-000000000773';
const must = (q, what) => { const r = psql(q, ['-At']); if (r.status !== 0) { console.error(`${what}:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const V = String(977200000 + Date.now() % 100000);   // a new plant each run: a plant has one free week
let P = 0;
function clean() {
  if (!P) return;
  const r = psql(`delete from public.email_queue where plant_id = ${P}; delete from private.inverter_alert_state where plant_id = ${P};
        delete from private.plant_alert_state where plant_id = ${P}; delete from private.inverters where plant_id = ${P};
        delete from plants.now where plant = ${P}; delete from billing.seats where plant = ${P};
        delete from plants.login_plants where plant = ${P}; delete from plants.logins where username = 'lock772';
        delete from public.plant_config where plant_id = ${P}; delete from history.imports where plant = ${P};
        delete from private.history_delete_queue where plant_id = ${P}; delete from billing.plant_facts where plant = ${P};
        delete from billing.account_events where account in (select id from billing.accounts where user_id = '${U}');
        delete from billing.accounts where user_id = '${U}'; delete from auth.users where id = '${U}';
        delete from plants.plants where id = ${P};`);
  if (r.status !== 0) { console.error('clean-up:', r.stderr); process.exitCode = 1; }
}
P = Number(must(`select plants.plant_for('sunsynk', '${V}')`, 'plant'));
must(`insert into auth.users (id, email) values ('${U}', 'lock772@t.test');
do $$ declare a uuid; l uuid := gen_random_uuid(); begin
  insert into billing.accounts (user_id, market, created_at, trial_started_at, trial_ends_at) values ('${U}', 'ZA', now(), now(), now() + interval '7 days') returning id into a;
  perform plants.link_login(a, 'sunsynk', 'lock772', '[{"id":"${V}","name":"Lock"}]', now(), 'owner', l);
  perform billing.set_chosen_plants(a, array[${P}], now());
end $$;
insert into public.plant_config (plant_id) values (${P}) on conflict do nothing;
insert into private.inverters (sn, plant_id) values ('9772X', ${P}), ('9772Y', ${P});
update plants.brand_state set down = false, up_at = null, clear_since = null`, 'setup');
const state = () => must(`begin; delete from public.email_queue where plant_id = ${P};
  delete from plants.now where plant = ${P};
  delete from private.inverter_alert_state where plant_id = ${P}; delete from private.plant_alert_state where plant_id = ${P};
  insert into private.plant_alert_state (plant_id, last_dev, new_ts, stepped_ts) select ${P}, m, m, m from (select floor(extract(epoch from now()) / 60)::bigint * 60 m) x;
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts, upload_s) select ${P}, '9772X', m - 3600, m - 3600, 60 from (select floor(extract(epoch from now()) / 60)::bigint * 60 m) x;
  update plants.logins set status = 'ok', last_try = 'ok', vendor_n = 0, last_try_at = now() where username = 'lock772'; commit;`, 'state');
const count = () => Number(must(`select count(*) from public.email_queue where plant_id = ${P} and kind = 'logger_stale'`, 'count'));
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
let failed = 0;
const check = (label, ok, why = '') => { console.log(`${ok ? 'ok   ' : 'FAIL '} ${label}${ok ? '' : ' ' + why}`); if (!ok) failed++; };

try {
  // control: with nothing held it goes out
  state();
  must('select public.email_sweep()', 'sweep');
  check('control: 60 minutes quiet, nothing held: one notice', count() === 1, String(count()));

  // the step has the plant's row and has not reached the inverter's yet
  state();
  const a = session();
  a.send(`begin; select 1 from private.plant_alert_state where plant_id = ${P} for update;
    select 'held=1';`);
  await said(a, 'held');
  must('select public.email_sweep()', 'sweep while the step runs');
  check('step holds the plant: the sweep skips it', count() === 0, String(count()));
  a.end(`update private.inverter_alert_state set new_ts = new_ts + 3600, last_dev = last_dev + 3600 where plant_id = ${P}; commit;`);
  await a.done;
  check('the step finished', a.code === 0, a.err);
  must('select public.email_sweep()', 'sweep after the step');
  check('the step saw the new reading: none', count() === 0, String(count()));

  // the sweep holds both rows: the step waits for it, then runs, no deadlock
  state();
  const s = session();
  s.send("begin; select public.email_sweep();\nselect 'held=1';");
  await said(s, 'held');
  const b = session();
  b.end(`set statement_timeout = '15s'; select public.email_poll_step((select stepped_ts + 60 from private.plant_alert_state where plant_id = ${P}), '[]', array[${P}]::bigint[]);`);
  await wait(500);
  check('the step waits for the sweep', b.code === null, `ended ${b.code}`);
  s.end('commit;');
  await Promise.all([s.done, b.done]);
  check('sweep and step both finish', s.code === 0 && b.code === 0, s.err + b.err);
} finally { clean(); }
process.exit(failed ? 1 : process.exitCode || 0);
