#!/usr/bin/env node
// SOLAR-794: job_check_costs' inverters read yesterday, the calls-per-inverter alarm's divisor. A
// history backfill writes blocks with no live seconds for an inverter that had no live read: it must
// not raise the count, or a backfill spreads the day's calls thinner and hides a real alarm (7,200 a
// day: 8,000 calls on the one inverter read must still fail it). LOCAL database only, rolled back.
//   STATE_DB_URL=postgresql://postgres:postgres@127.0.0.1:<port>/postgres node scripts/job-check-costs-test.mjs
// Exit 0: the count moves only for live blocks. Exit 1: it does not, or the run failed.
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const helpers = fs.readFileSync(path.join(REPO, 'scripts/sql/plant-state-journey-tests.sql'), 'utf8')
  .split('-- G1: grid now')[0].replace(/^begin;$/m, '');
const sql = `
create temp table t_n (step text, n bigint, calls bigint);
do $$ declare p bigint := pg_temp.plant('costs1', 'Costs'); tz text; y date; lo bigint; begin
  tz := plants.tz(p); y := (now() at time zone plants.market_tz())::date - 1; lo := public.day_start_epoch_tz(y, plants.market_tz());
  perform pg_temp.inv(p, 'C-live'); perform pg_temp.inv(p, 'C-backfill');
  insert into t_n select 'before', (public.job_check_costs()->'calls'->>'inverters')::bigint, (public.job_check_costs()->'calls'->>'calls')::bigint;
  -- the backfill: a day of blocks for an inverter no live read reached
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) select p, lo + m * 300, 'C-backfill', 300, 0 from generate_series(0, 287) m;
  insert into t_n select 'backfill', (public.job_check_costs()->'calls'->>'inverters')::bigint, null;
  -- the inverter read live
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s) select p, lo + m * 300, 'C-live', 300, 300 from generate_series(0, 287) m;
  insert into plants.brand_calls (day, brand, kind, result, calls) values (y, 'sunsynk', 'test:costs', 'ok', 8000);
  insert into t_n select 'live', (public.job_check_costs()->'calls'->>'inverters')::bigint, (public.job_check_costs()->'calls'->>'calls')::bigint;
end $$;
select step || ' ' || n || ' ' || coalesce(calls::text, '') from t_n order by step;`;
const r = psql(`begin;\n${helpers}\n${sql}\nrollback;`, ['-At']);
if (r.status !== 0) { console.error(r.stderr.split('\n').filter((l) => /ERROR|CONTEXT|LINE/.test(l)).join('\n') || r.stderr); process.exit(1); }
const got = Object.fromEntries(r.stdout.trim().split('\n').map((l) => { const [k, n, c] = l.split(' '); return [k, { n: Number(n), calls: c ? Number(c) : null }]; }));
let bad = 0;
const ok = (what, cond) => { console.log(`${cond ? 'ok  ' : 'FAIL'}  ${what}`); if (!cond) bad++; };
ok(`a backfill's blocks add no inverter read (${got.before.n} then ${got.backfill.n})`, got.backfill.n === got.before.n);
ok(`a live inverter's blocks add one (${got.backfill.n} then ${got.live.n})`, got.live.n === got.before.n + 1);
// the alarm as judged (job-check CALLS_PER_INVERTER_DAY): the test's 8,000 calls on its one live inverter
const added = (got.live.calls - got.before.calls) / (got.live.n - got.before.n);
ok(`8,000 calls on the one inverter read stay over 7,200 a day: ${added}`, added > 7200);
process.exit(bad ? 1 : 0);
