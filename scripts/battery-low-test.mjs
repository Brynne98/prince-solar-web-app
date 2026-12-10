#!/usr/bin/env node
// SOLAR-862: the low battery alert, as the minute's alert step (private.email_plant_apply) sends it.
// LOCAL database only (STATE_DB_URL, local-db.mjs). A made-up owner and plant, level 30%, one
// reading a minute over the last few minutes:
//   1. 40, 35: nothing. 29: one alert, routed as one email and one pop-up
//   2. hovering 31, 28, 30, 34: nothing more
//   3. 35 (level + 5) re-arms; 29 again: one more alert
//   4. level off: nothing at 20; on again below it: one alert
//   5. a minute over 15 min old (a catch-up) below the level: nothing sent, state kept, so a fresh
//      minute below it still sends
//   6. a minute with only carried readings (an older upload held over) below the level: nothing
//   7. a minute read this time but from an upload 20 min old (an outage re-read) below it: nothing
// The rows are made first and removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const U = '00000000-0000-0000-0000-000000000862';
const V = String(986200000 + Date.now() % 100000);   // a new plant each run
let P = 0, failed = 0;
const must = (q, what) => { const r = psql(q, ['-At']); if (r.status !== 0) { console.error(`${what}:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
function clean() {
  if (!P) return;
  const r = psql(`delete from msg.outbox where event_id in (select id from public.email_queue where plant_id = ${P});
        delete from public.email_queue where plant_id = ${P}; delete from public.readings where plant_id = ${P};
        delete from private.plant_alert_state where plant_id = ${P}; delete from plants.now where plant = ${P};
        delete from billing.seats where plant = ${P}; delete from plants.login_plants where plant = ${P};
        delete from plants.logins where username = 'low862'; delete from public.plant_config where plant_id = ${P};
        delete from history.imports where plant = ${P}; delete from private.history_delete_queue where plant_id = ${P};
        delete from billing.plant_facts where plant = ${P};
        delete from billing.account_events where account in (select id from billing.accounts where user_id = '${U}');
        delete from billing.accounts where user_id = '${U}'; delete from auth.users where id = '${U}';
        delete from plants.plants where id = ${P};`);
  if (r.status !== 0) { console.error('clean-up:', r.stderr); process.exitCode = 1; }
}

must(`select private.ensure_day_partition('readings', (now() at time zone 'UTC')::date - g) from generate_series(0, 1) g`, 'day tables');
P = Number(must(`select plants.plant_for('sunsynk', '${V}')`, 'plant'));
must(`insert into auth.users (id, email) values ('${U}', 'low862@t.test');
do $$ declare a uuid; l uuid := gen_random_uuid(); begin
  insert into billing.accounts (user_id, market, created_at, trial_started_at, trial_ends_at) values ('${U}', 'ZA', now(), now(), now() + interval '7 days') returning id into a;
  perform plants.link_login(a, 'sunsynk', 'low862', '[{"id":"${V}","name":"Low"}]', now(), 'owner', l);
  perform billing.set_chosen_plants(a, array[${P}], now());
end $$;
insert into public.plant_config (plant_id) values (${P}) on conflict do nothing;
update public.plant_config set battery_alert_pct = 30, has_battery = true where plant_id = ${P};`, 'setup');

// minutes from 14 min ago, one per step
let ts = Number(must(`select floor(extract(epoch from now()) / 60)::bigint * 60 - 840`, 'now'));
// device_time: the upload's own time, plant-local text as the poller writes it (default: the minute)
const dt = (e) => `to_char(to_timestamp(${e}) at time zone plants.tz(${P}), 'YYYY-MM-DD HH24:MI:SS')`;
const step = (soc, at = ts, up = at) => {
  must(`insert into public.readings (plant_id, sn, ts, carried, batt_soc, device_time) values (${P}, '9862X', ${at}, false, ${soc}, ${dt(up)});
    select private.email_plant_apply(${P}, ${at}, '{"has_batt": true, "shared": false}')`, `step ${soc}`);
  if (at === ts) ts += 60;
};
const sent = () => Number(must(`select count(*) from public.email_queue where plant_id = ${P} and kind = 'battery_low'`, 'count'));

step(40); step(35);
check(sent() === 0, '1. 40%, 35%: nothing');
step(29);
check(sent() === 1, '1. 29%: one alert');
const ways = must(`select string_agg(o.channel, ',' order by o.channel) from msg.outbox o
  join public.email_queue q on q.id = o.event_id where q.plant_id = ${P} and q.kind = 'battery_low'`, 'outbox');
check(ways === 'email,push', `1. routed as one email and one pop-up (${ways})`);
const data = JSON.parse(must(`select data from public.email_queue where plant_id = ${P} and kind = 'battery_low'`, 'data'));
check(data.chargePct === 29 && data.levelPct === 30 && data.reservePct === 20, `1. says 29% under 30%, reserve 20% (${JSON.stringify(data)})`);

for (const s of [31, 28, 30, 34]) step(s);
check(sent() === 1, '2. hovering 31, 28, 30, 34: nothing more');
step(35); step(29);
check(sent() === 2, '3. back to 35% re-arms; 29% again: one more');

must(`update public.plant_config set battery_alert_pct = null where plant_id = ${P}`, 'off');
step(40); step(20);
check(sent() === 2, '4. level off: nothing at 20%');
must(`update public.plant_config set battery_alert_pct = 30 where plant_id = ${P}`, 'on');
step(21);
check(sent() === 3, '4. on again while below it: one alert');

// a catch-up minute 20 min old, after a re-arm: sends nothing and moves nothing; a fresh minute then sends
must(`update private.plant_alert_state set batt_low = false, stepped_ts = null where plant_id = ${P};
  delete from public.readings where plant_id = ${P};`, 're-arm');
const old = ts - 1200 - 840;
step(25, old);
const low = must(`select batt_low from private.plant_alert_state where plant_id = ${P}`, 'state');
check(sent() === 3 && low === 'f', `5. a 20-min-old minute below the level: nothing sent, still armed (${low})`);
step(25);
check(sent() === 4, '5. then a fresh minute below it: one alert');

// only carried readings this minute, after a re-arm: nothing
must(`update private.plant_alert_state set batt_low = false where plant_id = ${P}`, 're-arm 2');
must(`insert into public.readings (plant_id, sn, ts, carried, batt_soc, device_time) values (${P}, '9862X', ${ts}, true, 20, ${dt(ts)});
  select private.email_plant_apply(${P}, ${ts}, '{"has_batt": true, "shared": false}')`, 'carried');
ts += 60;
check(sent() === 4, '6. carried readings only: nothing');

// read this time, but the upload is 20 min old (the poller re-reads an old upload during an outage): nothing
step(20, ts, ts - 1200);
check(sent() === 4, '7. an upload 20 min old, read again: nothing');

clean();
process.exit(failed ? 1 : 0);
