// Billing end-to-end helpers (SOLAR-683). Local stack only: refuses any API or DB that is not 127.0.0.1.
// Env: E2E_API (default http://127.0.0.1:51421), E2E_DB (default postgresql://postgres:postgres@127.0.0.1:51422/postgres),
// E2E_KEY_FILE: a file with PAYSTACK_SECRET_KEY=sk_test_... (never printed), E2E_PAYSTACK (default https://api.paystack.co;
// the stress run points it at load-paystack.mjs).
import { createHmac } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';

export const API = process.env.E2E_API || 'http://127.0.0.1:51421';
export const DB = process.env.E2E_DB || 'postgresql://postgres:postgres@127.0.0.1:51422/postgres';
export const PAYSTACK = process.env.E2E_PAYSTACK || 'https://api.paystack.co';
// the billing function: the stack's edge runtime, or a `deno run` of it on the stand-in (E2E_FN=http://127.0.0.1:8710)
export const FN = process.env.E2E_FN || `${API}/functions/v1`;
for (const u of [API, DB]) if (!/@?127\.0\.0\.1:\d+/.test(u)) throw new Error(`not a local address: ${u}`);
const keyFile = process.env.E2E_KEY_FILE;
export const KEY = keyFile ? fs.readFileSync(keyFile, 'utf8').match(/^PAYSTACK_SECRET_KEY=(.*)$/m)?.[1].trim() : process.env.PAYSTACK_SECRET_KEY;
if (!KEY || (!KEY.startsWith('sk_test_') && PAYSTACK === 'https://api.paystack.co')) throw new Error('a Paystack TEST key is needed (E2E_KEY_FILE)');
// the local stack's well-known demo keys (printed by `supabase start`, not secrets)
export const SRK = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZS1kZW1vIiwicm9sZSI6InNlcnZpY2Vfcm9sZSIsImV4cCI6MTk4MzgxMjk5Nn0.EGIM96RAZx35lJzdJsyH-qQwv8Hdp7fsn3W0YpN81IU';
export const ANON = 'sb_publishable_ACJWlzQHlZjBrEguHvfOxg_3BJgxAaH';
export const ORIGIN = 'http://localhost:3013';
const PSQL = process.env.PSQL || '/opt/homebrew/opt/libpq/bin/psql';

export const q = (sql) => execFileSync(PSQL, ['-X', '-At', '-v', 'ON_ERROR_STOP=1', DB, '-c', sql], { encoding: 'utf8', maxBuffer: 64 << 20 }).trim();
export const qj = (sql) => { const r = q(sql).split('\n').pop(); return r ? JSON.parse(r) : null; };
export const email = (n) => `e2e-${n}@example.com`;
export const uid = (n) => q(`select id from auth.users where email='${email(n)}'`);
export const acc = (n) => q(`select a.id from billing.accounts a join auth.users u on u.id=a.user_id where u.email='${email(n)}'`);

const tokens = new Map();
export async function token(n) {
  if (tokens.has(n)) return tokens.get(n);
  const r = await fetch(`${API}/auth/v1/token?grant_type=password`, { method: 'POST', headers: { apikey: ANON, 'content-type': 'application/json' },
    body: JSON.stringify({ email: email(n), password: 'e2e-pass-123456' }) });
  const t = (await r.json()).access_token; tokens.set(n, t); return t;
}

/** A user with one SunSynk login listing `plants` (brand ids); every plant chosen unless choose=false. */
export async function user(n, plants, { choose = true } = {}) {
  const r = await fetch(`${API}/auth/v1/admin/users`, { method: 'POST', headers: { apikey: SRK, authorization: `Bearer ${SRK}`, 'content-type': 'application/json' },
    body: JSON.stringify({ email: email(n), password: 'e2e-pass-123456', email_confirm: true }) });
  const id = (await r.json()).id;
  if (!id) throw new Error(`user ${n} not made`);
  q(`insert into billing.accounts (user_id, market) values ('${id}','ZA') on conflict do nothing`);
  const list = plants.map((x) => ({ id: String(x), name: 'Plant ' + x }));
  q(`select plants.link_login((select id from billing.accounts where user_id='${id}'), 'sunsynk', '${n}@login.test', '${JSON.stringify(list)}'::jsonb)`);
  if (choose) q(`select billing.set_chosen_plants(a.id, (select array_agg(p) from billing.linked_plants(a.id) p), now()) from billing.accounts a where user_id='${id}'`);
  return id;
}
export const plantIds = (n) => q(`select string_agg(p::text, ',') from billing.linked_plants('${acc(n)}') p`).split(',').filter(Boolean).map(Number);
export const choose = (n, ids) => qj(`select billing.set_chosen_plants('${acc(n)}', '{${ids.join(',')}}'::bigint[], now())`);

