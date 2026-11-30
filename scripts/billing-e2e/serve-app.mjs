// Serves public/ on :3023 against the e2e stack (config.js's local URL swapped for E2E_API), for screen checks.
// Sign-in: /e2e-signin?email=<e2e email> stores a password session in the page and opens Billing.
//   node scripts/billing-e2e/serve-app.mjs
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
const ROOT = new URL('../../public/', import.meta.url).pathname;
const API = process.env.E2E_API || 'http://127.0.0.1:51421';
const TYPES = { '.js': 'text/javascript', '.css': 'text/css', '.html': 'text/html', '.svg': 'image/svg+xml', '.png': 'image/png', '.json': 'application/json', '.webmanifest': 'application/manifest+json', '.woff2': 'font/woff2' };
http.createServer(async (req, res) => {
  const u = new URL(req.url, 'http://x');
  if (u.pathname === '/e2e-signin') {
    const r = await fetch(`${API}/auth/v1/token?grant_type=password`, { method: 'POST', headers: { apikey: 'sb_publishable_ACJWlzQHlZjBrEguHvfOxg_3BJgxAaH', 'content-type': 'application/json' },
      body: JSON.stringify({ email: u.searchParams.get('email'), password: 'e2e-pass-123456' }) });
    const s = await r.json();
    const next = u.searchParams.get('next') || '/?tab=account&section=plan';
    res.writeHead(200, { 'content-type': 'text/html' });
    return res.end(`<script>localStorage.clear();localStorage.setItem('sb-127-auth-token', ${JSON.stringify(JSON.stringify(s))});location.replace(${JSON.stringify(next)});</script>`);
  }
  let p = path.join(ROOT, decodeURIComponent(u.pathname));
  if (!p.startsWith(ROOT)) { res.writeHead(403); return res.end(); }
  if (fs.existsSync(p) && fs.statSync(p).isDirectory()) p = path.join(p, 'index.html');
  if (!fs.existsSync(p)) p = path.join(ROOT, 'index.html');
  let body = fs.readFileSync(p);
  if (p.endsWith('/config.js')) body = Buffer.from(body.toString().replace("'http://127.0.0.1:55321'", JSON.stringify(API)));
  res.writeHead(200, { 'content-type': TYPES[path.extname(p)] || 'application/octet-stream', 'cache-control': 'no-store' });
  res.end(body);
}).listen(3023, '127.0.0.1', () => console.log('app on http://localhost:3023'));
