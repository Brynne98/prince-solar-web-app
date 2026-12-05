#!/usr/bin/env node
// SOLAR-786: the battery sign check compares rows by time, not by row count. LOCAL database only,
// at the newest migration (STATE_DB_URL, local-db.mjs). One made-up plant whose inverter uploads
// every 5 minutes: a real row every 300 s for 3 hours, the raw power negative while the charge
// climbs (so + means discharging), the poller having taken + as charging. Its older days are rolled
// up already: a readings_5m row 40 days back, agg_5m rows 70 days back (one all poller, one with
// the brand's refill minutes).
//   1. the check decides "discharging" (it never voted before: the row 30 back was 150 min back)
//   2. the raw rows turn round
//   3. the rolled-up rows turn round too: readings_5m, and agg_5m with no refill; the refill slot
//      is left as it is
//   4. a second plant with one real row every 30 min only: no vote (too few rows to see the sign hold)
//   5. inverters uploading every 1, 2, 5 and 10 minutes (one plant each), reversed sign: each decides
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const P = 786000001, P2 = 786000002, SN = 'bs786', PACES = [1, 2, 5, 10];
const sql = (q) => psql(q, ['-At']);
const made = [];
const clean = () => {
  const r = sql(`set session_replication_role = replica;
    delete from public.readings where plant_id in (${P}, ${P2}) or plant_id between ${P} + 10 and ${P} + 30; delete from public.readings_5m where plant_id = ${P};
    delete from public.agg_minute where plant_id = ${P};
    delete from public.agg_5m where plant_id = ${P}; delete from plants.inverter_holds where plant_id between ${P} and ${P} + 30;
    delete from public.plant_config where plant_id in (${P}, ${P2}) or plant_id between ${P} + 10 and ${P} + 30;
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
made.push(...must(sql(`select 'readings_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(-1, 2) g) x
  where private.ensure_day_partition('readings', d)`), 'day tables').split('\n').filter(Boolean));
const now = Math.floor(Date.now() / 1000), t0 = now - 3 * 3600;
must(sql(`
  set session_replication_role = replica; -- made-up plant: past the guard that drops rows of a plant nobody has
  insert into public.plant_config (plant_id) values (${P});
  insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried)
  select ${P}, '${SN}', t, 1, 20 + (t - ${t0}) / 300, -2000, 2000, false from generate_series(${t0}, ${now} - 60, 300) t;
  insert into public.readings_5m (plant_id, sn, ts, n, batt_w_avg, batt_w_min, batt_w_max, batt_pos_w_avg, batt_neg_w_avg)
  values (${P}, '${SN}', ${(now - 40 * 86400) - (now % 300)}, 5, 1000, 500, 1500, 1000, 0);
  insert into public.agg_5m (plant_id, ts, n, n_poller, n_refill, batt_w_avg, batt_w_min, batt_w_max, batt_pos_w_avg, batt_neg_w_avg)
  values (${P}, ${(now - 70 * 86400) - (now % 300)}, 5, 5, 0, 1000, 500, 1500, 1000, 0),
         (${P}, ${(now - 70 * 86400) - (now % 300) + 300}, 5, 2, 3, 1000, 500, 1500, 1000, 0);
  -- history minutes (SOLAR-787): one of the brand's P-bat, banked in the sign then stored, one worked out
  insert into public.agg_minute (plant_id, ts, batt_w, source, batt_calc) values
    (${P}, ${now - 10 * 86400 - now % 60}, 1500, 'invhistory', false), (${P}, ${now - 10 * 86400 - now % 60 + 60}, 1500, 'invhistory', true);
  insert into public.plant_config (plant_id) values (${P2});
  insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried)
  select ${P2}, '${SN}b', t, 1, 20 + (t - ${now - 6 * 3600}) / 600, -2000, 2000, false from generate_series(${now - 6 * 3600}, ${now} - 60, 1800) t;`), 'setup');

const r = JSON.parse(must(sql(`set session_replication_role = replica; select public.batt_sign_detect(${P}, 'charging');`), 'sign check'));
check(r.decided === true && r.detected === 'discharging', `5-minute uploads decide: ${JSON.stringify(r.votes)} -> ${r.detected || 'nothing'}`);
check(Number(must(sql(`select count(*) from public.readings where plant_id = ${P} and batt_w <> -2000`), 'raw')) === 0, 'the raw rows turn round');
const r5 = must(sql(`select batt_w_avg || ' ' || batt_w_min || ' ' || batt_w_max || ' ' || batt_pos_w_avg || ' ' || batt_neg_w_avg from public.readings_5m where plant_id = ${P}`), 'readings_5m');
check(r5 === '-1000 -1500 -500 0 1000', `readings_5m 40 days back turns round: ${r5}`);
const a5 = must(sql(`select string_agg(n_refill || ':' || batt_w_avg || ' ' || batt_w_min || ' ' || batt_w_max || ' ' || batt_pos_w_avg || ' ' || batt_neg_w_avg, ', ' order by ts) from public.agg_5m where plant_id = ${P}`), 'agg_5m');
check(a5 === '0:-1000 -1500 -500 0 1000, 3:1000 500 1500 1000 0', `agg_5m 70 days back: the poller's slot turns round, the refill slot stays: ${a5}`);
const hist = must(sql(`select string_agg(batt_calc || ':' || batt_w, ' ' order by ts) from public.agg_minute where plant_id = ${P} and source = 'invhistory'`), 'history minutes');
check(hist === 'false:-1500 true:1500', `history minutes: the P-bat one turns round, the worked-out one stays: ${hist}`);
const r2 = JSON.parse(must(sql(`set session_replication_role = replica; select public.batt_sign_detect(${P2}, 'charging');`), 'sparse check'));
check(r2.decided === false, `one row every 30 min: no decision (${JSON.stringify(r2.votes)})`);

