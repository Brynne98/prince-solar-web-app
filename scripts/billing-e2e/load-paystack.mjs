// A Paystack stand-in for the billing e2e and stress runs (SOLAR-683). Answers charge_authorization,
// verify, initialize and refund the way test mode did on 2026-11-30 (shapes checked against real
// test-mode answers by `stress.mjs --compare`). Settings change at run time: POST /control {..}.
//   node scripts/billing-e2e/load-paystack.mjs [--port 4700]
// Settings: latency (ms, mean), jitter (0-1), p5xx, p429, pHang (answer after hangMs, charge taken),
// pDrop (charge taken, connection cut), pDecline (soft decline), verify5xx; refunds: refundDrop (taken,
// connection cut), refundMs (answer late), list5xx (the list of refunds). GET /refund?transaction=<id> lists a
// payment's refunds; POST /hand-refund {reference, amount} makes one by hand, POST /refund-status sets one's status.
// Card behaviour by authorization code: AUTH_ok* pays, AUTH_soft* declines "Insufficient Funds",
// AUTH_hard* is refused 400 "Authorization code is invalid", AUTH_later* pays once then declines,
// AUTH_pending* stays "pending" until POST /settle {reference, status}.
// Card pages: POST /transaction/initialize answers https://mock.paystack/<ref>; POST /settle marks it paid.
// GET /stats: counters, and every reference charged more than once (a double charge).
import http from 'node:http';

