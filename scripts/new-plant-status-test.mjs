#!/usr/bin/env node
// SOLAR-968: a plant added again (its old plants.now row kept: Paused, first read long ago) reads
// Setting up from the moment it is chosen until its first new reading, never Paused or Offline.
// A plan back reads at once too; a second account choosing a plant that reads leaves it as it was.
// Unchosen, it reads Paused at once. LOCAL database only (STATE_DB_URL, local-db.mjs).
// Exit 0: every case right. Rows made first, removed at the end.
import { psql } from './local-db.mjs';

const U = '00000000-0000-0000-0000-000000000968';
const U2 = '00000000-0000-0000-0000-000000000969';   // a second owner choosing the same plant
const must = (q, what) => { const r = psql(q, ['-At']); if (r.status !== 0) { console.error(`${what}:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const V = String(979680000 + Date.now() % 100000);   // a new plant each run: a plant has one free week
let P = 0;
function clean() {
  if (!P) return;
  const r = psql(`delete from public.readings where plant_id = ${P}; delete from private.inverters where plant_id = ${P};
        delete from plants.now where plant = ${P}; delete from billing.seats where plant = ${P};
        delete from plants.login_plants where plant = ${P}; delete from plants.logins where username in ('newplant968', 'newplant969');
        delete from private.plant_alert_state where plant_id = ${P};
        delete from public.plant_config where plant_id = ${P}; delete from history.days where plant = ${P}; delete from history.imports where plant = ${P};
        delete from private.history_delete_queue where plant_id = ${P}; delete from billing.plant_facts where plant = ${P};
        delete from billing.account_events where account in (select id from billing.accounts where user_id in ('${U}', '${U2}'));
        delete from billing.accounts where user_id in ('${U}', '${U2}'); delete from auth.users where id in ('${U}', '${U2}');
        delete from plants.plants where id = ${P};`);
  if (r.status !== 0) { console.error('clean-up:', r.stderr); process.exitCode = 1; }
}
P = Number(must(`select plants.plant_for('sunsynk', '${V}')`, 'plant'));
const A = `(select id from billing.accounts where user_id = '${U}')`;
const A2 = `(select id from billing.accounts where user_id = '${U2}')`;
const reading = (ago) => `insert into public.readings (plant_id, sn, ts, carried, device_time, status)
    select ${P}, '9968X', m, false, to_char(to_timestamp(m - 5) at time zone 'Africa/Johannesburg', 'YYYY-MM-DD HH24:MI:SS'), '1'
      from (select floor(extract(epoch from now()) / 60)::bigint * 60 - ${ago} m) x;`;
must(`insert into auth.users (id, email) values ('${U}', 'newplant968@t.test');
insert into billing.accounts (user_id, market, created_at, trial_started_at, trial_ends_at) values ('${U}', 'ZA', now(), now(), now() + interval '7 days');
select plants.link_login(${A}, 'sunsynk', 'newplant968', '[{"id":"${V}","name":"New"}]', now(), 'owner', gen_random_uuid());
insert into public.plant_config (plant_id) values (${P}) on conflict do nothing;
insert into private.inverters (sn, plant_id) values ('9968X', ${P});
-- what a removed plant leaves (13 Dec, 1000000000006): its answer, Paused, read before, its last reading 2 h back
${reading(7200)}
insert into plants.now (plant, built_at, due_at, first_read, answer)
  values (${P}, now() - interval '1 minute', now() + interval '1 hour', true,
          jsonb_build_object('status', 'paused', 'lastTs', extract(epoch from now())::bigint - 7200))
  on conflict (plant) do update set first_read = true, due_at = excluded.due_at, answer = excluded.answer;`, 'setup');

let failed = 0;
const check = (label, ok, why = '') => { console.log(`${ok ? 'ok   ' : 'FAIL '} ${label}${ok ? '' : ' ' + why}`); if (!ok) failed++; };
const status = () => must(`select answer->>'status' from plants.now where plant = ${P}`, 'status');

try {
  // chosen: the seat and the history import open in one transaction, as Add plant does
  must(`select billing.set_chosen_plants(${A}, array[${P}]::bigint[], now())`, 'choose');
  check('import open', must(`select count(*) from history.imports where plant = ${P} and status = 'open'`, 'import') === '1');
  check('chosen: Setting up at once, not the old Paused', status() === 'setting_up', status());

  must(`select plants.now_save(${P})`, 'build');
  check('built again, no reading yet: Setting up, not Offline', status() === 'setting_up', status());

  // the first poll's reading, the choice made at its minute's :59.6 (started_at rounds up to the
  // next :00), built 10 s after that
  must(`${reading(0)} update private.plant_alert_state set started_at = (select max(ts) + 60 from public.readings where plant_id = ${P}) where plant_id = ${P};
    select plants.now_save(${P}, to_timestamp((select max(ts) + 70 from public.readings where plant_id = ${P})));`, 'first reading');
  check('first reading: Live', status() === 'live', status());

  // a plan back with the same plants (no seat row changes): readings start again, built at once
  must(`update plants.now set answer = answer || '{"status": "paused"}', due_at = now() + interval '1 hour' where plant = ${P};
    select billing.readings_resume(${A}, now())`, 'plan back');
  // Live, or Setting up when the resume fell in a later minute than the last reading
  check('plan back: built at once, not the old Paused', ['live', 'setting_up'].includes(status()), status());

  // another account chooses it while it reads (read since 10 min, its last reading 2 min back): still Live
  must(`update private.plant_alert_state set started_at = extract(epoch from now())::bigint - 600 where plant_id = ${P};
    delete from public.readings where plant_id = ${P}; ${reading(120)} select plants.now_save(${P});
    insert into auth.users (id, email) values ('${U2}', 'newplant969@t.test');
    insert into billing.accounts (user_id, market, created_at, trial_started_at, trial_ends_at) values ('${U2}', 'ZA', now(), now(), now() + interval '7 days');
    select plants.link_login(${A2}, 'sunsynk', 'newplant969', '[{"id":"${V}","name":"New"}]', now(), 'owner', gen_random_uuid());`, 'second owner');
  // its seat and readings start as billing.write_seats writes them (its free week is the plant's one, used)
  must(`insert into billing.seats (account, plant, chosen_at) values (${A2}, ${P}, now());
    select billing.readings_start(${A2}, array[${P}]::bigint[], now())`, 'second choice');
  check('a second account chooses it while it reads: Live, not Setting up', status() === 'live', status());

  // many seat rows of one plant in one transaction: one build, never one per row
  const calls = must(`begin; set local track_functions = 'pl';
    update billing.seats set chosen_at = chosen_at where plant = ${P};
    update billing.seats set chosen_at = chosen_at where plant = ${P};
    set constraints all immediate;
    select coalesce((select calls from pg_stat_xact_user_functions where schemaname = 'plants' and funcname = 'now_save'), 0);
    rollback;`, 'bulk');
  check('two seat changes, one transaction: one build', calls === '1', calls);

  // unchosen: Paused at once, not at the next due build
  must(`update plants.now set due_at = now() + interval '1 hour' where plant = ${P};
    update billing.seats set closed_at = now(), close_reason = 'switched' where account = ${A2} and closed_at is null;
    select billing.set_chosen_plants(${A}, array[]::bigint[], now())`, 'unchoose');
  check('unchosen: Paused at once', status() === 'paused', status());
} finally { clean(); }
process.exit(failed ? 1 : process.exitCode || 0);
