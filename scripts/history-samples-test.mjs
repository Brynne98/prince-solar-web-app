#!/usr/bin/env node
// SOLAR-790 step 2a: the history day step feeds the blocks. LOCAL database only, at the newest
// migration (STATE_DB_URL, local-db.mjs). One plant read through one login, two inverters, a past day:
//   1. a day step banks each inverter's power samples (brand sign) and builds the day's blocks from them
//   2. a day step that lost its claim writes nothing
//   3. history.block_gap: a day with an inverter short of 95% is a hole; time before the first block is not
//   4. history.months_missing: a finished month with solar and no day rows needs a full totals step; the
//      current month does not; a month with only some days still does; a month with every day, or
//      fetched 3 times, does not (SOLAR-790 (a))
//   5. history_jobs 'holds': each inverter's stored history hold, 360 s when none is stored
//   6. history.totals_queue (hourly): a plant once per local day, at the first run after 00:10 there
//   7. a totals step's months: each fetch counted (history_jobs 'totals' months), day_months 'have' lists a
//      month only once held
//   8. history.cost reserves a day step's worst case (7 calls an inverter + 2 for the feed); history.spent hands back what it did not spend in the minute it was taken, counts more, and a
//      step ended in a later minute hands nothing back and counts its calls there too
// Each case runs in a transaction that is rolled back. Exit 0: all held. Exit 1: one did not.
import { randomUUID } from 'node:crypto';
import { psql } from './local-db.mjs';

const u = randomUUID(), a = randomUUID(), l = randomUUID(), claim = randomUUID();
const setup = `
  insert into billing.switch_over (switched_at) values (now()) on conflict do nothing;
  insert into auth.users (id, email, created_at) values ('${u}', 'samples-${u}@state.test', now());
  insert into billing.accounts (id, user_id, market, created_at, trial_started_at, trial_ends_at)
  values ('${a}', '${u}', 'ZA', now(), now(), now() + interval '7 days');
  insert into plants.logins (id, account, user_id, brand, username, status, kind) values ('${l}', '${a}', '${u}', 'sunsynk', 'samples-${u}', 'ok', 'login');
  create temp table p on commit drop as select plants.plant_for('sunsynk', 'samples-${u}') id;
  insert into plants.login_plants (login, plant, plant_name, last_seen_at) select '${l}', id, 'Samples', now() from p;
  insert into billing.seats (account, plant, chosen_at) select '${a}', id, now() from p;
  insert into private.inverters (sn, plant_id) select s, id from p, unnest(array['hs790a', 'hs790b']) s;
  -- three days back, a whole day
  create temp table dd on commit drop as
    select (now() at time zone plants.tz((select id from p)))::date - 3 as d,
           public.day_start_epoch_tz((now() at time zone plants.tz((select id from p)))::date - 3, plants.tz((select id from p))) as d0;
  create temp table st on commit drop as with i as (
    insert into history.days (plant, day, kind, why, due_at, claim, claimed_until, version)
    select (select id from p), (select d from dd), 'minutes', 'gap', now(), '${claim}', now() + interval '1 minute',
           (select version from plants.plants where id = (select id from p)) returning id) select id from i;`;
// one inverter's samples every 5 minutes all day: 1,200 W solar, -300 W grid (the brand's sign kept)
const rows = (from = 0, to = 86400) => `(select jsonb_agg(jsonb_build_object('ts', (select d0 from dd) + t, 'pv', 1200, 'load', 900, 'grid', -300, 'batt', 0, 'soc', 50, 'ac', 40))
  from generate_series(${from}, ${to} - 300, 300) t)`;
const bank = (sn, r = rows(), c = claim) => `select public.history_jobs('extras', jsonb_build_object('step', 'day', 'id', (select id from st), 'claim', '${c}', 'sn', '${sn}', 'rows', ${r}));`;
const blocks = (c = claim) => `select public.history_jobs('blocks', jsonb_build_object('id', (select id from st), 'claim', '${c}'));`;