export async function fn(path, body, n, { origin = ORIGIN } = {}) {
  const h = { apikey: ANON, 'content-type': 'application/json' };
  if (n) h.authorization = `Bearer ${await token(n)}`;
  if (origin) h.origin = origin;
  const t0 = performance.now();
  const r = await fetch(`${FN}/${path}`, { method: 'POST', headers: h, body: JSON.stringify(body ?? {}) });
  const text = await r.text();
  let j; try { j = JSON.parse(text); } catch { j = { raw: text }; }
  return { status: r.status, ...j, ms: performance.now() - t0 };
}
export const pay = (n, body) => fn('billing/pay', body, n);
export const change = (n, body) => fn('billing/change', body, n);
export const verify = (n, reference) => fn('billing/verify', { reference }, n);
export const run = () => fetch(`${FN}/billing/run`, { method: 'POST', headers: { authorization: `Bearer ${SRK}`, apikey: SRK } })
  .then(async (r) => ({ status: r.status, ...(await r.json().catch(() => ({}))) }));
export const mail = () => fetch(`${API}/functions/v1/notify-email`, { method: 'POST', headers: { authorization: `Bearer ${SRK}`, apikey: SRK } })
  .then(async (r) => ({ status: r.status, ...(await r.json().catch(() => ({}))) }));
/** Sends what is queued now, without the waits (the 2-minute change wait, not_before). */
export const mailNow = async () => { q(`update msg.outbox set not_before=now() where status='queued' and not_before > now() and not_before < now() + interval '1 hour'`); return mail(); };
export const del = async (n) => { const r = await fetch(`${API}/rest/v1/rpc/api_account_delete`, { method: 'POST',
  headers: { apikey: ANON, authorization: `Bearer ${await token(n)}`, 'content-type': 'application/json' }, body: '{}' }); return { status: r.status, body: await r.text() }; };

export async function ps(method, path, body) {
  const r = await fetch(PAYSTACK + path, { method, headers: { Authorization: `Bearer ${KEY}`, 'content-type': 'application/json' }, body: body ? JSON.stringify(body) : undefined });
  return r.json();
}
export async function hook(ev) {
  const raw = JSON.stringify(ev);
  const t0 = performance.now();
  const r = await fetch(`${FN}/billing/webhook`, { method: 'POST', body: raw,
    headers: { 'x-paystack-signature': createHmac('sha512', KEY).update(raw).digest('hex'), 'content-type': 'application/json' } });
  return { status: r.status, body: await r.text(), ms: performance.now() - t0 };
}
/** Paystack's own record of a try, sent as charge.success the way the webhook would. */
export const hookSuccess = async (ref) => hook({ event: 'charge.success', data: (await ps('GET', `/transaction/verify/${ref}`)).data });

export const state = (n) => qj(`select billing.account_state('${acc(n)}')`);
export const screen = (n) => qj(`select set_config('request.jwt.claims', json_build_object('sub','${uid(n)}','role','authenticated')::text, false); select public.api_account_state()`);
export const quote = (n, plan, period) => qj(`select set_config('request.jwt.claims', json_build_object('sub','${uid(n)}','role','authenticated')::text, false); select public.api_plan_quote('${plan}','${period}')`);
export const rows = (n) => qj(`select json_build_object(
  'subs', (select json_agg(json_build_object('plan',plan,'iv',interval,'amt',amount_minor,'offer',offer,'st',status,'ps',period_start,'pe',period_end,'pds',past_due_since,'cancel',cancel_at_period_end,'next_price',next_price,'ended',ended_at) order by started_at) from billing.subscriptions where account='${acc(n)}'),
  'inv', (select json_agg(json_build_object('id',id,'kind',kind,'st',status,'amt',amount_minor,'plan',plan,'iv',interval,'pe',period_end,'paid',paid_at,'next_iv',next_interval) order by created_at) from billing.invoices where account='${acc(n)}'),
  'tries', (select json_agg(json_build_object('ref',pa.reference,'ch',pa.channel,'st',pa.status,'amt',pa.amount_minor,'gw',left(pa.gateway_response,60),'hard',pa.hard_decline,'disp',pa.dispute_status) order by pa.created_at) from billing.payment_attempts pa join billing.invoices i on i.id=pa.invoice where i.account='${acc(n)}'),
  'refunds', (select json_agg(json_build_object('st',r.status,'amt',r.amount_minor,'reason',r.reason,'pid',r.provider_refund_id,'ref',r.reference) order by r.created_at) from billing.refunds r where r.account='${acc(n)}'),
  'cards', (select json_agg(json_build_object('last4',last4,'active',active,'reusable',reusable,'off',disabled_reason) order by created_at) from billing.payment_methods where account='${acc(n)}'))`);
