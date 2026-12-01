#!/usr/bin/env node
// Tenancy check across the seeded users (seed-users.mjs): each sees its own plants and nothing
// else, through the same RPCs the browser uses. Each user's plants are the ones its logins list
// (plant ids are given out at link time, SOLAR-680). Exit code decides.
//
//   eval "$(supabase status -o env | grep -E '^(API_URL|ANON_KEY|DB_URL)=')"
//   STATE_DB_URL="$DB_URL" node scripts/mock-sunsynk/tenancy-check.mjs
import { psql } from '../local-db.mjs';

const API = (process.env.API_URL || '').replace(/"/g, '');
const ANON = (process.env.ANON_KEY || '').replace(/"/g, '');
if (!API || !ANON) { console.error('API_URL / ANON_KEY missing'); process.exit(1); }
// the database is checked local (local-db.mjs); the API that makes users must be too
if (!['127.0.0.1', 'localhost', '[::1]'].includes(new URL(API).hostname)) { console.error(`refusing: ${API} is not local`); process.exit(1); }
const PASSWORD = 'devpassword123';
let failures = 0;
const check = (ok, what) => { console.log((ok ? "  ok   " : "  FAIL ") + what); if (!ok) failures++; };
const rows = psql(`select u.email, coalesce(string_agg(distinct lp.plant::text, ','), '')
                     from auth.users u
                     left join plants.logins l on l.user_id = u.id
                     left join plants.login_plants lp on lp.login = l.id and lp.gone_at is null
                    where u.email like '%@local.test' group by u.email`, ['-At', '-F', '|']);
if (rows.status !== 0) { console.error(rows.stderr); process.exit(1); }
const EXPECT = Object.fromEntries(rows.stdout.trim().split('\n').filter(Boolean)
  .map((l) => l.split('|')).map(([e, ps]) => [e, ps ? ps.split(',').map(Number) : []]));
if (Object.keys(EXPECT).length < 2) { console.error('run seed-users.mjs first'); process.exit(1); }
const ALL = [...new Set(Object.values(EXPECT).flat())];
// how many plants each seed user's logins bring (seed-users.mjs, the mock's logins): a link that
// drops a plant fails here, not only in the stored links the expectations come from
const COUNT = { 'dev@local.test': 5, 'family@local.test': 1, 'export@local.test': 2, 'nobatt@local.test': 1, 'shared@local.test': 1 };
for (const [e, n] of Object.entries(COUNT)) check(EXPECT[e]?.length === n, `${e} links ${n} plants (${EXPECT[e]?.length})`);

async function session(email) {
  const r = await (await fetch(`${API}/auth/v1/token?grant_type=password`, {
    method: "POST", headers: { apikey: ANON, "Content-Type": "application/json" }, body: JSON.stringify({ email, password: PASSWORD }),
  })).json();
  if (!r.access_token) throw new Error(`sign-in ${email}: ${JSON.stringify(r)}`);
  return r.access_token;
}
async function rpc(jwt, fn, args = {}) {
  const res = await fetch(`${API}/rest/v1/rpc/${fn}`, {
    method: "POST", headers: { apikey: ANON, Authorization: `Bearer ${jwt}`, "Content-Type": "application/json" }, body: JSON.stringify(args),
  });
  const body = await res.json().catch(() => null);
  return { status: res.status, body };
}
async function rest(jwt, path) {
  const res = await fetch(`${API}/rest/v1/${path}`, { headers: { apikey: ANON, Authorization: `Bearer ${jwt}` } });
  return { status: res.status, body: await res.json().catch(() => null) };
}

for (const [email, plants] of Object.entries(EXPECT)) {
  console.log(email);
  const jwt = await session(email);
  const me = await rpc(jwt, "api_me");
  const mine = ((me.body && me.body.plants) || []).map((p) => p.id).sort();
  check(JSON.stringify(mine) === JSON.stringify([...plants].sort()), `api_me plants = ${mine.join(",")}`);
  for (const pid of plants) {
    const ov = await rpc(jwt, "api_overview", { p_plant: pid });
    check(ov.status === 200 && ov.body && ov.body.plant && Number(ov.body.plant.id) === pid, `api_overview(${pid}) -> own plant`);
    const hist = await rpc(jwt, "api_day", { p_plant: pid, p_date: null });
    check(hist.status === 200, `api_day(${pid})`);
  }
  for (const pid of ALL.filter((p) => !plants.includes(p))) {
    const ov = await rpc(jwt, "api_overview", { p_plant: pid });
    check(ov.status >= 400, `api_overview(${pid}) refused (${ov.status})`);
    const bal = await rpc(jwt, "api_balance", { p_plant: pid });
    check(bal.status >= 400, `api_balance(${pid}) refused (${bal.status})`);
  }
  const cfg = await rest(jwt, "plant_config?select=plant_id");
  const cfgIds = (cfg.body || []).map((r) => Number(r.plant_id)).sort();
  check(JSON.stringify(cfgIds) === JSON.stringify([...plants].sort()), `plant_config rows = ${cfgIds.join(",")}`);
  const agg = await rest(jwt, "agg_minute?select=plant_id&limit=1000");
  const aggIds = [...new Set((agg.body || []).map((r) => Number(r.plant_id)))].sort();
  check(aggIds.every((id) => plants.includes(id)), `agg_minute plants = ${aggIds.join(",")}`);
  const logins = await rpc(jwt, "api_logins");
  check(logins.status === 200 && Array.isArray(logins.body) && logins.body.length > 0, `api_logins -> ${logins.body?.length} logins`);
}
console.log(failures ? `\n${failures} FAILED` : "\nALL PASS");
process.exit(failures ? 1 : 0);
