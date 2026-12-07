#!/usr/bin/env node
// SOLAR-739: the string check reads its 15 days from an index, not from the table; since SOLAR-790
// from the 5-minute blocks. LOCAL database
// only, at the newest migration (STATE_DB_URL, local-db.mjs). Ten made-up plants, two strings
// each, 16 days of minutes written in minute order, as the poller writes them:
//   1. every strings partition, and one made by private.ensure_day_partition now, has the covering
//      index and vacuums early (a vacuumed page is what lets the index answer alone)
//   2. the function's own statement reads the 15 days from the blocks by their key, and of the
//      minutes opens only the day tables from the plant's midnight
//   3. a string the alert step holds dead carries its stopped time (deadSince, SOLAR-805), even one
//      with no power in the 15 days; one back while its group is still out (clear_at) and an alive
//      one none
// The rows it makes are removed at the end. Exit 0: all held. Exit 1: one did not.
import fs from 'node:fs';
import path from 'node:path';
import { REPO, psql } from './local-db.mjs';

const P0 = 739000000, P = P0 + 4, DAYS = 16;
const sql = (q) => psql(q, ['-At']);
const KIDS = "select c.relname from pg_inherits i join pg_class c on c.oid = i.inhrelid where i.inhparent = 'public.strings'::regclass order by 1";
const kids = () => sql(KIDS).stdout.trim().split('\n').filter(Boolean);
const made = [];
// its rows, and the day tables it made
const clean = () => {
  const r = sql(`delete from public.strings where plant_id between ${P0} and ${P0 + 9};
    delete from plants.inverter_5m where plant_id between ${P0} and ${P0 + 9};
    delete from plants.string_5m where plant_id between ${P0} and ${P0 + 9};
    delete from plants.plant_5m where plant_id between ${P0} and ${P0 + 9};
    delete from private.string_alert_state where plant_id between ${P0} and ${P0 + 9};
    ${made.map((k) => `drop table if exists public.${k};`).join(' ')}`);
  if (r.status !== 0) { console.error('clean-up failed:', r.stderr); process.exit(1); }
};
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim(); };
let failed = 0;
const check = (ok, what) => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}`); if (!ok) failed++; };

clean();
made.push(...must(sql(`select 'strings_d' || to_char(d, 'YYYYMMDD') from (
    select (now() at time zone 'UTC')::date - g as d from generate_series(0, ${DAYS}) g union all select '2040-01-01') x
  where private.ensure_day_partition('strings', d)`), 'day tables').split('\n').filter(Boolean));
must(sql(`
  set session_replication_role = replica; -- made-up plants: past the guard that drops rows of a plant nobody has
  insert into public.strings (ts, sn, no, volt_v, current_a, power_w, today_kwh, plant_id)
  select m, 'sh' || p, s, 300, 1, case when m % 86400 between 21600 and 57600 then 100 * s + p else 0 end, 0, ${P0} + p
    from generate_series((extract(epoch from now())::bigint / 86400 - ${DAYS}) * 86400, extract(epoch from now())::bigint, 60) m,
         generate_series(0, 9) p, generate_series(1, 2) s
   order by m, p, s;`), 'setup');
const parts = kids();
for (const p of parts) must(sql(`vacuum (analyze) public.${p}`), `vacuum ${p}`);

// 1. every partition
const COVER = '(plant_id, ts) INCLUDE (sn, no, power_w)';
const bad = must(sql(`select coalesce(string_agg(c.relname, ', '), '') from pg_inherits i join pg_class c on c.oid = i.inhrelid
  where i.inhparent = 'public.strings'::regclass
    and (not exists (select 1 from pg_indexes x where x.schemaname = 'public' and x.tablename = c.relname and x.indexdef like '%${COVER}')
         or not coalesce(c.reloptions @> array['autovacuum_vacuum_scale_factor=0.02', 'autovacuum_vacuum_insert_scale_factor=0.02', 'autovacuum_vacuum_insert_threshold=200'], false))`), 'partition check');
check(bad === '', `every strings partition, a new one too, has the covering index and vacuums early${bad ? `: not ${bad}` : ''}`);

// 2. the statement itself (the plant and the day bounds hidden from the planner, as inside the
//    function): the 15 days come from the blocks by their key; of the minutes only today's day table is opened
const def = fs.readFileSync(path.join(REPO, 'supabase/schemas/functions/public/api_string_health.sql'), 'utf8').split('$function$')[1].trim().replace(/;$/, '');
const body = def.replace('public.my_plant(p_plant)', `${P}::bigint`).replace('public.plant_tz((select id from pl))', `'Africa/Johannesburg'::text`);
if (!body.includes(`${P}::bigint`) || !body.includes(`'Africa/Johannesburg'`)) { console.error('the function changed shape: fix this test'); clean(); process.exit(1); }
must(sql(`select plants.blocks_build(${P}, (extract(epoch from now())::bigint / 86400 - ${DAYS}) * 86400, extract(epoch from now())::bigint)`), 'blocks');
must(sql('analyze plants.string_5m'), 'analyze');
// a few test rows are cheaper to scan whole: what is shown is that the key serves the read
const out = must(sql(`set enable_seqscan = off; explain (analyze, format json) ${body}`), 'explain');
// the day table holding the plant's midnight (a UTC day table; midnight in Johannesburg is 22:00 UTC the day before)
const today = must(sql(`select 'strings_d' || to_char(to_timestamp(public.day_start_epoch_tz(public.today_tz('Africa/Johannesburg'), 'Africa/Johannesburg')) at time zone 'UTC', 'YYYYMMDD')`), 'today');
const opened = new Set(), blockScans = [], conds = [];
(function walk(n) {
  const on = n['Relation Name'];
  if (on && /^strings_/.test(on) && n['Actual Loops'] > 0) opened.add(on);
  if (on === 'string_5m') blockScans.push(n['Node Type']);
  if (on === 'string_5m' || n['Index Name'] === 'string_5m_pkey') conds.push(n['Index Cond'] || '');
  (n.Plans || []).forEach(walk);
})(JSON.parse(out.slice(out.indexOf('[')))[0].Plan);
const older = [...opened].filter((k) => k < today);
check(older.length === 0, `no day table of the minutes before the plant's midnight is opened${older.length ? `: ${older.join(', ')}` : ''}`);
check(blockScans.length > 0 && blockScans.every((t) => /Index|Bitmap/.test(t)), `the blocks can be read by their key (${blockScans.join(', ')})`);
// SOLAR-852: each day reads its own blocks by the key: both of the day's bounds sit in the key
// lookup. One read of all 15 days held and gone through once a day spilled to disk on a big plant, 2.2 s cold
// the upper bound is the day's start plus the time of day now (w.len), not a whole day
const dayRead = conds.some((c) => /\(ts >= d\.d0\)/.test(c) && /\(ts < \(d\.d0 \+ \(InitPlan \d+\)\.col1\)\)/.test(c));
check(dayRead, `each day reads its own blocks by the key, both day bounds in the lookup (${conds.join(' | ')})`);