/** Emails queued for the user: kind, status, why dropped. */
export const outbox = (n) => qj(`select coalesce(json_agg(json_build_object('kind',kind,'st',status,'drop',drop_reason,'key',dedupe_key) order by id), '[]') from msg.outbox where user_id='${uid(n)}' and kind not in ('welcome','need_a_hand','add_plant_reminder')`);

/** Moves every billing time of one account back by `iv` (time passing for that account only). */
export function shift(n, iv) {
  const a = acc(n);
  q(`begin;
update billing.accounts set trial_started_at=trial_started_at-'${iv}'::interval, trial_ends_at=trial_ends_at-'${iv}'::interval, created_at=created_at-'${iv}'::interval where id='${a}';
update billing.subscriptions set started_at=started_at-'${iv}'::interval, period_start=period_start-'${iv}'::interval, period_end=period_end-'${iv}'::interval,
  past_due_since=past_due_since-'${iv}'::interval, ended_at=ended_at-'${iv}'::interval, created_at=created_at-'${iv}'::interval where account='${a}';
-- the billing day follows the moved period end (the local day), or the next period snaps to the old day
update billing.subscriptions set billing_day=extract(day from period_end at time zone 'Africa/Johannesburg') where account='${a}';
update billing.invoices set period_start=period_start-'${iv}'::interval, period_end=period_end-'${iv}'::interval, created_at=created_at-'${iv}'::interval, paid_at=paid_at-'${iv}'::interval where account='${a}';
-- a renewal's key is its plan's period end (ensure_renewal), which is the bill's period start
update billing.invoices set period_key=extract(epoch from period_start)::bigint::text where account='${a}' and kind='renewal' and period_key is not null;
update billing.payment_attempts pa set created_at=pa.created_at-'${iv}'::interval, settled_at=pa.settled_at-'${iv}'::interval, claimed_until=pa.claimed_until-'${iv}'::interval,
  verify_unanswered_at=pa.verify_unanswered_at-'${iv}'::interval, dispute_resolved_at=pa.dispute_resolved_at-'${iv}'::interval from billing.invoices i where i.id=pa.invoice and i.account='${a}';
update billing.payment_methods set created_at=created_at-'${iv}'::interval, activated_at=activated_at-'${iv}'::interval where account='${a}';
update billing.refunds set created_at=created_at-'${iv}'::interval, updated_at=updated_at-'${iv}'::interval, next_try_at=next_try_at-'${iv}'::interval, claimed_until=claimed_until-'${iv}'::interval where account='${a}';
update billing.account_events set at=at-'${iv}'::interval where account='${a}';
commit;`);
}
/** Gives the account the saved card of another (a reusable test authorization), as if it had paid with it. */
export function giveCard(n, from) {
  q(`insert into billing.payment_methods (account, provider, customer_code, auth_ref, auth_email, reusable, signature, card_type, last4, exp_month, exp_year, active, created_at, activated_at)
     select '${acc(n)}', provider, customer_code, auth_ref, auth_email, reusable, signature || '-${n}', card_type, last4, exp_month, exp_year, true, now(), now()
       from billing.payment_methods where account='${acc(from)}' and active`);
}

const results = [];
export function check(id, label, pass, detail = '') {
  results.push({ id, label, pass: !!pass, detail: typeof detail === 'string' ? detail : JSON.stringify(detail) });
  console.log(`${pass ? 'PASS' : 'FAIL'} ${id} ${label}${pass ? '' : ' :: ' + (typeof detail === 'string' ? detail : JSON.stringify(detail)).slice(0, 600)}`);
}
export const summary = () => { const f = results.filter((r) => !r.pass); console.log(`\n${results.length - f.length}/${results.length} passed`); return { results, failed: f }; };
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
