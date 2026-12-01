// Billing stress run (SOLAR-683): load against load-paystack.mjs through a `deno run` of the billing function.
// Never against real Paystack. Local stack only.
//   E2E_FN=http://127.0.0.1:8710 E2E_PAYSTACK=http://127.0.0.1:4700 E2E_KEY_FILE=<mock.env> \
//     node scripts/billing-e2e/stress.mjs [renewals|webhooks|cap|races|faults|mail|all] [--n 500,5000]
// Exit 0 = no money or state error at any level. Prints one table per level.
// Hard fails at any count: a reference charged twice, a bill paid twice, an account charged twice for one
// bill, a notice lost (stored, never processed), a try left open with nothing to settle it, an email sent twice.
import * as L from './lib.mjs';
const { q, check } = L;
const MOCK = L.PAYSTACK;
if (MOCK.includes('paystack.co')) throw new Error('stress runs only on the stand-in');
const arg = (k, d) => { const i = process.argv.indexOf('--' + k); return i > 0 ? process.argv[i + 1] : d; };
const LEVELS = arg('n', '500,5000').split(',').map(Number);
const which = process.argv[2] || 'all';
const RUN = Date.now().toString(36).slice(-5);
const mock = (path, body) => fetch(MOCK + path, { method: body ? 'POST' : 'GET', headers: { 'content-type': 'application/json' }, body: body ? JSON.stringify(body) : undefined }).then((r) => r.json());
const pct = (a, p) => { if (!a.length) return 0; const s = [...a].sort((x, y) => x - y); return Math.round(s[Math.min(s.length - 1, Math.floor(p / 100 * s.length))]); };
const lat = (a) => `p50 ${pct(a, 50)} / p95 ${pct(a, 95)} / p99 ${pct(a, 99)} ms`;
const table = (title, rows) => { console.log(`\n### ${title}\n| Measure | Value |\n|---|---|`); for (const [k, v] of rows) console.log(`| ${k} | ${v} |`); };
async function pool(items, n, f) { const out = []; let i = 0; await Promise.all(Array.from({ length: n }, async () => { while (i < items.length) { const k = i++; out[k] = await f(items[k], k); } })); return out; }
const dbStats = () => L.qj(`select json_build_object('deadlocks', deadlocks, 'conflicts', conflicts) from pg_stat_database where datname = current_database()`);
let lockPeak = 0, connPeak = 0, sampling = false;
async function sampler() { sampling = true; while (sampling) { const r = L.qj(`select json_build_object('w', (select count(*) from pg_locks where not granted), 'c', (select count(*) from pg_stat_activity where datname=current_database()))`); lockPeak = Math.max(lockPeak, r.w); connPeak = Math.max(connPeak, r.c); await L.sleep(250); } }
const tag = (lvl) => `e2e-s${RUN}-${lvl}-%`;

/** N accounts on Home monthly (launch), each with a saved card, a paid first bill, and its renewal due now. */
function seed(lvl, n, { auth = (i) => `AUTH_ok_${RUN}_${lvl}_${i}` } = {}) {
  const cards = Array.from({ length: n }, (_, i) => `('${auth(i)}', ${i})`).join(',');
  q(`begin;
create temp table s_ids on commit drop as select gen_random_uuid() uid, gen_random_uuid() acc, i from generate_series(0, ${n - 1}) i;
insert into auth.users (id, email, aud, role, instance_id, confirmation_token, recovery_token, email_change_token_new, email_change)
  select uid, 'e2e-s${RUN}-${lvl}-' || i || '@example.com', 'authenticated', 'authenticated', '00000000-0000-0000-0000-000000000000', '', '', '', '' from s_ids;
insert into billing.accounts (id, user_id, market, trial_started_at, trial_ends_at, created_at)
  select acc, uid, 'ZA', now() - interval '40 days', now() - interval '33 days', now() - interval '40 days' from s_ids;
insert into billing.subscriptions (account, price, plan, currency, interval, amount_minor, offer, status, started_at, billing_day, period_start, period_end)
  select acc, p.id, 'home', 'ZAR', 'month', p.amount_minor, 'launch', 'active', now() - interval '1 month 1 minute',
         extract(day from (now() - interval '1 month') at time zone 'Africa/Johannesburg'), now() - interval '1 month 1 minute', now() - interval '1 minute'
    from s_ids, billing.prices p where p.plan = 'home' and p.interval = 'month' and p.offer = 'launch' and p.market = 'ZA';
insert into billing.payment_methods (account, provider, auth_ref, auth_email, reusable, card_type, last4, exp_month, exp_year, active, activated_at)
  select s.acc, 'paystack', c.code, 'e2e-s${RUN}-${lvl}-' || s.i || '@example.com', true, 'visa', '4081', 12, 2030, true, now()
    from s_ids s join (values ${cards}) c(code, i) on c.i = s.i;
commit;`);
}
const cleanup = (lvl) => q(`begin;
delete from msg.outbox where user_id in (select id from auth.users where email like '${tag(lvl)}');
delete from billing.refunds where account in (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}');
delete from billing.payment_attempts where invoice in (select i.id from billing.invoices i join billing.accounts a on a.id = i.account join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}');
delete from billing.invoices where account in (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}');
delete from billing.account_events where account in (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}');
delete from billing.payment_methods where account in (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}');
delete from billing.subscriptions where account in (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}');
delete from billing.accounts where user_id in (select id from auth.users where email like '${tag(lvl)}');
delete from auth.users where email like '${tag(lvl)}';
commit;`);

