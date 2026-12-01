#!/usr/bin/env node
// Create the local dashboard users and link each to its mock SunSynk login(s), through the real
// link function, on today's billing (SOLAR-680): each account pays for Family (5 places) and
// chooses every plant its logins bring. Local stack with the fake SunSynk and the functions
// served (scripts/staging-local.sh).
//
//   eval "$(supabase status -o env | grep -E '^(API_URL|SERVICE_ROLE_KEY|ANON_KEY|DB_URL)=')"
//   STATE_DB_URL="$DB_URL" node scripts/mock-sunsynk/seed-users.mjs
//
// Idempotent: existing users, plans and links are reused. Exit 1 when anything fails.
import { psql } from '../local-db.mjs';

const API = (process.env.API_URL || '').replace(/"/g, '');
const SERVICE = (process.env.SERVICE_ROLE_KEY || '').replace(/"/g, '');
const ANON = (process.env.ANON_KEY || '').replace(/"/g, '');
if (!API || !SERVICE || !ANON) { console.error('API_URL / SERVICE_ROLE_KEY / ANON_KEY missing'); process.exit(1); }
// the database is checked local (local-db.mjs); the API that makes users must be too
if (!['127.0.0.1', 'localhost', '[::1]'].includes(new URL(API).hostname)) { console.error(`refusing: ${API} is not local`); process.exit(1); }

const PASSWORD = 'devpassword123'; // throwaway, same as seed.sql
// One dashboard user per customer shape, plus dev who links every login so the plant
// selector shows all of them on one screen.
const USERS = {
  'dev@local.test':    ['brynne@mock', 'export@mock', 'nobatt@mock', 'shared@mock'],
  'family@local.test': ['family@mock'],
  'export@local.test': ['export@mock'],
  'nobatt@local.test': ['nobatt@mock'],
  'shared@local.test': ['shared@mock'],
};

let failed = 0;
const sql = (q) => {
  const r = psql(q, ['-At']);
  if (r.status !== 0) throw new Error(r.stderr.trim());
  return r.stdout.trim();
};
const j = async (res) => { const t = await res.text(); try { return JSON.parse(t); } catch { return { raw: t, status: res.status }; } };

async function ensureUser(email) {
  const h = { apikey: SERVICE, Authorization: `Bearer ${SERVICE}`, 'Content-Type': 'application/json' };
  const list = await j(await fetch(`${API}/auth/v1/admin/users?per_page=200`, { headers: h }));
  const hit = (list.users || []).find((u) => u.email === email);
  if (hit) return hit.id;
  const r = await j(await fetch(`${API}/auth/v1/admin/users`, { method: 'POST', headers: h, body: JSON.stringify({ email, password: PASSWORD, email_confirm: true }) }));
  if (!r.id) throw new Error(`create ${email}: ${JSON.stringify(r)}`);
  return r.id;
}
async function session(email) {
  const r = await j(await fetch(`${API}/auth/v1/token?grant_type=password`, {
    method: 'POST', headers: { apikey: ANON, 'Content-Type': 'application/json' }, body: JSON.stringify({ email, password: PASSWORD }),
  }));
  if (!r.access_token) throw new Error(`sign-in ${email}: ${JSON.stringify(r)}`);
  return r.access_token;
}
const call = async (jwt, path, body) => fetch(`${API}/${path}`, {
  method: 'POST', headers: { apikey: ANON, Authorization: `Bearer ${jwt}`, 'Content-Type': 'application/json' }, body: JSON.stringify(body),
});

// Family, paid for a month from now, as a payment would leave it (scripts/sql/billing-state-tests.sql pg_temp.pay)
function family(userId) {
  sql(`with a as (select billing.account_of('${userId}') as id)
       insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, extra_place_minor, offer,
                                          status, started_at, billing_day, period_start, period_end)
       select a.id, pr.id, pr.plan, 'ZAR', pr.interval, pr.amount_minor, pr.extra_place_minor, pr.offer, 'active', now(),
              extract(day from now() at time zone 'Africa/Johannesburg'), now(), now() + interval '1 month'
         from a, billing.prices pr
        where pr.plan = 'family' and pr.market = 'ZA' and pr.interval = 'month' and pr.offer is null and pr.active_until is null
          and not exists (select 1 from billing.subscriptions s where s.account = a.id and s.status in ('active', 'past_due'))`);
}

for (const [email, logins] of Object.entries(USERS)) {
  try {
    const id = await ensureUser(email);
    family(id);
    const jwt = await session(email);
    for (const u of logins) {
      const r = await j(await call(jwt, 'functions/v1/link', { username: u, password: 'mock', confirmCost: true }));
      if (!r.ok) failed++;
      console.log(email, '->', u, r.ok ? `ok plants=${(r.plants || []).map((p) => p.id).join(',')}` : `FAIL ${JSON.stringify(r)}`);
    }
    // a login with more than one plant links them unchosen: choose them all, as the pick pop-up does
    const plants = sql(`select coalesce(string_agg(distinct lp.plant::text, ','), '') from plants.login_plants lp
                          join plants.logins l on l.id = lp.login where l.user_id = '${id}' and lp.gone_at is null`);
    const r = await call(jwt, 'rest/v1/rpc/api_choose_plants', { p_plants: plants ? plants.split(',').map(Number) : [] });
    if (!r.ok) failed++;
    console.log(email, 'chose', plants, r.ok ? 'ok' : `FAIL ${r.status} ${await r.text()}`);
  } catch (e) {
    failed++;
    console.log(email, 'FAIL', e.message);
  }
}
console.log(failed ? `${failed} failed` : 'seeded');
process.exit(failed ? 1 : 0);