const arg = (k, d) => { const i = process.argv.indexOf('--' + k); return i > 0 ? Number(process.argv[i + 1]) : d; };
const PORT = arg('port', 4700);
const cfg = { latency: 0, jitter: 0.3, p5xx: 0, p429: 0, pHang: 0, hangMs: 35000, pDrop: 0, pDecline: 0, verify5xx: 0, refundDrop: 0, refundMs: 0, list5xx: 0 };
let seed = 1;
const rnd = () => { seed = (seed + 0x6d2b79f5) >>> 0; let t = seed; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const tx = new Map();               // reference -> transaction
const charges = new Map();          // reference -> times money was taken
const authUses = new Map();         // authorization -> successful charges
const refunds = new Map();          // transaction reference -> refund
let id = 7000000;
const stats = { calls: 0, charges: 0, paid: 0, declined: 0, refused: 0, duplicates: 0, verifies: 0, notFound: 0, refunds: 0,
  e5xx: 0, e429: 0, hang: 0, drop: 0, inits: 0, inFlight: 0, maxInFlight: 0 };
const send = (res, code, body) => { if (res.writableEnded) return; res.writeHead(code, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(body)); };
const now = () => new Date().toISOString();
const card = (code) => ({ authorization_code: code, bin: '408408', last4: '4081', exp_month: '12', exp_year: '2030', channel: 'card',
  card_type: 'visa ', bank: 'TEST BANK', country_code: 'ZA', brand: 'visa', reusable: true, signature: 'SIG_' + code, account_name: null });
const take = (ref) => charges.set(ref, (charges.get(ref) || 0) + 1);

http.createServer(async (req, res) => {
  let raw = '';
  for await (const ch of req) raw += ch;
  const body = raw ? JSON.parse(raw) : {};
  const url = new URL(req.url, 'http://x');
  if (url.pathname === '/control') { Object.assign(cfg, body); if (body.seed) seed = body.seed; return send(res, 200, cfg); }
  if (url.pathname === '/reset') { tx.clear(); charges.clear(); authUses.clear(); refunds.clear(); for (const k in stats) stats[k] = 0; return send(res, 200, {}); }
  if (url.pathname === '/stats') {
    const doubles = [...charges].filter(([, n]) => n > 1).map(([r, n]) => ({ reference: r, n }));
    return send(res, 200, { ...stats, cfg, doubles, transactions: tx.size });
  }
  if (url.pathname === '/settle') {   // a card page paid (or a pending charge answered)
    const t = tx.get(body.reference);
    if (!t) return send(res, 404, { status: false });
    t.status = body.status || 'success'; t.gateway_response = t.status === 'success' ? 'Approved' : 'Declined';
    t.paid_at = now(); if (t.status === 'success') { take(t.reference); const code = body.auth || 'AUTH_ok_page_' + t.reference.slice(-8); t.authorization = card(code); authUses.set(code, (authUses.get(code) || 0) + 1); }
    return send(res, 200, { status: true, data: t });
  }
  if (url.pathname === '/hand-refund') {
    const t = tx.get(body.reference), r = { id: ++id, transaction: { id: t.id, reference: body.reference }, amount: body.amount, status: body.status || 'processed' };
    refunds.set(body.reference, [...(refunds.get(body.reference) || []), r]);
    return send(res, 200, r);
  }
  if (url.pathname === '/refund-status') { const r = refunds.get(body.reference).at(-1); r.status = body.status; return send(res, 200, r); }
  if (url.pathname === '/refunds') return send(res, 200, refunds.get(url.searchParams.get('reference')) || []);
  stats.calls++; stats.inFlight++; stats.maxInFlight = Math.max(stats.maxInFlight, stats.inFlight);
  try {
    if (cfg.latency) await sleep(cfg.latency * (1 - cfg.jitter + 2 * cfg.jitter * rnd()));
    const x = rnd();
    if (x < cfg.p429) { stats.e429++; res.setHeader('Retry-After', '1'); return send(res, 429, { status: false, message: 'Too many requests' }); }
    if (x < cfg.p429 + cfg.p5xx) { stats.e5xx++; return send(res, 503, { status: false, message: 'Service unavailable' }); }
    if (req.method === 'POST' && url.pathname === '/transaction/charge_authorization') {
      stats.charges++;
      if (tx.has(body.reference)) { stats.duplicates++; return send(res, 400, { status: false, message: 'Duplicate Transaction Reference' }); }
      const code = String(body.authorization_code || '');
      if (code.startsWith('AUTH_hard')) { stats.refused++; return send(res, 400, { status: false, message: 'Authorization code is invalid' }); }
      const used = authUses.get(code) || 0;
      const decline = code.startsWith('AUTH_soft') || (code.startsWith('AUTH_later') && used > 0) || rnd() < cfg.pDecline;
      const t = { id: ++id, reference: body.reference, amount: body.amount, currency: body.currency, domain: 'test', channel: 'card',
        status: code.startsWith('AUTH_pending') ? 'pending' : decline ? 'failed' : 'success',
        gateway_response: code.startsWith('AUTH_pending') ? 'Pending' : decline ? 'Insufficient Funds' : 'Approved',
        paid_at: decline ? null : now(), created_at: now(), customer: { email: body.email }, authorization: card(code) };
      tx.set(body.reference, t);
      if (t.status === 'success') { take(t.reference); authUses.set(code, used + 1); stats.paid++; } else if (decline) stats.declined++;
      const y = rnd();
      if (y < cfg.pHang) { stats.hang++; await sleep(cfg.hangMs); }
      else if (y < cfg.pHang + cfg.pDrop) { stats.drop++; return req.socket.destroy(); }
      return send(res, 200, { status: true, message: 'Charge attempted', data: t });
    }
    if (req.method === 'POST' && url.pathname === '/transaction/initialize') {
      stats.inits++;
      if (tx.has(body.reference)) return send(res, 400, { status: false, message: 'Duplicate Transaction Reference' });
      tx.set(body.reference, { id: ++id, reference: body.reference, amount: body.amount, currency: body.currency, status: 'abandoned',
        gateway_response: 'The transaction was not completed', created_at: now(), customer: { email: body.email } });
      return send(res, 200, { status: true, data: { authorization_url: `https://mock.paystack/${body.reference}`, access_code: 'x', reference: body.reference } });
    }
    if (req.method === 'GET' && url.pathname.startsWith('/transaction/verify/')) {
      stats.verifies++;
      if (rnd() < cfg.verify5xx) { stats.e5xx++; return send(res, 503, { status: false, message: 'Service unavailable' }); }
      const t = tx.get(decodeURIComponent(url.pathname.split('/').pop()));
      if (!t) { stats.notFound++; return send(res, 400, { status: false, message: 'Transaction reference not found.', code: 'transaction_not_found' }); }
      return send(res, 200, { status: true, message: 'Verification successful', data: t });
    }
    if (req.method === 'POST' && url.pathname === '/refund') {
      stats.refundPosts = (stats.refundPosts || 0) + 1;
      const t = tx.get(body.transaction);
      if (!t) return send(res, 400, { status: false, message: 'Transaction reference not found.' });
      const held = refunds.get(body.transaction) || [], amount = body.amount ?? t.amount;
      // real Paystack refuses the second refund; refundTwice stands in for it taking both
      if (!cfg.refundTwice && held.filter((x) => x.status !== 'failed').reduce((a, x) => a + x.amount, amount) > t.amount)
        return send(res, 400, { status: false, message: 'A refund already exist for this transaction' });
      const r = { id: ++id, transaction: { id: t.id, reference: body.transaction }, amount, status: 'pending' };
      refunds.set(body.transaction, [...held, r]); stats.refunds++;
      if (cfg.refundMs) await sleep(cfg.refundMs);
      if (cfg.refundDrop) return req.socket.destroy();
      return send(res, 200, { status: true, message: 'Refund has been queued for processing', data: r });
    }
    if (req.method === 'GET' && url.pathname === '/refund') {
      if (cfg.list5xx) return send(res, 503, { status: false, message: 'Service unavailable' });
      const tid = url.searchParams.get('transaction');
      return send(res, 200, { status: true, data: [...refunds.values()].flat().filter((x) => String(x.transaction.id) === tid)
        .map((x) => ({ ...x, transaction: x.transaction.id })) });
    }
    send(res, 404, { status: false, message: 'not here' });
  } finally { stats.inFlight--; }
}).listen(PORT, '0.0.0.0', () => console.log(`load-paystack on :${PORT}`));