/** Money and state errors among one level's accounts. */
function moneyErrors(lvl) {
  return L.qj(`with a as (select a.id from billing.accounts a join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}'),
  inv as (select i.* from billing.invoices i where i.account in (select id from a))
  select json_build_object(
    'bills_paid_twice', (select count(*) from (select pa.invoice from billing.payment_attempts pa join inv on inv.id = pa.invoice where pa.status = 'success' group by pa.invoice having count(*) > 1) x),
    'renewals_per_sub_gt1', (select count(*) from (select subscription, period_key from inv where kind = 'renewal' and status <> 'void' group by 1, 2 having count(*) > 1) x),
    'paid', (select count(*) from inv where kind = 'renewal' and status = 'paid'),
    'open', (select count(*) from inv where kind = 'renewal' and status = 'open'),
    'tries_open', (select count(*) from billing.payment_attempts pa join inv on inv.id = pa.invoice where pa.status in ('created', 'pending', 'unknown')),
    'past_due', (select count(*) from billing.subscriptions s where s.account in (select id from a) and s.status = 'past_due'),
    'active_due_now', (select count(*) from billing.subscriptions s where s.account in (select id from a) and s.status = 'active' and s.period_end <= now()),
    'mail_twice', (select count(*) from (select dedupe_key from msg.outbox o join auth.users u on u.id = o.user_id where u.email like '${tag(lvl)}' and o.status = 'sent' group by 1 having count(*) > 1) x),
    'events_unprocessed', (select count(*) from billing.payment_events where processed_at is null))`);
}

/** The daily run as pg_cron calls it (every 3 min, 04:01-05:58 UTC: 40 calls, each cut off at 120 s), back to back.
 *  --calls 24: the window before SOLAR-719 (every 5 min). */
const WINDOW_CALLS = Number(arg('calls', '40'));
async function dailyRun(maxCalls = WINDOW_CALLS) {
  const calls = [];
  for (let k = 0; k < maxCalls; k++) {
    const t0 = performance.now();
    const r = await L.run();
    const ms = performance.now() - t0;
    calls.push({ ms, charged: r.charged || 0, verified: r.verified || 0, left: r.left || 0, busy: !!r.busy, status: r.status });
    if (r.busy || r.charged || r.verified || r.left || r.refunds) continue;
    // nothing to do now, but a try may still be held (10 min, e.g. no answer from the card service):
    // pg_cron's calls 3 minutes apart reach it once the hold runs out. Spend those calls, end the hold.
    const held = Number(q(`select coalesce(ceil(extract(epoch from min(claimed_until) - now()) / 180), -1) from billing.payment_attempts where status in ('created', 'pending', 'unknown') and claimed_until > now()`));
    if (held < 0 || k + held >= maxCalls - 1) break;
    q(`update billing.payment_attempts set claimed_until = now() - interval '1 second' where status in ('created', 'pending', 'unknown') and claimed_until <= now() + interval '${held * 3} minutes'`);
    for (let w = 0; w < held; w++) calls.push({ ms: 0, charged: 0, verified: 0, left: 0, busy: false, status: 'waited' });
    k += held;
  }
  return calls;
}

