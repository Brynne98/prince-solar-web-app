#!/usr/bin/env node
// SOLAR-905: Live's "usually N%" is the median of the last whole days' mean charge in each quarter
// hour (public.q_by_quarter), not the clock hour's mean. LOCAL database only, at the newest migration
// (STATE_DB_URL, local-db.mjs). One made-up plant, one inverter, a 5-minute block every slot for 8
// days at 50%, then:
//   1. 09:00-09:14 at 69% and 09:45-09:59 at 80% every day: the 09:45 quarter reads 80, the 09:00 one 69
//      (the clock hour's mean would be about 70 for both)
//   2. 11:00-11:14 at 99% on every day but one cloudy day at 40%: 99, the median (the mean is about 89)
//   3. the partial days (the window's first and today) at 10% in 11:00-11:14 change nothing
//   4. every quarter of the day has a row, from the whole days only
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P = 905000001, SN = 'uc905', TZ = 'Africa/Johannesburg';
const sql = (q) => psql(q, ['-At']);
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from plants.inverter_5m where plant_id = ${P}; delete from plants.plant_5m where plant_id = ${P};
    delete from private.inverters where plant_id = ${P};`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what, got = '') => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}${ok ? '' : ' (got ' + got + ')'}`); if (!ok) failed++; };

clean();
try {
  check(must(sql(`select public.plant_tz(${P})`), 'tz') === TZ, `the plant's zone is ${TZ}`);
  // every slot of the last 8 local days through now; local time decides the charge
  must(sql(`insert into private.inverters (sn, plant_id) values ('${SN}', ${P});
    insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, soc_last)
    select ${P}, ts, '${SN}', 300, 300,
           case when lt::time >= '09:00' and lt::time < '09:15' then 69
                when lt::time >= '09:45' and lt::time < '10:00' then 80
                when lt::time >= '11:00' and lt::time < '11:15' then
                  case when lt::date in ((now() at time zone '${TZ}')::date, (now() at time zone '${TZ}')::date - 7) then 10
                       when lt::date = (now() at time zone '${TZ}')::date - 3 then 40 else 99 end
                else 50 end
      from (select ts, to_timestamp(ts) at time zone '${TZ}' lt
              from generate_series(extract(epoch from date_trunc('day', now() at time zone '${TZ}') at time zone '${TZ}')::bigint - 8 * 86400,
                                   extract(epoch from now())::bigint - 300, 300) ts) x`), 'slots');
  const rows = must(sql(`select hour || ':' || minute || '=' || soc || '/' || days from public.q_by_quarter(${P}, 7)`), 'rows').split('\n');
  const at = (h, m) => (rows.find((r) => r.startsWith(`${h}:${m}=`)) || '').split('=')[1] || '';
  check(at(9, 45) === '80/6', '09:45 quarter: 80 over 6 whole days', at(9, 45));
  check(at(9, 0) === '69/6', '09:00 quarter: 69', at(9, 0));
  check(at(9, 30) === '50/6', '09:30 quarter: 50', at(9, 30));
  check(at(11, 0) === '99/6', '11:00 quarter: the median 99, not the mean, partial days left out', at(11, 0));
  check(rows.length === 96, 'every quarter of the day has a row', String(rows.length));
  // the app's reply: the same rows, under 'hours', with a minute each
  const reply = must(sql(`set role service_role; select jsonb_array_length(public.api_trends_by_hour(7, ${P})->'hours') || ' ' ||
    (public.api_trends_by_hour(7, ${P})->'hours'->39)::text`), 'reply');
  check(/^96 /.test(reply) && reply.includes('"hour": 9') && reply.includes('"minute": 45') && reply.includes('"soc": 80'),
    "api_trends_by_hour: 96 rows, the 40th is 09:45 at 80", reply);
} finally { clean(); }
process.exit(failed ? 1 : 0);
