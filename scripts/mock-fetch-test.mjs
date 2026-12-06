#!/usr/bin/env node
// Fake SunSynk answered in the function, with no network call (SOLAR-637):
// supabase/functions/_shared/mock-fetch.mts. Run by `npm test`; exit 1 on a failure.
import assert from 'node:assert/strict';
import { mockFetch } from '../supabase/functions/_shared/mock-fetch.mts';
import { handle } from '../supabase/functions/_shared/mock-sunsynk.mjs';

globalThis.fetch = () => { throw new Error('network call made'); };
const BASE = 'https://x.supabase.co/functions/v1/mock-sunsynk';
const MOCK_PLANT_OFFSET = 900_000_000;   // _shared/gate.ts
const json = async (p) => { const r = await p; return { status: r.status, body: await r.json() }; };
const post = (body) => mockFetch(BASE, MOCK_PLANT_OFFSET, `${BASE}/oauth/token`, { method: 'POST', body: JSON.stringify(body) });
const get = (path, tok) => mockFetch(BASE, MOCK_PLANT_OFFSET, `${BASE}${path}`, { headers: { Authorization: `Bearer ${tok}` } });

// sign-in and token renewal
let r = await json(post({ username: 'export@mock', password: 'x', grant_type: 'password' }));
assert.equal(r.body.data.access_token, 'at:export@mock');
r = await json(post({ refresh_token: 'rt:export@mock', grant_type: 'refresh_token' }));
assert.equal(r.body.data.access_token, 'at:export@mock');
r = await json(post({ username: 'nobody@mock', password: 'x', grant_type: 'password' }));
assert.equal(r.body.data, null, 'unknown login refused');

// refused@mock (SOLAR-733): signs in, its token runs out after a minute, and the renewal is refused
r = await json(post({ username: 'refused@mock', password: 'x', grant_type: 'password' }));
assert.equal(r.body.data?.access_token, 'at:refused@mock', 'refused@mock signs in');
assert.equal(r.body.data.expires_in, 60);
r = await json(post({ refresh_token: 'rt:refused@mock', grant_type: 'refresh_token' }));
assert.equal(r.body.data, null, 'its renewal is refused');
const own = (await json(get('/plants', 'at:refused@mock'))).body.data.infos.map((p) => p.id);
assert.deepEqual(own, [6025 + MOCK_PLANT_OFFSET], 'a plant no other login holds');

// a paged list keeps its query (export@mock: page size 1, two plants), ids moved up
const p1 = (await json(get('/plants?page=1&limit=10', 'at:export@mock'))).body.data;
const p2 = (await json(get('/plants?page=2&limit=10', 'at:export@mock'))).body.data;
const ids = [...p1.infos, ...p2.infos].map((p) => p.id);
assert.deepEqual(ids, [3001 + MOCK_PLANT_OFFSET, 6002 + MOCK_PLANT_OFFSET]);
r = await json(get(`/plant/${ids[0]}`, 'at:export@mock'));
assert.equal(r.status, 200);
assert.equal(r.body.data.id, ids[0]);

// a bad token is a 401, as from the function
assert.equal((await get('/plants', 'at:nobody@mock')).status, 401);

// a dropped read does not answer
const ac = new AbortController(); ac.abort();
await assert.rejects(mockFetch(BASE, MOCK_PLANT_OFFSET, `${BASE}/plants`, { signal: ac.signal }));
// SOLAR-697: quiet@mock's logger and down@mock's SunSynk fail from minute 15 to 59 of each hour
const at = (mm) => new Date(Date.UTC(2026, 11, 1, 10, mm, 30));
const call = (path, user, mm) => handle({ method: 'GET', path, query: new URLSearchParams(), auth: `Bearer at:${user}`, idOffset: MOCK_PLANT_OFFSET, now: at(mm) });
const timeOf = (res) => res.json.data?.pvIV?.[0]?.time ?? null;
assert.ok(timeOf(call('/inverter/Q6026A/realtime/input', 'quiet@mock', 5)), 'quiet@mock uploads before minute 15');
r = call('/inverter/Q6026A/realtime/input', 'quiet@mock', 20);
assert.deepEqual([r.status, timeOf(r)], [200, null], 'then SunSynk answers with no upload time');
assert.equal(call('/plants', 'quiet@mock', 20).status, 200, 'the login still works');
assert.equal(call('/inverter/D6027A/realtime/input', 'down@mock', 5).status, 200, 'down@mock reads before minute 15');
assert.equal(call('/inverter/D6027A/realtime/input', 'down@mock', 20).status, 502, 'then every call is a 502');
assert.equal(call('/inverter/F6005A/realtime/input', 'flat@mock', 20).status, 200, 'other logins are not touched');
// SOLAR-772: away@mock's logger is silent from minute 15 of an even hour to minute 25 of the next
// (Johannesburg = UTC + 2: 10:mm UTC is 12:mm there, an even hour)
const atH = (h, mm) => new Date(Date.UTC(2026, 11, 1, h, mm, 30));
const away = (h, mm) => {
  const res = handle({ method: 'GET', path: '/inverter/A6028A/realtime/input', query: new URLSearchParams(), auth: 'Bearer at:away@mock', idOffset: MOCK_PLANT_OFFSET, now: atH(h, mm) });
  assert.equal(res.status, 200, 'SunSynk still answers');
  return timeOf(res);
};
assert.ok(away(10, 14), 'away@mock uploads before minute 15 of an even hour');
assert.equal(away(10, 15), null, 'then stops');
assert.equal(away(11, 24), null, 'and stays silent to minute 24 of the next hour (70 min)');
assert.ok(away(11, 25), 'then uploads again');
assert.ok(away(11, 59), 'and through the odd hour');
assert.ok(away(21, 59), 'past midnight: uploads at 23:59 there');
assert.equal(away(22, 15), null, 'and stops again at 00:15, an even hour');
console.log('mock-fetch: ok');