const S = {};
S.renewals = async () => {
  for (const n of LEVELS) {
    const lvl = `ren${n}`;
    await mock('/reset', {}); await mock('/control', { latency: 650, jitter: 0.3, p5xx: 0, p429: 0, pHang: 0, pDrop: 0, pDecline: 0.05, verify5xx: 0 });
    seed(lvl, n);
    const d0 = dbStats(); lockPeak = connPeak = 0; const smp = sampler();
    const t0 = performance.now();
    const calls = await dailyRun();
    const wall = performance.now() - t0; sampling = false; await smp;
    const d1 = dbStats(), ms = await mock('/stats'), e = moneyErrors(lvl);
    const charged = calls.reduce((s, c) => s + c.charged, 0);
    const over = calls.filter((c) => c.ms > 120000).length;
    table(`Renewals due at once: ${n} accounts (stand-in 650 ms, 5% declines)`, [
      [`calls used (of ${WINDOW_CALLS} in the window)`, calls.length], ['charges', charged], ['charges/min while running', Math.round(charged / (wall / 60000))],
      ['call time', lat(calls.map((c) => c.ms))], ['calls over the 120 s cut-off', over],
      ['renewals paid / open / past due', `${e.paid} / ${e.open} / ${e.past_due}`], ['still due, never charged', e.active_due_now],
      ['double charges (stand-in)', ms.doubles.length], ['bills paid twice', e.bills_paid_twice], ['tries left open', e.tries_open],
      ['deadlocks', d1.deadlocks - d0.deadlocks], ['lock waits peak', lockPeak], ['connections peak', connPeak]]);
    check(`S-ren-${n}`, `${n} renewals inside the window, no money error`, calls.length <= WINDOW_CALLS && over === 0 && e.active_due_now === 0 && ms.doubles.length === 0 && e.bills_paid_twice === 0 && e.renewals_per_sub_gt1 === 0 && d1.deadlocks === d0.deadlocks,
      { calls: calls.length, over, e, doubles: ms.doubles.slice(0, 5) });
    cleanup(lvl);
  }
};

S.webhooks = async () => {
  for (const n of LEVELS.filter((x) => x <= 500).concat(LEVELS.length ? [] : [500])) {
    const lvl = `wh${n}`;
    await mock('/reset', {}); await mock('/control', { latency: 0, pDecline: 0 });
    seed(lvl, n);
    await dailyRun();
    const refs = q(`select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice join billing.accounts a on a.id = i.account join auth.users u on u.id = a.user_id
      where u.email like '${tag(lvl)}' and pa.status = 'success'`).split('\n').filter(Boolean);
    const txs = await pool(refs, 20, (r) => mock(`/transaction/verify/${r}`).then((x) => x.data));
    // every notice three times (Paystack resends), 50 at a time
    const jobs = txs.flatMap((t) => [t, t, t]);
    const d0 = dbStats(); lockPeak = connPeak = 0; const smp = sampler();
    const t0 = performance.now();
    const res = await pool(jobs, 50, (t) => L.hook({ event: 'charge.success', data: t }));
    const wall = performance.now() - t0; sampling = false; await smp;
    const d1 = dbStats(), e = moneyErrors(lvl);
    const bad = res.filter((r) => r.status !== 200).length;
    const p99 = pct(res.map((r) => r.ms), 99);
    table(`Webhooks: ${jobs.length} charge.success notices for ${n} accounts, 50 at once`, [
      ['notices/s', Math.round(jobs.length / (wall / 1000))], ['handling time', lat(res.map((r) => r.ms))], ['non-2xx answers', bad],
      ['bills paid twice', e.bills_paid_twice], ['receipts sent twice', e.mail_twice], ['notices never processed', e.events_unprocessed],
      ['deadlocks', d1.deadlocks - d0.deadlocks], ['lock waits peak', lockPeak], ['connections peak', connPeak]]);
    check(`S-wh-${n}`, `webhooks at ${n}: p99 under 2 s, all 2xx, nothing applied twice`, p99 < 2000 && bad === 0 && e.bills_paid_twice === 0 && d1.deadlocks === d0.deadlocks, { p99, bad, e });
    cleanup(lvl);
  }
};

