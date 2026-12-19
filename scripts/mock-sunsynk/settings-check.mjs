#!/usr/bin/env node
// Settings round-trips as a signed-in user: api_plant_settings_set saves the settings and
// refuses anything else (SOLAR-687; the table takes no direct writes), and the client_errors
// insert path. Run after seed-users.mjs.
//   eval "$(supabase status -o env | grep -E '^(API_URL|ANON_KEY|DB_URL)=')"
//   STATE_DB_URL="$DB_URL" node scripts/mock-sunsynk/settings-check.mjs
import { psql } from '../local-db.mjs';

const API = (process.env.API_URL || "").replace(/"/g, "");
const ANON = (process.env.ANON_KEY || "").replace(/"/g, "");
if (!API || !ANON) { console.error("API_URL / ANON_KEY missing"); process.exit(1); }
// the database is checked local (local-db.mjs); the API that makes users must be too
if (!['127.0.0.1', 'localhost', '[::1]'].includes(new URL(API).hostname)) { console.error(`refusing: ${API} is not local`); process.exit(1); }
let failures = 0;
const check = (ok, what) => { console.log((ok ? "  ok   " : "  FAIL ") + what); if (!ok) failures++; };
async function session(email) {
  const r = await (await fetch(`${API}/auth/v1/token?grant_type=password`, { method: "POST", headers: { apikey: ANON, "Content-Type": "application/json" }, body: JSON.stringify({ email, password: "devpassword123" }) })).json();
  if (!r.access_token) throw new Error(`sign-in ${email}`);
  return r;
}
const h = (jwt, extra = {}) => ({ apikey: ANON, Authorization: `Bearer ${jwt}`, "Content-Type": "application/json", Prefer: "return=representation", ...extra });
const set = async (jwt, plant, patch) => {
  const res = await fetch(`${API}/rest/v1/rpc/api_plant_settings_set`, { method: "POST", headers: h(jwt), body: JSON.stringify({ p_plant: plant, p_patch: patch }) });
  return { status: res.status, row: await res.json().catch(() => null) };
};
// the plant each seed login brings (ids are given out at link time)
const plantOf = (login) => Number(psql(`select min(lp.plant) from plants.login_plants lp join plants.logins l on l.id = lp.login
                                         where l.username = '${login}' and lp.gone_at is null`, ["-At"]).stdout.trim());
const mine = plantOf("shared@mock"), theirs = plantOf("family@mock");

const s = await session("shared@local.test");
const jwt = s.access_token;
console.log(`shared@local.test on plant ${mine}`);
const cur = (await (await fetch(`${API}/rest/v1/plant_config?plant_id=eq.${mine}`, { headers: h(jwt) })).json())[0];
const SETTINGS = ["tariff_import", "battery_reserve_pct", "battery_reserve_confirmed", "battery_kwh", "battery_groups", "system_kwp", "panel_groups"];
// the same values written back
let r = await set(jwt, mine, Object.fromEntries(SETTINGS.map(k => [k, cur[k]])));
check(r.status === 200 && r.row?.updated_by === s.user.id, `settings save, updated_by set by the trigger (${r.status})`);
r = await set(jwt, mine, { has_battery: true });
check(r.status === 200 && r.row?.has_battery === true && r.row?.battery_by_owner === true, `owner can confirm a battery (${r.status})`);
for (const body of [{ battery_by_owner: true }, { features_source: "detected" }, { batt_positive_means: "charging" }, { batt_sign_source: "detected" },
  { battery_banks: "shared" }, { tariff_export: -1 }, { tariff_export: "NaN" }, { timezone: "UTC" }, { currency: "USD" }, { updated_by: null }, { plan: "pro" }]) {
  r = await set(jwt, mine, body);
  check(r.status === 400, `${Object.keys(body).join(", ")} refused (${r.status})`);
}
// no direct write to the table any more
let res = await fetch(`${API}/rest/v1/plant_config?plant_id=eq.${mine}`, { method: "PATCH", headers: h(jwt), body: JSON.stringify({ tariff_import: cur.tariff_import }) });
check(res.status === 401 || res.status === 403, `direct table write refused (${res.status})`);
// another user's plant
r = await set(jwt, theirs, { tariff_import: 99 });
check(r.status === 403, `settings on ${theirs} refused (${r.status})`);
// client_errors: own row inserts, someone else's user_id refused
res = await fetch(`${API}/rest/v1/client_errors`, { method: "POST", headers: h(jwt, { Prefer: "return=minimal" }), body: JSON.stringify({ user_id: s.user.id, message: "settings-check test error", app_version: "test" }) });
check(res.status === 201, `client_errors insert as self (${res.status})`);
res = await fetch(`${API}/rest/v1/client_errors`, { method: "POST", headers: h(jwt, { Prefer: "return=minimal" }), body: JSON.stringify({ user_id: "00000000-0000-0000-0000-000000000001", message: "spoof" }) });
check(res.status >= 400, `client_errors insert as someone else refused (${res.status})`);
res = await fetch(`${API}/rest/v1/client_errors?select=id`, { headers: h(jwt) });
check(res.status >= 400 || (await res.json()).length === 0, `client_errors not readable by a user`);
console.log(failures ? `\n${failures} FAILED` : "\nALL PASS");
process.exit(failures ? 1 : 0);
