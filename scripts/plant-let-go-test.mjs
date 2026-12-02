#!/usr/bin/env node
// SOLAR-749: a plant nobody keeps loses its settings with its readings. LOCAL database only, at the
// newest migration (STATE_DB_URL, local-db.mjs).
//   1. scripts/sql/plant-let-go-tests.sql: each way a plant is let go, and each way it is still kept
//   2. the delete's last step (plants.purge) beside a link, a settings save, a first setup, a poll
//      save and an account deletion: no deadlock, and a plant linked meanwhile keeps its settings
// Its rows are <x>@letgo749.test / letgo749-<x> and are removed. Exit 0: all held.
//   SCAN=1 also prints where a deleted account's plant still shows, table by table
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import path from 'node:path';
import { DB_ARGS, ENV, PSQL, REPO, psql } from './local-db.mjs';

const r = psql(readFileSync(path.join(REPO, 'scripts/sql/plant-let-go-tests.sql'), 'utf8'), ['-At', '-v', `scan=${process.env.SCAN ? 1 : 0}`]);
if (process.env.SCAN) console.log(r.stdout.split('\n').filter((l) => /^(before|after)/.test(l)).join('\n'));
const lines = (r.stderr || '').split('\n').filter((l) => /ok |FAIL|checks,|ERROR|CONTEXT|LINE/.test(l)).map((l) => l.replace(/^psql:[^:]+:\d+: WARNING:\s*/, ''));
console.log(lines.join('\n') || (r.error ? String(r.error) : '(no output)'));
let failed = r.status === 0 && /\d+ checks, 0 failed/.test(r.stderr) ? 0 : 1;

const sql = (q) => psql(q, ['-At']);
const run = (q) => new Promise((done) => {
  const p = spawn(PSQL, ['-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1', ...DB_ARGS], { env: ENV });
  let err = '', out = '';
  p.stdout.on('data', (d) => { out += d; });
  p.stderr.on('data', (d) => { err += d; });
  p.on('close', (code) => done({ code, err, out }));
  p.stdin.end(`set statement_timeout = '20s';\n${q}`);
});
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const must = (x, what) => { if (x.status !== 0) { console.error(`${what} failed:`, x.stderr); clean(); process.exit(1); } return x.stdout.trim(); };
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

// a plant nobody keeps, with its settings, waiting for its delete's last step
const u = randomUUID(), a = randomUUID(), l = randomUUID(), V = `letgo749-race-${u}`;
const P = Number(must(sql(`select plants.plant_for('sunsynk', '${V}')`), 'plant'));
const clean = () => sql(`update public.app_config set value = 0 where key = 'LET_GO_ON'; delete from private.history_delete_queue where plant_id = ${P}; delete from private.history_delete_log where plant_id = ${P};
  delete from plants.login_plants where plant = ${P}; delete from billing.seats where plant = ${P}; delete from plants.logins where id = '${l}';
  delete from public.plant_config where plant_id = ${P}; delete from public.config_changes where plant_id = ${P};
  delete from private.meta where plant_id = ${P}; delete from private.inverters where plant_id = ${P};
  delete from public.agg_minute where plant_id = ${P};
  delete from billing.account_events where account = '${a}'; delete from auth.users where id = '${u}'; delete from plants.plants where id = ${P};`);
must(sql(`update public.app_config set value = 1 where key = 'LET_GO_ON';
  insert into auth.users (id, email, created_at) values ('${u}', 'race-${u}@letgo749.test', now());
  insert into billing.accounts (id, user_id, market, trial_started_at, trial_ends_at) values ('${a}', '${u}', 'ZA', now(), now() + interval '7 days');
  insert into plants.logins (id, account, user_id, brand, username, status, kind) values ('${l}', '${a}', '${u}', 'sunsynk', '${V}', 'ok', 'login');`), 'setup');
const unkept = `delete from billing.seats where plant = ${P}; delete from plants.login_plants where plant = ${P};
  select public.plant_config_seed('[{"plant_id": ${P}, "timezone": "Africa/Lagos", "lat": "-33", "lon": "18"}]') \\g /dev/null
  select public.meta_upsert('[{"sn": "SN${V}", "alias": "x", "plant_id": ${P}}]') \\g /dev/null
  select public.inverters_seed('[{"sn": "SN${V}", "plant_id": ${P}}]') \\g /dev/null
  insert into billing.plant_facts (plant, history_purged_at) values (${P}, now()) on conflict (plant) do update set history_purged_at = now();
  insert into private.history_delete_queue (plant_id, fenced_at) values (${P}, now()) on conflict do nothing;`;
const step = 'call private.history_delete_run();';
const has = () => must(sql(`select exists (select 1 from public.plant_config where plant_id = ${P})`), 'has') === 't';
const listed = () => must(sql(`select private.history_deleting(${P})`), 'listed') === 't';
const link = `select plants.list_seen('${l}', '[{"vendor_id": "${V}", "name": "Race"}]', now(), 'relink');`;
const deadlock = (xs) => xs.some((x) => /deadlock/i.test(x.err));

