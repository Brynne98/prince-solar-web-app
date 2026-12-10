#!/usr/bin/env node
// SOLAR-902: a refused login sends only its own alerts. A plant with two inverters, one (or the whole
// plant) 60+ minutes quiet, through email_sweep: no "No readings" / "Inverter quiet" while the login
// is refused, nor in the 60 min after it came back; one once that has passed, and with no reconnect.
// LOCAL database only (STATE_DB_URL, local-db.mjs). Exit 0: every case right. Rows made first, removed at the end.
import { psql } from './local-db.mjs';

const U = '00000000-0000-0000-0000-000000000902';
const U2 = '00000000-0000-0000-0000-000000000903';   // a second owner's login on the same plant, not reading it
const must = (q, what) => { const r = psql(q, ['-At']); if (r.status !== 0) { console.error(`${what}:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const V = String(979020000 + Date.now() % 100000);   // a new plant each run: a plant has one free week
let P = 0;
function clean() {
  if (!P) return;
  const r = psql(`delete from public.email_queue where plant_id = ${P}; delete from public.readings where plant_id = ${P}; delete from private.inverter_alert_state where plant_id = ${P};
        delete from private.plant_alert_state where plant_id = ${P}; delete from private.inverters where plant_id = ${P};
        delete from plants.now where plant = ${P}; delete from billing.seats where plant = ${P};
        delete from plants.login_plants where plant = ${P}; delete from plants.logins where username in ('relink902', 'relink902b');
        delete from public.plant_config where plant_id = ${P}; delete from history.imports where plant = ${P};
        delete from private.history_delete_queue where plant_id = ${P}; delete from billing.plant_facts where plant = ${P};
        delete from billing.account_events where account in (select id from billing.accounts where user_id in ('${U}', '${U2}'));
        delete from billing.accounts where user_id in ('${U}', '${U2}'); delete from auth.users where id in ('${U}', '${U2}');
        delete from plants.plants where id = ${P};`);
  if (r.status !== 0) { console.error('clean-up:', r.stderr); process.exitCode = 1; }
}
P = Number(must(`select plants.plant_for('sunsynk', '${V}')`, 'plant'));
must(`insert into auth.users (id, email) values ('${U}', 'relink902@t.test'), ('${U2}', 'relink902b@t.test');
do $$ declare a uuid; l uuid := gen_random_uuid(); begin
  insert into billing.accounts (user_id, market, created_at, trial_started_at, trial_ends_at) values ('${U}', 'ZA', now(), now(), now() + interval '7 days') returning id into a;
  perform plants.link_login(a, 'sunsynk', 'relink902', '[{"id":"${V}","name":"Relink"}]', now(), 'owner', l);
  perform billing.set_chosen_plants(a, array[${P}], now());
  insert into billing.accounts (user_id, market, created_at, trial_started_at, trial_ends_at) values ('${U2}', 'ZA', now(), now(), now() + interval '7 days') returning id into a;
  perform plants.link_login(a, 'sunsynk', 'relink902b', '[{"id":"${V}","name":"Relink"}]', now(), 'owner', gen_random_uuid());
end $$;
insert into public.plant_config (plant_id) values (${P}) on conflict do nothing;
insert into private.inverters (sn, plant_id) values ('9902X', ${P}), ('9902Y', ${P});
update plants.brand_state set down = false, up_at = null, clear_since = null`, 'setup');

// shape 'inverter': the plant steps every minute, inverter X's last upload 61 min back (the slave
// on 10 Dec). shape 'plant': nothing on the plant for 61 min. login: status, and when it came back.
// A refused login keeps its last try's word (account_mark sets status only); tried just now is the
// hardest case.
const state = (shape, status, back, otherBack = null) => must(`begin; delete from public.email_queue where plant_id = ${P};
  delete from plants.now where plant = ${P}; delete from public.readings where plant_id = ${P};
  delete from private.inverter_alert_state where plant_id = ${P}; delete from private.plant_alert_state where plant_id = ${P};
  insert into private.plant_alert_state (plant_id, last_dev, new_ts, stepped_ts)
    select ${P}, d, d, d from (select floor(extract(epoch from now()) / 60)::bigint * 60 - ${shape === 'plant' ? 3660 : 0} d) x;
  insert into private.inverter_alert_state (plant_id, sn, last_dev, new_ts, upload_s)
    select ${P}, '9902X', m - 3660, m - 3660, 300 from (select floor(extract(epoch from now()) / 60)::bigint * 60 m) x;
  update plants.logins set status = '${status}', last_try = 'ok', vendor_n = 0, last_try_at = now(),
         reconnected_at = ${back == null ? 'null' : `now() - interval '${back} minutes'`} where username = 'relink902';
  update plants.logins set status = 'ok', reconnected_at = ${otherBack == null ? 'null' : `now() - interval '${otherBack} minutes'`}
   where username = 'relink902b'; commit;`, 'state');
const count = (kind) => Number(must(`select count(*) from public.email_queue where plant_id = ${P} and kind = '${kind}'`, 'count'));
let failed = 0;
const check = (label, ok, why = '') => { console.log(`${ok ? 'ok   ' : 'FAIL '} ${label}${ok ? '' : ' ' + why}`); if (!ok) failed++; };
const sweep = () => must('select public.email_sweep()', 'sweep');

try {
  for (const shape of ['inverter', 'plant']) {
    state(shape, 'ok', null);
    sweep();
    check(`${shape}: control, quiet 61 min, no reconnect: one notice`, count('logger_stale') === 1, String(count('logger_stale')));

    state(shape, 'needs_reconnect', null);
    sweep();
    check(`${shape}: login refused: none`, count('logger_stale') === 0, String(count('logger_stale')));

    state(shape, 'ok', 2);
    sweep();
    check(`${shape}: login back 2 min ago: none`, count('logger_stale') === 0, String(count('logger_stale')));

    state(shape, 'ok', 61);
    sweep();
    check(`${shape}: login back 61 min ago, still quiet: one notice`, count('logger_stale') === 1, String(count('logger_stale')));

    state(shape, 'ok', null, 2);
    sweep();
    check(`${shape}: another login on the plant back 2 min ago, reading login fine: one notice`, count('logger_stale') === 1, String(count('logger_stale')));
  }
  // 10 Dec in order, one state throughout: refused, signed in again (the logins trigger stamps
  // reconnected_at), the slave's next upload lands and the step runs: no "quiet" and no "back"
  state('inverter', 'needs_reconnect', null);
  sweep();
  must(`update plants.logins set status = 'ok', last_try_at = now() where username = 'relink902'`, 'sign in again');
  check('the trigger stamped the reconnect', must(`select reconnected_at > now() - interval '1 minute' from plants.logins where username = 'relink902'`, 'stamp') === 't');
  sweep();
  const MIN = `(select max(new_ts) from private.plant_alert_state where plant_id = ${P}) + 60`;
  must(`insert into public.readings (plant_id, sn, ts, carried, device_time, status)
    select ${P}, '9902X', m, false, to_char(to_timestamp(m - 5) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'), '1' from (select ${MIN} m) x`, 'save');
  const before = must(`select last_dev from private.inverter_alert_state where plant_id = ${P} and sn = '9902X'`, 'before');
  must(`select public.email_poll_step(${MIN}, '[]', array[${P}]::bigint[])`, 'step');
  const after = must(`select last_dev || ' ' || stale from private.inverter_alert_state where plant_id = ${P} and sn = '9902X'`, 'after');
  check('the step took the new upload', Number(after.split(' ')[0]) > Number(before) && after.endsWith(' false'), `${before} -> ${after}`);
  sweep();
  check('10 Dec order: no quiet, no back', count('logger_stale') === 0 && count('logger_back') === 0,
    `${count('logger_stale')} ${count('logger_back')}`);
} finally { clean(); }
process.exit(failed ? 1 : process.exitCode || 0);