// 5. each pace: three hours of real rows, charge climbing 1 % per 5 min, raw power negative
for (const c of PACES) {
  const q = P + 10 + c, s0 = now - 3 * 3600;
  must(sql(`set session_replication_role = replica;
    insert into public.plant_config (plant_id) values (${q});
    insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried, device_time)
    select ${q}, '${SN}-' || ${c}, t, 1, 20 + (t - ${s0}) / 300, -2000, 2000, false, to_char(to_timestamp(t) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      from generate_series(${s0}, ${now} - 60, ${c * 60}) t;
    -- the 21 h before: uploads at the same pace (marked carried, so they don't vote), for the hold's 50 gaps
    insert into public.readings (plant_id, sn, ts, status, batt_soc, carried, device_time)
    select ${q}, '${SN}-' || ${c}, t, 1, 50, true, to_char(to_timestamp(t) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      from generate_series(${s0} - 21 * 3600, ${s0} - 1, ${c * 60}) t;
    -- as the hourly job stores it (SOLAR-790)
    select private.holds_refresh(${q});`), 'pace');
  const rc = JSON.parse(must(sql(`set session_replication_role = replica; select public.batt_sign_detect(${q}, 'charging');`), 'pace check'));
  check(rc.decided === true && rc.detected === 'discharging', `every ${c} min: ${JSON.stringify(rc.votes)} -> ${rc.detected || 'nothing'}`);
}

// 6. a 10-minute logger (hold 750 s) with one 14-minute gap just before a half hour: the gap is
//    before that vote's earlier row, so it doesn't stop the vote (it stopped it when every gap in
//    the 35-min frame counted)
{
  const q = P + 30, s0 = now - 3 * 3600 - (now - 3 * 3600) % 600;
  const real = [s0 - 840, ...Array.from({ length: Math.floor((now - 60 - s0) / 600) + 1 }, (_, i) => s0 + i * 600)];
  must(sql(`set session_replication_role = replica;
    insert into public.plant_config (plant_id) values (${q});
    insert into public.readings (plant_id, sn, ts, status, batt_soc, batt_power_w, batt_w, carried, device_time)
    select ${q}, '${SN}-gap', t, 1, 20 + (t - ${s0 - 840}) / 300, -2000, 2000, false, to_char(to_timestamp(t) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      from unnest(array[${real}]::bigint[]) t;
    insert into public.readings (plant_id, sn, ts, status, batt_soc, carried, device_time)
    select ${q}, '${SN}-gap', t, 1, 50, true, to_char(to_timestamp(t) at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      from generate_series(${s0 - 840} - 21 * 3600, ${s0 - 840} - 600, 600) t;
    select private.holds_refresh(${q});`), 'gap plant');
  const want = real.filter((t) => t >= s0 + 1800).length;
  const rg = JSON.parse(must(sql(`set session_replication_role = replica; select public.batt_sign_detect(${q}, 'charging');`), 'gap check'));
  check(rg.votes && rg.votes.discharging === want, `a gap before the earlier row: ${rg.votes && rg.votes.discharging} votes, every half hour from the first full one says ${want}`);
}

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
