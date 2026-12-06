#!/usr/bin/env node
// SOLAR-815: every writer of History's queue locks its rows in one order (plant id up, then newest
// day first), so two writers never deadlock. LOCAL database only, at the newest migration
// (STATE_DB_URL, local-db.mjs). Two plants read by one account, each with a few minutes 13 days
// back, so the check finds gaps on both:
//   1. the race (20 rounds): S0 holds the totals row of plant X while S1 turns both on
//      (billing.request_history [Y, X]) and S2 runs the check. Even rounds: X is the plant the check
//      reached first before SOLAR-815 (plants in an hourly order): S1 held Y's days and waited for X
//      while S2 held X's and waited for Y, "deadlock detected" every round. Odd rounds: X is the
//      higher id, so the check (plant id up now) meets S1's rows on Y and waits. Neither session may
//      fail, and the check must have waited in every odd round.
//   2. the order itself: request_history([higher, lower]) starts the lower plant's import first; the
//      check and history.gap_queue add rows plant id up, newest day first.
//   3. history.take skips a row another writer holds instead of waiting on it (its logins come in a
//      random order, so a wait could close a cycle).
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { DB_ARGS, ENV, PSQL, psql } from './local-db.mjs';

const sql = (q) => psql(q, ['-At']);
const run = (q) => new Promise((done) => {
  const p = spawn(PSQL, ['-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1', ...DB_ARGS], { env: ENV });
  let err = '', out = '';
  p.stdout.on('data', (d) => { out += d; });
  p.stderr.on('data', (d) => { err += d; });
  p.on('close', (code) => done({ code, err: err.trim(), out }));
  p.stdin.end(q);
});
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
let clean = () => {};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };

const u = randomUUID(), a = randomUUID(), l = randomUUID();
const [P1, P2] = [1, 2].map((i) => Number(must(sql(`select plants.plant_for('sunsynk', 'order-${i}-${u}')`), 'plant')));
const PS = `(${P1}, ${P2})`;
const reset = `
  delete from history.days where plant in ${PS}; delete from history.import_accounts where import in (select id from history.imports where plant in ${PS});
  delete from history.imports where plant in ${PS}; delete from history.totals where plant in ${PS};
  delete from history.minute_days where plant_id in ${PS};
  delete from billing.account_events where account = '${a}' and kind = 'history_fetch';`;
clean = () => sql(`begin;
  select set_config('billing.guarded', 'on', true);
  delete from public.agg_minute where plant_id in ${PS}; delete from plants.inverter_5m where plant_id in ${PS};
  ${reset}
  delete from billing.seats where account = '${a}';
  delete from plants.login_plants where login = '${l}'; delete from plants.logins where id = '${l}';
  delete from billing.account_events where account = '${a}'; delete from billing.accounts where id = '${a}';
  delete from auth.users where id = '${u}';
  delete from plants.plants where id in ${PS};
  commit;`);

// a few minutes on each plant 13 days back: the plant's first minute, so the check looks at all 14 days
must(sql(`begin;
  insert into billing.switch_over (switched_at) values (now()) on conflict do nothing;
  insert into auth.users (id, email, created_at) values ('${u}', 'order-${u}@state.test', now());
  insert into billing.accounts (id, user_id, market, created_at, trial_started_at, trial_ends_at)
  values ('${a}', '${u}', 'ZA', now(), now(), now() + interval '7 days');
  insert into plants.logins (id, account, user_id, brand, username, status, kind) values ('${l}', '${a}', '${u}', 'sunsynk', 'order-${u}', 'ok', 'login');
  insert into plants.login_plants (login, plant, plant_name, last_seen_at) select '${l}', p, 'Order', now() from unnest(array[${P1}, ${P2}]) p;
  insert into billing.seats (account, plant, chosen_at) select '${a}', p, now() from unnest(array[${P1}, ${P2}]) p;
  -- (a block: the check reads the blocks, SOLAR-790 plan 3b)
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s, pv_wh)
  select p, public.day_start_epoch_tz((now() at time zone plants.tz(p))::date - 13, plants.tz(p)) + 36000, '', 300, 0, 0, 0, 1
    from unnest(array[${P1}, ${P2}]) p;
  commit;`), 'setup');

let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

