#!/usr/bin/env node
// SOLAR-790 plan 3a: each reader moved off public.agg_minute gives the same answer as before, on a
// fixture written the way the poller writes both tables (readings per inverter, agg_minute per
// plant: values summed, charge averaged over the inverters above 0, rounded). The old reader is
// the function as origin/main had it before the move (git show), loaded as a pg_temp copy; the
// alert steps' minute lists are their SELECTs, cut out of the old and the new function text.
// Needs STATE_DB_URL (scripts/local-db.mjs). The rows it makes are removed at the end.
// Exit 0: every answer matched. Exit 1: one did not.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const BASE = process.env.AGG_READERS_BASE || '5b04a7fc';   // main before 3a
const P = 790300001, Q = 790300002, E = 790300003;          // plants: two inverters, one, none
const sql = (q) => psql(q, ['-At']);
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };
const clean = () => sql(`set session_replication_role = replica;
  delete from public.readings where plant_id in (${P}, ${Q}, ${E});
  delete from public.agg_minute where plant_id in (${P}, ${Q}, ${E});
  delete from plants.inverter_5m where plant_id in (${P}, ${Q}, ${E});
  delete from plants.plant_5m where plant_id in (${P}, ${Q}, ${E});
  delete from plants.inverter_spans where plant_id in (${P}, ${Q}, ${E});
  delete from private.plant_alert_state where plant_id in (${P}, ${Q}, ${E});
  delete from private.inverters where plant_id in (${P}, ${Q}, ${E});`);
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
const old = (file) => {
  const r = spawnSync('git', ['show', `${BASE}:supabase/schemas/functions/${file}.sql`], { cwd: REPO, encoding: 'utf8' });
  if (r.status !== 0) { console.error(`git show ${file}: ${r.stderr}`); process.exit(1); }
  return r.stdout;
};
const now = Math.floor(Date.now() / 1000);
const m0 = now - now % 60 - 1800;   // half an hour back, on the minute

clean();
// minute k: inverter a, inverter b (charge 0 = no BMS link; null = not read); plant Q one inverter
const rows = [[60, 0], [61, 59], [0, 0], [null, 40], [72, 71], [0, null], [55, 56]];
const rd = [], ag = [];
rows.forEach(([a, b], k) => {
  const t = m0 + k * 60, v = [a, b].filter((x) => x > 0);
  for (const [sn, s] of [['ar1', a], ['ar2', b]]) if (s !== null) rd.push(`(${P}, '${sn}', ${t}, false, ${s}, 1000, 500)`);
  ag.push(`(${P}, ${t}, ${(a !== null) + (b !== null)} * 1000, 500, 0, 0, ${v.length ? Math.round(v.reduce((x, y) => x + y, 0) / v.length) : 'null'}, 'poller')`);
  if (k % 2 === 0) {
    rd.push(`(${Q}, 'aq1', ${t}, false, ${50 + k}, 800, 300)`);
    ag.push(`(${Q}, ${t}, 800, 300, 0, 0, ${50 + k}, 'poller')`);
  }
});
must(sql(`set session_replication_role = replica;
  insert into private.inverters (sn, plant_id) values ('ar1', ${P}), ('ar2', ${P}), ('aq1', ${Q});
  insert into public.readings (plant_id, sn, ts, carried, batt_soc, pv_w, load_w) values ${rd.join(', ')};
  insert into public.agg_minute (plant_id, ts, pv_w, load_w, batt_w, grid_w, soc, source) values ${ag.join(', ')};
  insert into private.plant_alert_state (plant_id, stepped_ts) values (${P}, ${m0 + 60}), (${Q}, 0)
  on conflict (plant_id) do update set stepped_ts = excluded.stepped_ts;
  select plants.blocks_build(${P}, ${m0 - 300}, ${now}), plants.blocks_build(${Q}, ${m0 - 300}, ${now});`), 'fixture');

// 1. the plant's charge: soc_at at every minute (and between, and before any), both plants
{
  const def = old('public/soc_at').replace('public.soc_at(', 'pg_temp.old_soc_at(');
  const ats = [];
  for (let k = -2; k <= rows.length + 12; k++) ats.push(m0 + k * 60, m0 + k * 60 + 30);
  const q = ats.flatMap((t) => [P, Q, E].map((p) => `(${p}, ${t})`)).join(', ');
  const out = must(sql(`${def};
    select count(*) || ' ' || count(*) filter (where pg_temp.old_soc_at(p, t) is distinct from public.soc_at(p, t))
           || ' ' || coalesce(string_agg(case when pg_temp.old_soc_at(p, t) is distinct from public.soc_at(p, t)
                                         then p || '@' || (t - ${m0}) || ':' || coalesce(pg_temp.old_soc_at(p, t), -1) || '/' || coalesce(public.soc_at(p, t), -1) end, ' '), '')
      from (values ${q}) v(p, t);`), 'soc_at').split('\n').at(-1);
  const [n, diff, ex] = [...out.split(' ', 2), out.split(' ').slice(2).join(' ')];
  check(Number(n) > 100 && diff === '0', `soc_at: ${diff} of ${n} answers differ ${ex}`);
}

// 2. the alert steps' minute lists: alerts_minute's plants read at a minute, alerts_now's minutes read
const cut = (text, re, what) => { const m = text.match(re); if (!m) { console.error(`${what} changed shape: fix this test`); clean(); process.exit(1); } return m[1]; };
const cur = (file) => fs.readFileSync(path.join(REPO, `supabase/schemas/functions/${file}.sql`), 'utf8');
{
  const re = /(array\(select distinct [\s\S]*?order by 1\))/;
  const o = cut(old('private/alerts_minute'), re, 'old alerts_minute'), n = cut(cur('private/alerts_minute'), re, 'alerts_minute');
  const per = (expr) => rows.map((_, k) => must(sql(`select ${expr.replaceAll(/\bm\b/g, String(m0 + k * 60))}::text`), 'minute plants')).join('|');
  const a = per(o), b = per(n);
  check(a === b && a.includes(String(Q)), `alerts_minute plants by minute: old ${a} new ${b}`);
}
{
  const re = /(select distinct [\s\S]*?coalesce\(s\.stepped_ts, 0\))/;
  const o = cut(old('public/alerts_now'), re, 'old alerts_now'), n = cut(cur('public/alerts_now'), re, 'alerts_now');
  const run = (q, at) => must(sql(`select coalesce(string_agg(x::text, ',' order by x), '') from (${q.replaceAll('p_ts', String(at)).replaceAll('p_plants', `array[${P}, ${Q}, ${E}]::bigint[]`)}) z(x)`), 'minutes');
  const ats = [m0 + 240, m0 + 420, now];
  const a = ats.map((t) => run(o, t)).join('|'), b = ats.map((t) => run(n, t)).join('|');
  check(a === b && a.length > 10, `alerts_now minutes in the 10 before: old ${a} new ${b}`);
}

// 3. billing.has_history: a plant read, a plant never read
{
  const def = old('billing/has_history').replace('billing.has_history(', 'pg_temp.old_has_history(');
  const out = must(sql(`${def};
    select string_agg(pg_temp.old_has_history(p)::text || '/' || billing.has_history(p)::text, ' ' order by p) from unnest(array[${P}, ${Q}, ${E}]::bigint[]) p;`), 'has_history').split('\n').at(-1);
  check(out === 'true/true true/true false/false', `has_history old/new: ${out}`);
}

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
