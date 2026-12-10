// Request shape of the IndexNow ping (SOLAR-860). No network: the send function is a stub.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { HOST, KEY, ENDPOINT, indexNowBody, pingIndexNow } from './indexnow.mjs';

const SITEMAP = new URL('../public/sitemap.xml', import.meta.url).pathname;
assert.match(KEY, /^[0-9a-f]{32}$/);
assert.equal(fs.readFileSync(new URL(`../public/${KEY}.txt`, import.meta.url), 'utf8'), KEY, 'key file holds the key, nothing else');

const body = indexNowBody(fs.readFileSync(SITEMAP, 'utf8'));
assert.equal(body.host, HOST);
assert.equal(body.keyLocation, `https://${HOST}/${KEY}.txt`);
assert.ok(body.urlList.length >= 10);
assert.ok(body.urlList.every((u) => u.startsWith(`https://${HOST}/`)), 'every url is on the host');

let seen;
const ok = await pingIndexNow(SITEMAP, async (url, init) => { seen = { url, init }; return { status: 202 }; });
assert.equal(seen.url, ENDPOINT);
assert.equal(seen.init.method, 'POST');
assert.ok(seen.init.signal instanceof AbortSignal, 'the request has a deadline');
assert.deepEqual(JSON.parse(seen.init.body), body);
assert.match(ok, /^IndexNow: sent 202, \d+ urls$/);
assert.match(await pingIndexNow(SITEMAP, async () => ({ status: 422 })), /REFUSED 422/);
assert.match(await pingIndexNow(SITEMAP, async () => { throw new Error('offline'); }), /not sent \(offline\)/);
assert.equal(await pingIndexNow(SITEMAP, async () => { throw null; }), 'IndexNow: not sent (null)');
assert.equal(await pingIndexNow(SITEMAP, async () => { throw new Error('a\nb'); }), 'IndexNow: not sent (a b)');
console.log('indexnow-test: ok');