// 1. the race
let deadlocks = 0, errors = [], waited = 0;
for (let i = 0; i < 20; i++) {
  must(sql(`begin; ${reset} insert into history.totals (plant, due_at) select p, now() + interval '1 day' from unnest(array[${P1}, ${P2}]) p; commit;`), 'reset');
  const X = i % 2 ? Math.max(P1, P2) : Number(must(sql(`select p from unnest(array[${P1}, ${P2}]) p
     order by md5(p::text || ':' || (extract(epoch from now())::bigint / 3600)::text), p limit 1`), 'first'));
  const Y = X === P1 ? P2 : P1;
  const tag = `order-${u.slice(0, 8)}-${i}`;
  // S0 lets go once S2 waits on a lock (or after 3 s), and says whether it did
  const s0 = run(`begin; select 1 from history.totals where plant = ${X} for update \\g /dev/null
    do $$ declare t timestamptz := clock_timestamp(); begin
      while clock_timestamp() - t < interval '3 s' and not exists (select 1 from pg_stat_activity
              where application_name = '${tag}-s2' and wait_event_type = 'Lock') loop
        perform pg_sleep(0.01); perform pg_stat_clear_snapshot();
      end loop; end $$;
    select 'waited=' || exists (select 1 from pg_stat_activity where application_name = '${tag}-s2' and wait_event_type = 'Lock');
    commit;`);
  await wait(150);
  const s1 = run(`set application_name = '${tag}-s1'; set deadlock_timeout = '100ms';
    select billing.request_history('${a}', array[${Y}, ${X}]::bigint[], now(), false, 'switch');`);
  await wait(150);
  const s2 = run(`set application_name = '${tag}-s2'; select history.check_queue();`);
  const rs = await Promise.all([s0, s1, s2]);
  for (const r of rs) {
    if (/deadlock detected/i.test(r.err)) deadlocks++;
    else if (r.code !== 0) errors.push(r.err.split('\n')[0]);
  }
  if (i % 2 && /waited=true/.test(rs[0].out)) waited++;
}
check(deadlocks === 0 && errors.length === 0, `20 races of turn-on beside the check: ${deadlocks} deadlocks${errors.length ? `, ${errors.join('; ')}` : ''}`);
check(waited === 10, `the check waited on the turn-on's rows in ${waited} of 10 odd rounds (the race was run)`);

// 2. the order
const [lo, hi] = [Math.min(P1, P2), Math.max(P1, P2)];
must(sql(`begin; ${reset} commit;`), 'reset');
must(sql(`select billing.request_history('${a}', array[${hi}, ${lo}]::bigint[], now(), false, 'switch')`), 'request');
const imps = must(sql(`select plant from history.imports where plant in ${PS} order by id`), 'imports').split('\n').map(Number);
check(imps.join() === [lo, hi].join(), `request_history([${hi}, ${lo}]) starts ${lo} first (imports: ${imps.join(', ')})`);
const inOrder = (what) => {
  const ids = must(sql(`select count(*) filter (where nid < id) from (select id, plant, day,
      lead(id) over (order by plant, day desc) nid from history.days where plant in ${PS} and why = '${what}') x`), what);
  return ids === '0';
};
check(inOrder('import'), 'the imports\' days are added plant id up, newest day first');
must(sql(`begin; ${reset} commit;`), 'reset');
const q = JSON.parse(must(sql(`select history.check_queue()::text`), 'check'));
check(q.minute_days > 0 && inOrder('check'), `the check's ${q.minute_days} days are added plant id up, newest day first`);
must(sql(`begin; ${reset} commit;`), 'reset');
must(sql(`select history.gap_queue(${lo}, extract(epoch from now() - interval '3 days')::bigint, extract(epoch from now())::bigint)`), 'gap');
check(inOrder('gap'), 'gap_queue adds its days newest first');

// 3. history.take skips a row another writer holds (here a due totals row), never waits on it
must(sql(`begin; ${reset} insert into history.totals (plant, due_at) values (${lo}, now() - interval '1 minute');
  -- take reserves calls per minute; nothing is fetched here, so none are handed back
  delete from history.calls where minute = date_trunc('minute', now()); commit;`), 'reset');
const hold = run(`begin; select 1 from history.totals where plant = ${lo} for update; select pg_sleep(3); commit;`);
await wait(300);
const t0 = Date.now();
const took = await run(`select history.take(0, 1)::text;`);
const ms = Date.now() - t0;
await hold;
const steps = took.code === 0 ? JSON.parse(took.out.trim() || '[]') : null;
check(steps && ms < 2000 && !steps.some((x) => x.step === 'totals' && x.plant === lo),
  `take beside a held totals row returns in ${ms} ms without it${took.code ? `: ${took.err.split('\n')[0]}` : ''}`);
const after = JSON.parse(must(sql(`delete from history.calls where minute = date_trunc('minute', now()); select history.take(0, 1)::text`), 'take'));
check(after.some((x) => x.step === 'totals' && x.plant === lo), 'and takes it once it is let go');
must(sql(`delete from history.calls where minute = date_trunc('minute', now())`), 'calls');

clean();
process.exit(failed ? 1 : 0);