const run = (body, out) => {
  const r = psql(`begin;\nselect set_config('billing.guarded', 'on', true);\n${setup}\n${body}\n${out}\nrollback;`, ['-At', '-v', 'ON_ERROR_STOP=1']);
  if (r.status !== 0) return { err: r.stderr.trim().split('\n')[0] };
  return { out: r.stdout.trim().split('\n').at(-1) };
};
let failed = 0;
const check = (ok, what, got) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}${ok ? '' : ` (got ${JSON.stringify(got)})`}`); if (!ok) failed++; };

// 1.
let r = run(`${bank('hs790a')} ${bank('hs790b')} ${blocks()}`,
  `select count(*) || ' ' || round(sum(pv_wh)) || ' ' || round(sum(grid_neg_wh)) || ' ' || min(covered_s) || ' ' || bool_and(ac_c_max = 40)::text
     from plants.inverter_5m where plant_id = (select id from p) and sn = 'hs790a' and ts >= (select d0 from dd) and ts < (select d0 from dd) + 86400;`);
check(r.out === '288 28800 7200 300 true', '1. a day of samples: 288 blocks, 28.8 kWh solar, 7.2 kWh out to the grid (brand sign kept), each block whole', r);
r = run(`${bank('hs790a')} ${bank('hs790b')} ${blocks()}`,
  `select round(sum(sold_wh)) || ' ' || min(covered_s) from plants.plant_5m where plant_id = (select id from p) and ts >= (select d0 from dd) and ts < (select d0 from dd) + 86400;`);
check(r.out === '14400 300', '1. the plant sells both inverters\' net: 14.4 kWh, every block whole', r);

// 2.
r = run(bank('hs790a', rows(), randomUUID()), 'select 1;');
check(/claim lost/.test(r.err ?? ''), '2. a lost claim: the samples are refused', r);

// 3.
r = run(`${bank('hs790a')} ${bank('hs790b')} ${blocks()}`,
  `select history.block_gap((select id from p), (select d from dd))::text || ' ' || history.block_gap((select id from p), (select d from dd) - 1)::text;`);
check(r.out === 'false false', '3. both inverters whole: no hole; the day before the first block is not judged', r);
r = run(`${bank('hs790a')} ${bank('hs790b', rows(0, 43200))} ${blocks()}`, `select history.block_gap((select id from p), (select d from dd))::text;`);
check(r.out === 'true', '3. one inverter half the day: a hole', r);
r = run(`${bank('hs790a')} ${blocks()}
         insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) select id, (select d0 from dd) + 86400 + 3600, 'hs790b', 300, 300 from p;`,
  `select history.block_gap((select id from p), (select d from dd))::text;`);
check(r.out === 'true', '3. an inverter dead all day and back the next morning: a hole', r);
r = run(`${bank('hs790a')} ${bank('hs790b')} ${blocks()}
         insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) select id, (select d0 from dd) - 5 * 86400, '', 300, 0 from p;`,
  `select history.block_gap((select id from p), (select d from dd) - 1)::text;`);
check(r.out === 'false', '3. a converted plant-level block (sn empty) days before: the day before the first inverter block is not judged', r);
r = run(`${bank('hs790a')} ${bank('hs790b')}`, `select history.block_gap((select id from p), (select d from dd))::text;`);
check(r.out === 'true', '3. samples banked but no blocks (the rebuild failed): a hole, so the day is fetched and built again', r);

// 4.
const cur = `date_trunc('month', now() at time zone plants.tz((select id from p)))::date`;
r = run(`insert into public.plant_energy (plant_id, bucket, period, pv_kwh) values ((select id from p), 'month', ${cur}, 100);`,
  `select history.months_missing((select id from p))::text;`);
check(r.out === 'false', '4. only this month: nothing missing', r);
r = run(`insert into public.plant_energy (plant_id, bucket, period, pv_kwh) values ((select id from p), 'month', (${cur} - interval '2 months')::date, 300);`,
  `select history.months_missing((select id from p))::text;`);
check(r.out === 'true', '4. a finished month with solar and no day rows: missing', r);
r = run(`insert into public.plant_energy (plant_id, bucket, period, pv_kwh) values ((select id from p), 'month', (${cur} - interval '2 months')::date, 300),
                                                                                 ((select id from p), 'day', (${cur} - interval '2 months' + interval '3 days')::date, 10);`,
  `select history.months_missing((select id from p))::text;`);
check(r.out === 'true', '4. that month with one day row: still missing', r);
const m2 = `(${cur} - interval '2 months')::date`;
r = run(`insert into public.plant_energy (plant_id, bucket, period, pv_kwh) values ((select id from p), 'month', ${m2}, 300);
         insert into public.plant_energy (plant_id, bucket, period, pv_kwh)
         select (select id from p), 'day', d::date, 10 from generate_series(${m2}, (${m2} + interval '1 month' - interval '1 day')::date, interval '1 day') d;`,
  `select history.months_missing((select id from p))::text;`);
check(r.out === 'false', '4. that month with every day: not missing', r);
r = run(`insert into public.plant_energy (plant_id, bucket, period, pv_kwh) values ((select id from p), 'month', ${m2}, 300),
                                                                                 ((select id from p), 'day', (${m2} + 3)::date, 10);
         insert into history.month_fetches (plant_id, month, days, tries) select id, ${m2}, 1, 3 from p;`,
  `select history.months_missing((select id from p))::text;`);
check(r.out === 'false', '4. that month fetched 3 times: held, not missing', r);

// 5.
r = run(`insert into plants.inverter_holds (plant_id, sn, live_s, history_s, live_n) select id, 'hs790a', 120, 375, 60 from p;`,
  `select public.history_jobs('holds', jsonb_build_object('plant', (select id from p), 'day', (now() at time zone plants.tz((select id from p)))::date))::text;`);
check(r.out === '{"hs790a": 375, "hs790b": 360}', '5. holds: the stored history hold, 360 s for one not stored', r);

// 5b. temperature-only rows (a failed fallback's) between 5-minute power samples leave the history hold alone
r = run(`${bank('hs790a')} ${bank('hs790a', `(select jsonb_agg(jsonb_build_object('ts', (select d0 from dd) + t, 'ac', 41)) from generate_series(60, 86340, 300) t)`)}`,
  `select hold_s from private.upload_hold((select id from p), (select d0 from dd) + 86400, 'history') where sn = 'hs790a';`);
check(r.out === '375', '5. temperature-only rows between power samples: the history hold stays 375 s', r);

// 6. runs tomorrow (the seat is chosen now) at local 00:05, 00:15, 01:11 (the 00:15 one finished), the day after at 00:12
{
  const at = (day, hm) => `((((now() at time zone plants.tz((select id from p)))::date + ${day}) + time '${hm}') at time zone plants.tz((select id from p)))`;
  const q = (day, hm) => `select history.totals_queue(${at(day, hm)}); select count(*) from history.totals where plant = (select id from p);`;
  r = run(`create temp table n6 (k int) on commit drop;`,
    `${q(1, '00:05')} insert into n6 select count(*) from history.totals where plant = (select id from p);
     ${q(1, '00:15')} insert into n6 select count(*) from history.totals where plant = (select id from p);
     delete from history.totals where plant = (select id from p);
     ${q(1, '01:11')} insert into n6 select count(*) from history.totals where plant = (select id from p);
     ${q(2, '00:12')} insert into n6 select count(*) from history.totals where plant = (select id from p);
     select string_agg(k::text, ' ') from n6;`);
  check(r.out.split('\n').at(-1) === '0 1 0 1', '6. totals queued once a local day, after 00:10', r);
}

// 7. a totals step asks 2 months: one comes back whole, one with 2 days; the second is fetched twice more
{
  const tc = randomUUID();
  const claimT = `insert into history.totals (plant, full_sweep, due_at, claim, claimed_until, version)
    select id, true, now(), '${tc}', now() + interval '1 minute', (select version from plants.plants where id = p.id) from p
    on conflict (plant) do update set claim = excluded.claim, claimed_until = excluded.claimed_until;`;
  const m3 = `(${cur} - interval '3 months')::date`;
  const ym = (m) => `to_char(${m}, 'YYYY-MM')`;
  const days = (m, n) => `(select jsonb_agg(jsonb_build_object('bucket', 'day', 'period', (${m} + k)::date, 'pv_kwh', 10, 'synced_at', now()))
    from generate_series(0, ${n} - 1) k)`;
  const tot = (rws, months) => `select public.history_jobs('totals', jsonb_build_object('step', 'totals', 'id', (select id from p), 'claim', '${tc}',
    'rows', ${rws}, 'months', ${months}));`;
  const both = `jsonb_build_object(${ym(m2)}, extract(day from (${m2} + interval '1 month' - interval '1 day'))::int, ${ym(m3)}, 2)`;
  const allDays = `extract(day from (${m2} + interval '1 month' - interval '1 day'))::int`;
  r = run(`${claimT} ${tot(`(${days(m2, allDays)}) || ${days(m3, 2)}`, both)}`,
    `select (select string_agg(to_char(month, 'MM') || ':' || days || ':' || tries, ' ' order by month) from history.month_fetches where plant_id = (select id from p))
         || ' | ' || jsonb_array_length(history.day_months((select id from p))->'have')
         || ' ' || ((history.day_months((select id from p))->'have'->>0)::date = ${m2})::text;`);
  check(/^\d\d:2:1 \d\d:\d+:1 \| 1 true$/.test(r.out ?? ''), '7. both months counted once; only the whole one is held', r);
  r = run(`${claimT} ${tot(days(m3, 2), `jsonb_build_object(${ym(m3)}, 2)`)} ${tot(`'[]'::jsonb`, `jsonb_build_object(${ym(m3)}, 0)`)} ${tot(days(m3, 2), `jsonb_build_object(${ym(m3)}, 2)`)}`,
    `select tries || ' ' || days || ' ' || history.month_held((select id from p), ${m3})::text from history.month_fetches where plant_id = (select id from p);`);
  check(r.out === '3 2 true', '7. a month fetched 3 times (one empty answer) is held with 2 days', r);
  r = run(`${claimT} ${tot(`'[]'::jsonb`, `jsonb_build_object(${ym(cur)}, 3)`)}`,
    `select count(*) from history.month_fetches where plant_id = (select id from p);`);
  check(r.out === '0', '7. this month, still open, spends no try', r);
}

// 8. reservation and hand-back, at a whole minute
{
  const t0 = `date_trunc('minute', now()) + interval '20 seconds'`;
  r = run(``, `select history.cost('minutes', (select id from p), false, false) || ' ' || history.cost('totals', (select id from p), false, true);`);
  check(r.out === '16 17', '8. a 2-inverter day step reserves 16 calls; a full totals step 17', r);
  const spent = (res, calls, done, taken) => `select history.spent(0, ${res}, ${calls}, ${done}, ${taken});`;
  const row = `select coalesce((select calls from history.calls where minute = date_trunc('minute', ${t0}) and shard = 0), 0)
            || ' ' || coalesce((select calls from history.calls where minute = date_trunc('minute', ${t0}) + interval '1 minute' and shard = 0), 0);`;
  r = run(`delete from history.calls where minute in (date_trunc('minute', ${t0}), date_trunc('minute', ${t0}) + interval '1 minute');
           insert into history.calls (minute, shard, calls) values (date_trunc('minute', ${t0}), 0, 32);
           ${spent(16, 2, `${t0} + interval '10 seconds'`, t0)}`, row);
  check(r.out === '18 0', '8. a step that spent 2 of 16 in its minute hands 14 back', r);
  r = run(`delete from history.calls where minute in (date_trunc('minute', ${t0}), date_trunc('minute', ${t0}) + interval '1 minute');
           insert into history.calls (minute, shard, calls) values (date_trunc('minute', ${t0}), 0, 16);
           ${spent(16, 2, `${t0} + interval '50 seconds'`, t0)}`, row);
  check(r.out === '16 2', '8. one that ended in the next minute hands nothing back and counts its 2 calls there too', r);
  r = run(`delete from history.calls where minute in (date_trunc('minute', ${t0}), date_trunc('minute', ${t0}) + interval '1 minute');
           insert into history.calls (minute, shard, calls) values (date_trunc('minute', ${t0}), 0, 16);
           ${spent(16, 20, `${t0} + interval '10 seconds'`, t0)}`, row);
  check(r.out === '20 0', '8. one that spent 20 of 16 counts 4 more', r);
}

console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