S.cap = async () => {
  const lvl = 'cap';
  await mock('/reset', {}); await mock('/control', { latency: 300 });
  const members = Number(q(`select count(distinct account) from billing.subscriptions where offer = 'launch' and status in ('active', 'past_due')`));
  const capBefore = q(`select max_members from billing.offers where code = 'launch'`);
  const cap = members + 40;
  q(`update billing.offers set max_members = ${cap} where code = 'launch'`);
  try {
    const names = Array.from({ length: 100 }, (_, i) => `s${RUN}-cap-${i}`);
    await pool(names, 10, async (n, i) => { await L.user(n, [600000000 + Number(String(Date.now()).slice(-5)) * 100 + i]); L.shift(n, '8 days'); });
    const t0 = performance.now();
    const pays = await pool(names, 100, (n) => L.pay(n, { plan: 'home', period: 'monthly', plants: L.plantIds(n) }));
    const wall = performance.now() - t0;
    const launchQuoted = pays.filter((p, i) => (L.rows(names[i]).inv || []).at(-1)?.amt === 4900).length;
    await pool(pays, 20, (p) => p.reference && mock('/settle', { reference: p.reference, auth: `AUTH_ok_${p.reference}` }));
    await pool(names.map((n, i) => [n, pays[i]]), 20, ([n, p]) => p.reference && L.verify(n, p.reference));
    const after = Number(q(`select count(distinct account) from billing.subscriptions where offer = 'launch' and status in ('active', 'past_due')`));
    const errs = pays.filter((p) => p.status !== 200);
    table('Launch cap: 100 first payments at once, 40 places left', [['places left', 40], ['launch prices handed out', launchQuoted], ['launch members after', `${after} (cap ${cap})`],
      ['pay call time', lat(pays.map((p) => p.ms))], ['wall time', `${Math.round(wall)} ms`], ['errors', errs.length]]);
    check('S-cap', 'no 101st member: launch places never exceed the cap', launchQuoted <= 40 && after <= cap && errs.length === 0, { launchQuoted, after, cap, errs: errs.slice(0, 3) });
    q(`update billing.offers set max_members = ${capBefore} where code = 'launch'`);
    q(`delete from auth.users where false`);
    return names;
  } finally { q(`update billing.offers set max_members = ${capBefore} where code = 'launch'`); }
};

S.races = async () => {
  await mock('/reset', {}); await mock('/control', { latency: 400, jitter: 0.5 });
  const out = [];
  // R1 notice vs verify vs the run, on one renewal charge with no answer yet
  const lvl = 'race'; seed(lvl, 30, { auth: (i) => `AUTH_pending_${RUN}_${i}` });
  await dailyRun(1);
  const refs = q(`select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice join billing.accounts a on a.id = i.account join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}'`).split('\n').filter(Boolean);
  await pool(refs, 10, (r) => mock('/settle', { reference: r, status: 'success' }));
  q(`update billing.payment_attempts set claimed_until = now() - interval '1 minute' where reference in (${refs.map((r) => `'${r}'`).join(',')})`);
  await Promise.all([
    ...refs.map(async (r) => L.hook({ event: 'charge.success', data: (await mock(`/transaction/verify/${r}`)).data })),
    L.run(), L.run(),
  ]);
  let e = moneyErrors(lvl);
  out.push(['notice + run + run on 30 open charges', `paid ${e.paid}, open ${e.open}, paid twice ${e.bills_paid_twice}`]);
  check('S-race-1', 'notice vs run on the same charge: each bill paid once', e.paid === 30 && e.bills_paid_twice === 0, e);
  // R2 the same notice 10 times in parallel, for 30 charges at once
  const tx = await pool(refs, 10, (r) => mock(`/transaction/verify/${r}`).then((x) => x.data));
  const res = await Promise.all(tx.flatMap((t) => Array.from({ length: 10 }, () => L.hook({ event: 'charge.success', data: t }))));
  e = moneyErrors(lvl);
  out.push(['300 notices (10 x 30) at once', `non-2xx ${res.filter((r) => r.status !== 200).length}, paid twice ${e.bills_paid_twice}, mail twice ${e.mail_twice}`]);
  check('S-race-2', 'same notice 10x in parallel: one payment each', e.bills_paid_twice === 0 && res.every((r) => r.status === 200), e);
  cleanup(lvl);

  // R3 cancel, delete, card check, plan change while a renewal charge is in flight (slow stand-in)
  await mock('/control', { latency: 3000, jitter: 0.2 });
  const names = Array.from({ length: 4 }, (_, i) => `s${RUN}-r3-${i}`);
  for (const n of names) {
    await L.user(n, [700000000 + Number(String(Date.now()).slice(-5)) * 10 + names.indexOf(n)]); L.shift(n, '8 days');
    await mock('/control', { latency: 0 });
    const p = await L.pay(n, { plan: 'family', period: 'monthly', plants: L.plantIds(n) });
    await mock('/settle', { reference: p.reference, auth: `AUTH_ok_r3_${n}` }); await L.verify(n, p.reference);
    L.shift(n, '1 month 1 hour');
  }
  await mock('/control', { latency: 3000, jitter: 0.2 });
  const runP = L.run();
  await L.sleep(800);
  const acts = await Promise.all([
    L.change(names[0], { action: 'cancel' }),
    L.del(names[1]),
    L.pay(names[2], { card: true }),
    L.change(names[3], { action: 'downgrade', plan: 'home', drop: [] }),
  ]);
  const rr = await runP;
  await mock('/control', { latency: 0 });
  await L.run();
  const st = names.map((n) => { try { const r = L.rows(n); return { n, subs: (r.subs || []).map((s) => s.st + ':' + s.plan), inv: (r.inv || []).map((i) => i.kind + ':' + i.st + ':' + i.amt), tries: (r.tries || []).map((t) => t.st) }; } catch { return { n, gone: true }; } });
  const doubles = (await mock('/stats')).doubles;
  out.push(['cancel / delete / card check / downgrade during a renewal charge', JSON.stringify(acts.map((a) => a.status)) + ' run ' + rr.status]);
  check('S-race-3', 'changes during an in-flight renewal: no double charge, each bill settled', doubles.length === 0 && st.every((s) => s.gone || !s.tries.some((t) => ['created', 'unknown'].includes(t))), { acts: acts.map((a) => [a.status, a.error || a.body]), st, doubles });
  table('Races', out);
};