// R1 the owner's link is under way (its plant lock held) when the last step comes: the step leaves
//    the plant for the next run, which finds it linked
must(sql(unkept), 'R1');
let g = run(`begin; ${link} select pg_sleep(1.5); commit;`);
await wait(400);
let d = await run(step);
check(d.code === 0 && has() && listed(), `R1 a link under way: the step waits its turn${d.err && ': ' + d.err.trim()}`);
await g;
await run(step);
check(has() && !listed(), 'R1 ... then finds the plant linked and keeps its settings');

// R2 the last step has the plant when the link comes: the link waits, then finds a plant to set up
must(sql(unkept), 'R2');
g = run(`begin; select plants.purge(${P}); select pg_sleep(1); commit;`);
await wait(300);
d = await run(`${link} select 'configured ' || count(*) from public.plants_configured(array[${P}]);`);
await g;
check(d.code === 0 && /configured 0/.test(d.out), `R2 a link after the step waits for it and sets the plant up as new${d.err && ': ' + d.err.trim()}`);

// R3-R6 each writer holds one of the rows the step deletes, then asks for the plant's row
const reads = `select public.poll_commit_v2('{"${P}": 1}'::jsonb, '${l}', extract(epoch from date_trunc('minute', now()))::bigint, '[]', '[]',
  '[{"plant_id": ${P}, "pv_w": 1}]', '[{"sn": "SN${V}", "alias": "y", "plant_id": ${P}}]', '[{"sn": "SN${V}", "plant_id": ${P}}]', null, null);`;
for (const [name, body] of [
  ['R3 a settings save', `update public.plant_config set tariff_import = 3 where plant_id = ${P};`],
  ['R4 a first setup', `select public.plant_config_seed('[{"plant_id": ${P}, "timezone": "Africa/Cairo"}]');`],
  ['R5 a poll save', reads],
  ['R6 an account deletion', `select set_config('request.jwt.claims', json_build_object('sub', '${u}', 'role', 'authenticated')::text, true); select public.api_account_delete();`],
]) {
  must(sql(unkept), name);
  const w = run(`begin; select 1 from public.plant_config where plant_id = ${P} for update; select 1 from private.inverters where plant_id = ${P} for update;
    select pg_sleep(0.6); ${body} select 1 from plants.plants where id = ${P} for update; rollback;`);
  await wait(300);
  const s = await run(`${step}`);
  const x = await w;
  check(!deadlock([s, x]) && s.code === 0 && x.code === 0, `${name} beside the step: no deadlock, neither fails${[s.err, x.err].filter(Boolean).map((e) => ': ' + e.trim().split('\n')[0]).join('')}`);
  await run(step);
  check(!has() && !listed(), `${name}: the next run finishes`);
}
// R7 the step 30 times beside links and removals, real commits: no deadlock, and a plant linked at the end keeps what it has
let dl = 0, bad = '';
for (let i = 0; i < 30; i++) {
  must(sql(unkept), 'R7');
  const out = await Promise.all([run(step), run(link), run(`select public.plant_config_seed('[{"plant_id": ${P}, "timezone": "Africa/Cairo"}]');`)]);
  if (deadlock(out)) dl++; else for (const o of out) if (o.code !== 0) bad = o.err.trim().split('\n')[0];
  const left = must(sql(`select string_agg(t, ',') from (select 'config' t from public.plant_config where plant_id = ${P} union all select 'meta' from private.meta where plant_id = ${P}) x`), 'left');
  // linked first: both stay. Deleted first: the seed may have put the config back for the linked plant, never half of the rest
  if (left === 'meta') bad = 'half deleted';
}
check(dl === 0 && !bad, `R7 30 times beside a link and a setup: ${dl} deadlocks${bad && ', ' + bad}`);

// R8 turned off while a last step is under way: the off waits for it, so nothing is deleted after it answers
must(sql(unkept), 'R8');
g = run(`begin; select plants.purge(${P}); select pg_sleep(1); commit;`);
await wait(300);
const t8 = Date.now();
must(sql(`update public.app_config set value = 0 where key = 'LET_GO_ON'`), 'R8 off');
check(Date.now() - t8 > 400, 'R8 turning it off waits for the step under way');
await g;
// R9 off, and the plant held by another writer: the reading delete still finishes
must(sql(unkept), 'R9');
g = run(`begin; select 1 from plants.plants where id = ${P} for update; select pg_sleep(1); commit;`);
await wait(300);
await run(step);
check(has() && !listed(), 'R9 off and the plant held: off the list at once, settings stay');
await g;

clean();
console.log(failed ? 'plant let go: FAILED' : 'plant let go: all held');
process.exit(failed ? 1 : 0);
