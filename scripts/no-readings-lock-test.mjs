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
  const r = psql(`delete from public.email_queue where plant_id = ${P}; delete from public.readings where plant_id = ${P}; delete from private.inverter_alert_state where plant_id = ${P};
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
  delete from plants.now where plant = ${P}; delete from public.readings where plant_id = ${P};
  delete from private.inverter_alert_state where plant_id = ${P}; delete from private.plant_alert_state where plant_id = ${P};
  insert into private.plant_alert_state (plant_id, last_dev, new_ts, stepped_ts) select ${P}, m, m, m from (select floor(extract(epoch from now()) / 60)::bigint * 60 m) x;
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts, upload_s) select ${P}, '9772X', m - 3600, m - 3600, 60 from (select floor(extract(epoch from now()) / 60)::bigint * 60 m) x;
  update plants.logins set status = 'ok', last_try = 'ok', vendor_n = 0, last_try_at = now() where username = 'lock772'; commit;`, 'state');
const count = (kind = 'logger_stale') => Number(must(`select count(*) from public.email_queue where plant_id = ${P} and kind = '${kind}'`, 'count'));
// the quiet inverter's newer reading in the minute after the last step
const MIN = `(select max(new_ts) from private.plant_alert_state where plant_id = ${P}) + 60`;
const save = () => must(`insert into public.readings (plant_id, sn, ts, carried, device_time, status)
  select ${P}, '9772X', m, false, to_char(to_timestamp(m - 5) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'), '1' from (select ${MIN} m) x`, 'save');
const step = () => `select public.email_poll_step(${MIN}, '[]', array[${P}]::bigint[])`;
let failed = 0;
const check = (label, ok, why = '') => { console.log(`${ok ? 'ok   ' : 'FAIL '} ${label}${ok ? '' : ' ' + why}`); if (!ok) failed++; };

try {
  // SOLAR-774: the parts of readings a sweep plans over, by the locks it takes on them; old: those
  // of days before yesterday, of which `had` are there
  const parts = () => {
    const out = must(`begin;
    select count(private.ensure_day_partition('readings', d::date)) from generate_series(current_date - 40, current_date - 3, interval '1 day') d;
    select public.email_sweep();
    select 'had=' || count(*) from pg_class where relkind = 'r' and relname ~ '^readings_d\\d{8}$' and relname < 'readings_d' || to_char(current_date - 1, 'YYYYMMDD');
    select 'any=' || count(distinct c.oid) || ' old=' || count(distinct c.oid) filter (where c.relname ~ '^readings_d' and c.relname < 'readings_d' || to_char(current_date - 1, 'YYYYMMDD'))
      from pg_locks l join pg_class c on c.oid = l.relation
     where l.pid = pg_backend_pid() and l.mode = 'AccessShareLock' and c.relkind = 'r' and c.relname ~ '^readings_(d|y)[0-9m]+$';
    rollback;`, 'parts');
    const n = (k) => Number(out.match(new RegExp(`${k}=(\\d+)`))[1]);
    return { had: n('had'), any: n('any'), old: n('old') };
  };
  state();
  must(`update private.inverter_alert_state set new_ts = new_ts + 3600, last_dev = last_dev + 3600 where plant_id = ${P}`, 'fresh');
  const none = parts();
  check('nothing quiet: no part of readings planned', none.had >= 10 && none.any === 0, JSON.stringify(none));
  state();
  const some = parts();
  check('one quiet: no day before yesterday planned', some.had >= 10 && some.any >= 1 && some.old === 0, JSON.stringify(some));

  // control: with nothing held it goes out
  state();
  must('select public.email_sweep()', 'sweep');
  check('control: 60 minutes quiet, nothing held: one notice', count() === 1, String(count()));

  // its newer reading saved (committed), the step running: it holds the plant's row and has not
  // reached the inverter's, so the state still says quiet
  state();
  save();
  const a = session();
  a.send(`begin; select 1 from private.plant_alert_state where plant_id = ${P} for update;\n    select 'held=1';`);
  await said(a, 'held');
  must('select public.email_sweep()', 'sweep while the step runs');
  check('newer reading saved, step running: none', count() === 0, String(count()));
  a.end('rollback;');
  await a.done;
  must(step(), 'step');
  must('select public.email_sweep()', 'sweep after the step');
  check('the step saw the new reading: none', count() === 0, String(count()));

  // the sweep has marked the inverter, not committed; its reading is then saved: the step waits for
  // the sweep, then sends the back, no deadlock
  state();
  const s = session();
  s.send("begin; select public.email_sweep();\nselect 'held=1';");
  await said(s, 'held');
  save();
  const b = session();
  b.end(`set statement_timeout = '15s'; ${step()};`);
  await new Promise((r) => setTimeout(r, 500));
  check('the step waits for the sweep', b.code === null, `ended ${b.code}`);
  s.end('commit;');
  await Promise.all([s.done, b.done]);
  check('sweep and step both finish', s.code === 0 && b.code === 0, s.err + b.err);
  check('one notice, one back', count() === 1 && count('logger_back') === 1, `${count()} ${count('logger_back')}`);
} finally { clean(); }
process.exit(failed ? 1 : process.exitCode || 0);