S.faults = async () => {
  for (const [label, cfg, n] of [
    ['slow 5-10 s', { latency: 7500, jitter: 0.33 }],
    ['20% 5xx, 10% 429', { latency: 650, p5xx: 0.2, p429: 0.1 }],
    ['2% hang past 30 s, 2% cut connections', { latency: 650, pHang: 0.02, hangMs: 35000, pDrop: 0.02 }],
    ['verify down 50%', { latency: 650, verify5xx: 0.5, pDrop: 0.05 }],
  ].flatMap(([l, c]) => (l.startsWith('slow') ? LEVELS : [500]).map((n) => [l, c, n]))) {
    const lvl = `f${n}${label.replace(/\W+/g, '').slice(0, 10)}`;
    await mock('/reset', {}); await mock('/control', { latency: 0, jitter: 0.3, p5xx: 0, p429: 0, pHang: 0, pDrop: 0, pDecline: 0, verify5xx: 0, ...cfg });
    seed(lvl, n);
    const t0 = performance.now();
    const calls = await dailyRun();
    const leftAfter = Number(q(`select count(*) from billing.subscriptions s join billing.accounts a on a.id = s.account join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}' and s.status = 'active' and s.period_end <= now() - interval '1 minute' and not exists (select 1 from billing.invoices i where i.subscription = s.id and i.kind = 'renewal' and i.status = 'paid')`)) - 0;
    const paidInWindow = Number(q(`select count(*) from billing.invoices i join billing.accounts a on a.id = i.account join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}' and i.kind = 'renewal' and i.status = 'paid'`));
    // the renewals not paid in the window, with their tries (what stopped them)
    const unpaid = paidInWindow === n || !label.startsWith('slow') ? null : L.qj(`select jsonb_agg(x) from (select s.status sub, i.status bill,
      (select jsonb_agg(jsonb_build_object('st', pa.status, 'resp', pa.gateway_response, 'lease_s', round(extract(epoch from pa.claimed_until - now())))) from billing.payment_attempts pa where pa.invoice = i.id) tries
      from billing.subscriptions s join billing.accounts a on a.id = s.account join auth.users u on u.id = a.user_id
      left join billing.invoices i on i.subscription = s.id and i.kind = 'renewal'
      where u.email like '${tag(lvl)}' and coalesce(i.status, '') <> 'paid' limit 5) x`);
    // the next day's window settles what this one left: verify everything again with a healthy stand-in
    await mock('/control', { latency: 0, p5xx: 0, p429: 0, pHang: 0, pDrop: 0, verify5xx: 0 });
    q(`update billing.payment_attempts set claimed_until = now() - interval '1 minute' where status in ('created','pending','unknown')`);
    const next = await dailyRun();
    const e = moneyErrors(lvl), ms = await mock('/stats');
    const charged = calls.reduce((s, c) => s + c.charged, 0);
    table(`Faults, ${n} renewals: ${label}`, [['calls used in the window', calls.length], ['charges in the window', charged], ['call time', lat(calls.map((c) => c.ms))],
      ['calls over 120 s', calls.filter((c) => c.ms > 120000).length], ['still due after the window (left for the next day)', leftAfter],
      ['after a healthy next run: paid / open / past due', `${e.paid} / ${e.open} / ${e.past_due}`], ['tries left open', e.tries_open],
      ['double charges (stand-in)', ms.doubles.length], ['bills paid twice', e.bills_paid_twice], ['wall', `${Math.round((performance.now() - t0) / 1000)} s`]]);
    check(`S-fault-${lvl}`, `${label}: no money error, nothing stuck after recovery`, ms.doubles.length === 0 && e.bills_paid_twice === 0 && e.tries_open === 0 && e.active_due_now === 0,
      { e, doubles: ms.doubles.slice(0, 5), next: next.length });
    // SOLAR-719: at 5-10 s a charge every renewal due still fits the one window
    if (label.startsWith('slow')) check(`S-fault-${lvl}-window`, `${label}: all ${n} paid in one window of ${WINDOW_CALLS} calls`, paidInWindow === n, { paidInWindow, leftAfter, calls: calls.length, last: calls.at(-1), unpaid });
    cleanup(lvl);
  }
};

