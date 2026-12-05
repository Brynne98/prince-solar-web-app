#!/usr/bin/env node
// SOLAR-816: one outage start for the Live tile (plants.now_build), the alert and email
// (private.outage_start, as email_plant_apply calls it) and the bell (private.grid_notice_data).
// LOCAL database only, at the newest migration (STATE_DB_URL, local-db.mjs). Made-up plants, a
// reading every minute, 2 days ago:
//   1. On to 10:00, Off from 10:01: since 10:01, no from, from all three
//   2. On to 10:00, no reading 10:01-10:10, Off from 10:11: since 10:11, from 10:00 (over 3 min)
//   3. as 1, then Off readings land late for 09:57-10:00: the start moves to 09:57, everywhere, also
//      read from Live's saved last On (10:00, now Off); and no Off minute after the one seen is taken
//   4. no grid minute known: outage_start null; the bell keeps the notice as it was
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P = 816000001, TZ = 'Africa/Johannesburg';
const sql = (q) => psql(q, ['-At']);
const made = [];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.readings where plant_id between ${P} and ${P} + 9;
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
made.push(...must(sql(`select 'readings_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(1, 4) g) x
  where private.ensure_day_partition('readings', d)`), 'day tables').split('\n').filter(Boolean));
const today = must(sql(`select public.today_tz('${TZ}')`), 'today');
const T0 = Number(must(sql(`select public.day_start_epoch_tz('${today}'::date - 2, '${TZ}') + 36000`), 'T0')); // 10:00
const SEEN = T0 + 1800; // the outage seen at 10:30

// a reading per minute from 08:00 to 10:30: 230 V to `onTo`, 0 V from `offFrom`, none between
const rows = (p, onTo, offFrom) => `insert into public.readings (plant_id, sn, ts, grid_volt_v, device_time)
  select ${p}, 'os${p % 10}', t, case when t <= ${onTo} then 230 else 0 end,
         to_char(to_timestamp(t) at time zone '${TZ}', 'YYYY-MM-DD HH24:MI:SS')
    from generate_series(${T0 - 7200}, ${SEEN}, 60) t where t <= ${onTo} or t >= ${offFrom};`;
must(sql(`set session_replication_role = replica; -- made-up plants: past the guard that drops rows of a plant nobody has
  ${rows(P + 1, T0, T0 + 60)} ${rows(P + 2, T0, T0 + 660)} ${rows(P + 3, T0, T0 + 60)}`), 'setup');

// the three readers of one outage, seen at SEEN
const three = (p) => {
  const out = must(sql(`select coalesce((plants.now_build(${p}, null::plants.now, to_timestamp(${SEEN}))).answer->'grid'->>'since', 'null'),
      coalesce(private.outage_start(${p}, ${SEEN})::text, 'null'),
      private.grid_notice_data(${p}, 'grid_down', jsonb_build_object('since', ${SEEN}))::text`), `readers ${p}`).split('|');
  return { tile: out[0] === 'null' ? null : Number(out[0]), alert: out[1] === 'null' ? null : JSON.parse(out[1]), bell: JSON.parse(out[2]) };
};
const same = (r, since, from) => r.tile === since && r.alert?.since === since && r.bell.since === since
  && r.alert?.from === from && r.bell.from === from;
const show = (r) => `tile ${r.tile}, alert ${JSON.stringify(r.alert)}, bell ${JSON.stringify(r.bell)}`;

const r1 = three(P + 1);
check(same(r1, T0 + 60, undefined), `1. plain outage: since 10:01, no from everywhere (${show(r1)})`);
const r2 = three(P + 2);
check(same(r2, T0 + 660, T0), `2. readings missing 10:01-10:10: since 10:11, from 10:00 everywhere (${show(r2)})`);

must(sql(`set session_replication_role = replica;
  update public.readings set grid_volt_v = 0 where plant_id = ${P + 3} and ts between ${T0 - 180} and ${T0};`), 'late Off');
const r3 = three(P + 3);
check(same(r3, T0 - 180, undefined), `3. Off minutes landed late for 09:57-10:00: since 09:57 everywhere (${show(r3)})`);

// Live's saved last On (10:00) is now an Off minute: read from it, no On is found, read back again
const fromOn = must(sql(`select private.outage_start(${P + 3}, ${SEEN}, ${T0})->>'since'`), 'from saved On');
check(Number(fromOn) === T0 - 180, `3b. from Live's saved last On (10:00, now Off): since 09:57 (${fromOn})`);
// nothing after p_seen: seen at 10:00:30, the first Off minute 10:01 is later
const early = must(sql(`select private.outage_start(${P + 1}, ${T0 + 30})->>'since'`), 'seen early');
check(Number(early) === T0 + 30, `3c. seen at 10:00:30: no Off minute after it is taken (${early})`);

// an outage over a day long: the last On is found a day further back, by every reader
const LONG = T0 - 90000;
must(sql(`set session_replication_role = replica;
  insert into public.readings (plant_id, sn, ts, grid_volt_v, device_time)
  select ${P + 5}, 'os5', t, case when t <= ${LONG} then 230 else 0 end,
         to_char(to_timestamp(t) at time zone '${TZ}', 'YYYY-MM-DD HH24:MI:SS')
    from generate_series(${LONG - 3600}, ${SEEN}, 60) t;`), 'long outage');
const r5 = three(P + 5);
check(same(r5, LONG + 60, undefined), `3d. Off for over a day: since the minute after the last On a day and more back, everywhere (${show(r5)})`);

const r4 = three(P + 4);
const kept = JSON.stringify(r4.bell) === JSON.stringify({ since: SEEN });
check(r4.alert === null && kept, `4. no grid minute: outage_start null, bell keeps the notice (${show(r4)})`);

clean();
console.log(failed ? `\n${failed} check(s) failed` : '\noutage start: one start from the tile, the alert and the bell');
process.exit(failed ? 1 : 0);
