#!/usr/bin/env node
// SOLAR-739: the string check reads its 15 days from an index, not from the table. LOCAL database
// only, at the newest migration (STATE_DB_URL, local-db.mjs). Ten made-up plants, two strings
// each, 16 days of minutes written in minute order, as the poller writes them:
//   1. every strings partition, and one made by private.ensure_day_partition now, has the covering
//      index and vacuums early (a vacuumed page is what lets the index answer alone)
//   2. with the days vacuumed, the function's own statement (the plant and the day bounds
//      hidden from the planner, as inside the function) opens hardly a table row, reads at most
//      a third of the pages it read on the old index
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

// 2. the statement itself
const def = fs.readFileSync(path.join(REPO, 'supabase/schemas/functions/public/api_string_health.sql'), 'utf8').split('$function$')[1].trim().replace(/;$/, '');
const body = def.replace('public.my_plant(p_plant)', `${P}::bigint`).replace('public.plant_tz((select id from pl))', `'Africa/Johannesburg'::text`);
if (!body.includes(`${P}::bigint`) || !body.includes(`'Africa/Johannesburg'`)) { console.error('the function changed shape: fix this test'); clean(); process.exit(1); }
const read = (pre = '') => {
  const out = must(sql(`begin; ${pre} explain (analyze, buffers, format json) ${body}; rollback;`), 'explain');
  const root = JSON.parse(out.slice(out.indexOf('[')))[0].Plan;
  let heap = 0;
  (function walk(n) {
    const on = n['Relation Name'];
    if (on && /^strings_/.test(on) && n['Actual Loops'] > 0)
      heap += n['Node Type'] === 'Index Only Scan' ? n['Heap Fetches'] : n['Actual Rows'] * n['Actual Loops'];
    (n.Plans || []).forEach(walk);
  })(root);
  return { heap, pages: root['Shared Hit Blocks'] + root['Shared Read Blocks'] };
};
const now = read();
const old = read(`do $$ declare r record; begin
  for r in select indexrelid::regclass as i from pg_index where indrelid = 'public.strings'::regclass and pg_get_indexdef(indexrelid) like '%${COVER}' loop execute 'drop index ' || r.i; end loop; end $$;
  create index on public.strings (plant_id, ts desc);`);
console.log(`      pages: ${now.pages} now, ${old.pages} on the old index; table rows opened: ${now.heap} now, ${old.heap} then`);
check(now.heap * 100 <= old.heap, 'at most 1 in 100 of the table rows is opened (a page another transaction holds is not yet vacuumed)');
check(now.pages * 3 <= old.pages, 'at most a third of the old pages');

clean();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