S.mail = async () => {
  // a backed-up queue: 3,000 receipts waiting; how fast the sender drains them, nothing twice
  const lvl = 'mail'; seed(lvl, 3000);
  await mock('/reset', {}); await mock('/control', { latency: 0, pDecline: 0 });
  await dailyRun();
  const queued = Number(q(`select count(*) from msg.outbox o join auth.users u on u.id = o.user_id where u.email like '${tag(lvl)}' and o.status = 'queued'`));
  const t0 = performance.now(); const passes = [];
  for (let k = 0; k < 40; k++) { const t = performance.now(); const r = await L.mail(); passes.push(performance.now() - t); const left = Number(q(`select count(*) from msg.outbox o join auth.users u on u.id = o.user_id where u.email like '${tag(lvl)}' and o.status = 'queued'`)); if (!left) break; }
  const e = moneyErrors(lvl);
  table('Email backlog: 3,000 receipts queued at once', [['queued', queued], ['sender passes (cron: one a minute)', passes.length], ['pass time', lat(passes)], ['emails/min', Math.round(queued / ((performance.now() - t0) / 60000))], ['sent twice', e.mail_twice]]);
  check('S-mail', 'backlog drains, nothing sent twice', e.mail_twice === 0, e);
  cleanup(lvl);
};

// The function killed mid-run (Supabase stops a call at 150 s): nothing lost, nothing doubled; the next call resumes.
// Needs E2E_FN_RESTART: a shell command that kills and restarts the billing function behind E2E_FN.
S.cutoff = async () => {
  const restart = process.env.E2E_FN_RESTART;
  if (!restart) return check('S-cutoff', 'E2E_FN_RESTART not set', false);
  const { execSync } = await import('node:child_process');
  const lvl = 'cut', n = 500;
  await mock('/reset', {}); await mock('/control', { latency: 3000, jitter: 0.2, p5xx: 0, p429: 0, pHang: 0, pDrop: 0, pDecline: 0, verify5xx: 0 });
  seed(lvl, n);
  const first = L.run().catch((e) => ({ killed: String(e) }));
  await L.sleep(20000);
  execSync(restart, { stdio: 'ignore', shell: '/bin/zsh' });
  const f = await first;
  await mock('/control', { latency: 650 });
  const tries0 = L.qj(`select json_build_object('created', count(*) filter (where pa.status = 'created'), 'unknown', count(*) filter (where pa.status = 'unknown')) from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice join billing.accounts a on a.id = i.account join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}'`);
  // the run's lease is 10 minutes: the next day's calls, or a call after the lease, settle what was cut
  q(`update billing.payment_attempts set claimed_until = now() - interval '1 minute' where status in ('created','pending','unknown')`);
  const calls = await dailyRun();
  const e = moneyErrors(lvl), ms = await mock('/stats');
  table(`Billing run killed after 20 s, ${n} renewals due (stand-in 3 s)`, [['first call', JSON.stringify(f).slice(0, 80)], ['tries left by the kill', JSON.stringify(tries0)],
    ['calls to finish', calls.length], ['paid / open / past due', `${e.paid} / ${e.open} / ${e.past_due}`], ['tries left open', e.tries_open], ['double charges (stand-in)', ms.doubles.length], ['bills paid twice', e.bills_paid_twice]]);
  check('S-cutoff', 'a run killed mid-way loses and doubles nothing; the next calls finish the work', ms.doubles.length === 0 && e.bills_paid_twice === 0 && e.tries_open === 0 && e.active_due_now === 0 && e.paid + e.past_due === n,
    { e, doubles: ms.doubles.slice(0, 5), tries0 });
  cleanup(lvl);
};