// 3. deadSince: string 1 of the plant dead since an hour ago (the alert step's row), string 2 alive
const since = Math.floor(Date.now() / 1000) - 3600;
must(sql(`set session_replication_role = replica; -- a made-up plant has no plant_config
  insert into private.string_alert_state (plant_id, sn, no, dead, dead_since, clear_at) values (${P}, 'sh4', 1, true, ${since}, null),
    (${P}, 'sh4', 2, false, null, null), (${P}, 'sh4', 3, true, ${since}, null), (${P + 1}, 'sh5', 1, true, ${since}, ${since + 600})`), 'dead string');
const dead = JSON.parse(must(sql(`select coalesce(jsonb_agg(jsonb_build_array(x->'no', x->'deadSince') order by x->'no'), '[]') from (${body}) h(j)
  cross join jsonb_array_elements(h.j->'inverters') i cross join jsonb_array_elements(i->'strings') x where i->>'sn' = 'sh4'`), 'deadSince'));
check(JSON.stringify(dead) === JSON.stringify([[1, since], [2, null], [3, since]]), `a dead string carries its stopped time, one with no power in 15 days too, an alive one none (${JSON.stringify(dead)})`);
must(sql(`select plants.blocks_build(${P + 1}, (extract(epoch from now())::bigint / 86400 - ${DAYS}) * 86400, extract(epoch from now())::bigint)`), 'blocks sh5');
const back = must(sql(`select coalesce(string_agg(x->>'no' || ':' || coalesce(x->>'deadSince', 'null'), ','), 'absent') from (${body.replace(`${P}::bigint`, `${P + 1}::bigint`)}) h(j)
  cross join jsonb_array_elements(h.j->'inverters') i cross join jsonb_array_elements(i->'strings') x where i->>'sn' = 'sh5' and x->>'no' = '1'`), 'back');
check(back === '1:null', `a string back while its group is still out is listed, not stopped (${back})`);
// the long-dead string is added after the check: the other string keeps its comparison (two strings
// of sh4 judged as before, string 3 only shown)
const n4 = must(sql(`select jsonb_array_length(i->'strings') || ' ' || (i->'strings'->2->>'alert' is null) from (${body}) h(j)
  cross join jsonb_array_elements(h.j->'inverters') i where i->>'sn' = 'sh4'`), 'sh4 strings');
check(n4 === '3 true', `a long-dead string is shown after the check, with no verdict of its own (${n4})`);

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
