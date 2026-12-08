#!/usr/bin/env node
// SOLAR-790 plan 3b: public.agg_minute is no longer written, and what read it reads the raw
// readings and the blocks. On plants with no agg_minute row at all: the poll's save writes none and
// finds its gap from the readings; api_health and api_overview give the last minute read (past the
// raw readings, the newest live block's); History's floor, "ready" and billing.has_history come
// from the blocks. (login_word and email_sweep: plant-state-journey R4, messages-journey 1A and
// reconnect-journey, which seed raw readings only.)
// Needs STATE_DB_URL (scripts/local-db.mjs). The rows it makes are removed at the end.
// Exit 0: every check held. Exit 1: one did not.
import { psql } from './local-db.mjs';

const sql = (q) => psql(q, ['-At']);
let failed = 0;
const check = (ok, what, got = '') => { console.log(`${ok ? 'ok  ' : 'FAIL'}  ${what}${ok ? '' : ` (${got})`}`); if (!ok) failed++; };
const must = (r, what) => { if (r.status !== 0) { console.error(`${what} failed:`, r.stderr); clean(); process.exit(1); } return r.stdout.trim().split('\n').at(-1); };
const plant = (v) => must(sql(`select plants.plant_for('mock', '${v}')`), 'plant');
const [P, Q, E] = ['790b-w1', '790b-w2', '790b-w3'].map(plant);
const ids = `${P}, ${Q}, ${E}`;
function clean() {
  sql(`set session_replication_role = replica;
    delete from public.readings where plant_id in (${ids});
    delete from plants.inverter_5m where plant_id in (${ids}); delete from plants.plant_5m where plant_id in (${ids});
    delete from plants.inverter_spans where plant_id in (${ids}); delete from private.gaps where plant_id in (${ids});
    delete from history.days where plant in (${ids}); delete from private.inverters where plant_id in (${ids});
    delete from plants.inverter_holds where plant_id in (${ids}); delete from plants.now where plant in (${ids});`);
}
const drop = () => must(sql(`delete from plants.plants where id in (${ids})`), 'plants');
const now = Math.floor(Date.now() / 1000);
let m0 = now - now % 60 - 1800;   // half an hour back, on the minute
// the 13 minutes from m0 stay on one plant day (SAST), or the gap in 3 queues two days
if (Math.floor((m0 + 7200) / 86400) !== Math.floor((m0 + 780 + 7200) / 86400)) m0 -= 3600;
const old = now - now % 300 - 20 * 86400;   // a block 20 days back, past the raw readings

clean();
// P: one inverter read at m0 and m0 + 60; Q: one live block 20 days back, no reading; E: nothing
// (guarded, as the poll's save writes them: the readings' trigger records the inverter's span the blocks need)
must(sql(`set billing.guarded = 'on';
  insert into private.inverters (sn, plant_id) values ('aw1', ${P});
  insert into public.readings (plant_id, sn, ts, carried, pv_w, load_w) values (${P}, 'aw1', ${m0}, false, 1000, 500), (${P}, 'aw1', ${m0 + 60}, false, 1000, 500);
  select plants.blocks_build(${P}, ${m0 - 300}, ${m0 + 120});
  insert into plants.inverter_5m (plant_id, ts, sn, covered_s, live_s, voted_s, grid_off_s) values (${Q}, ${old}, 'aw2', 120, 120, 0, 0);`), 'fixture');
// plan 2: the table itself is gone
const none = () => must(sql(`select count(*) from pg_class where oid = to_regclass('public.agg_minute')`), 'agg table');

// 1. the last minute read: the readings; past them the newest live block's last minute
{
  const h = must(sql(`select (public.api_health(${P})->>'lastTs') || ' ' || (public.api_overview(${P})->>'lastTs') || ' ' || (public.api_health(${Q})->>'lastTs')
    || ' ' || coalesce(public.api_health(${E})->>'lastTs', '-') || ' ' || (public.api_health(${E})->>'stale')`), 'health');
  check(h === `${m0 + 60} ${m0 + 60} ${old + 240} - true`, 'api_health / api_overview lastTs: the newest reading; past them the newest live block; none: stale', h);
}

// 2. History's floor and "ready", billing.has_history: the blocks
{
  const r = must(sql(`select history.floor_ts(${P}) || ' ' || history.ready(${P}) || ' ' || history.floor_ts(${Q}) || ' ' || history.ready(${Q})
    || ' ' || coalesce(history.floor_ts(${E})::text, '-') || ' ' || history.ready(${E})
    || ' ' || billing.has_history(${Q}) || ' ' || billing.has_history(${E})`), 'floor');
  check(r === `${m0 - m0 % 300} true ${old} true - false true false`, 'floor_ts, ready, has_history from the blocks', r);
}

// 3. the poll's save: no agg_minute row; the gap from the last reading (12 minutes: queued for History)
{
  const t = m0 + 60 + 720;
  // (as poll_commit_v2 calls it: guarded)
  const r = must(sql(`set billing.guarded = 'on'; select public.poll_commit(gen_random_uuid(), ${t},
      jsonb_build_array(jsonb_build_object('plant_id', ${P}, 'sn', 'aw1', 'ts', ${t}, 'carried', false, 'pv_w', 900)),
      '[]', jsonb_build_array(jsonb_build_object('plant_id', ${P}, 'pv_w', 900)), '[]', '[]', null, null)::text`), 'save');
  const g = must(sql(`select coalesce(string_agg(from_ts || '-' || to_ts, ','), '') || ' ' ||
      (select count(*) from history.days d where d.plant = ${P} and d.why = 'gap' and d.status = 'queued') from private.gaps where plant_id = ${P}`), 'gaps');
  const j = JSON.parse(r);
  check(j.plants?.includes(Number(P)) && j.gaps?.includes(Number(P)) && g === `${m0 + 60}-${t} 1` && none() === '0',
    'poll_commit: plants from the readings, the gap from the last reading, queued; no agg_minute row', `${r} ${g} agg ${none()}`);
}

check(none() === '0', 'no agg_minute row for the test plants', none());
clean();
drop();
console.log(failed ? `${failed} failed` : 'all held');
process.exit(failed ? 1 : 0);