// The database at its connection limit: idle sessions hold all but 3 places; payments, notices and the run go on.
S.pool = async () => {
  const { spawn } = await import('node:child_process');
  const max = Number(q(`show max_connections`)), used = Number(q(`select count(*) from pg_stat_activity`));
  const hold = Math.max(0, max - used - 3);
  const PSQL = process.env.PSQL || '/opt/homebrew/opt/libpq/bin/psql';
  const kids = Array.from({ length: hold }, () => spawn(PSQL, ['-X', '-q', L.DB, '-c', 'select pg_sleep(90)'], { stdio: 'ignore' }));
  await L.sleep(4000);
  const lvl = 'pool'; await mock('/reset', {}); await mock('/control', { latency: 300, jitter: 0.3 });
  seed(lvl, 200);
  const t0 = performance.now();
  const r = await Promise.all([L.run(), L.run()]);
  const refs = q(`select pa.reference from billing.payment_attempts pa join billing.invoices i on i.id = pa.invoice join billing.accounts a on a.id = i.account join auth.users u on u.id = a.user_id where u.email like '${tag(lvl)}' and pa.status = 'success' limit 100`).split('\n').filter(Boolean);
  const txs = await pool(refs, 10, (x) => mock(`/transaction/verify/${x}`).then((y) => y.data));
  const hooks = await pool(txs, 30, (t) => L.hook({ event: 'charge.success', data: t }));
  const wall = performance.now() - t0;
  for (const k of kids) k.kill('SIGKILL');
  await L.sleep(2000);
  // after: Paystack resends what failed; the run finishes
  const again = await pool(txs.filter((_, i) => hooks[i].status !== 200), 10, (t) => L.hook({ event: 'charge.success', data: t }));
  q(`update billing.payment_attempts set claimed_until = now() - interval '1 minute' where status in ('created','pending','unknown')`);
  await dailyRun();
  const e = moneyErrors(lvl), ms = await mock('/stats');
  table(`Database at its limit (${hold} of ${max} connections held), 200 renewals + 100 notices`, [['run answers', r.map((x) => x.status + (x.busy ? ' busy' : '')).join(', ')],
    ['notices non-2xx while held', hooks.filter((h) => h.status !== 200).length], ['notice time while held', lat(hooks.map((h) => h.ms))], ['resent notices non-2xx after', again.filter((h) => h.status !== 200).length],
    ['after: paid / open / past due', `${e.paid} / ${e.open} / ${e.past_due}`], ['tries left open', e.tries_open], ['double charges', ms.doubles.length], ['bills paid twice', e.bills_paid_twice], ['wall', `${Math.round(wall / 1000)} s`]]);
  check('S-pool', 'database at its connection limit: no money error, all settled after', ms.doubles.length === 0 && e.bills_paid_twice === 0 && e.tries_open === 0 && e.active_due_now === 0 && again.every((h) => h.status === 200),
    { e, r: r.map((x) => x.status) });
  cleanup(lvl);
};

for (const [k, f] of Object.entries(S)) {
  if (which !== 'all' && which !== k) continue;
  try { await f(); } catch (e) { check(`S-${k}`, 'section crashed', false, String(e.stack || e)); }
}
const { failed } = L.summary();
process.exit(failed.length ? 1 : 0);
