// SOLAR-861: where a signup came from. Runs public/config.js in a fake app page with PostHog
// switched on (its loader in place, as live), then checks claim, other users, stale tabs and drops.
import vm from 'node:vm';
import fs from 'node:fs';
const code = fs.readFileSync(new URL('../public/config.js', import.meta.url), 'utf8');
const store = () => { const m = {}; return { getItem: (k) => (k in m ? m[k] : null), setItem: (k, v) => { m[k] = String(v); }, removeItem: (k) => { delete m[k]; } }; };
const ls = store();
const run = (search) => {
  const w = {
    localStorage: ls, sessionStorage: store(), URL, URLSearchParams, JSON, crypto, setTimeout,
    location: { search, hostname: 'app.princesolarhub.co.za', href: 'https://app.princesolarhub.co.za/' + search, pathname: '/' },
    document: { getElementById: () => ({}), referrer: '', currentScript: { dataset: { posthog: 'build/posthog.js' } }, readyState: 'complete',
      createElement: () => ({}), head: { appendChild: () => { w.scripts++; } } },
    history: { replaceState() {} }, addEventListener() {}, scripts: 0,
  };
  w.window = w;
  vm.runInNewContext(code, w);
  return w;
};
let failed = 0;
const ok = (c, m) => { console.log((c ? 'ok   ' : 'FAIL ') + m); if (!c) failed++; };
const saved = () => JSON.parse(ls.getItem('synsynk.source'));
const w = run('?utm_source=magazine&utm_campaign=a%40b.com&aid=bd8ff33b-4dac-493d-ad7b-b467b1d37109');
await new Promise((r) => setTimeout(r, 10));   // PostHog's loader is set up, as on a live page
ok(w.scripts === 1, 'PostHog script added once');
ok(!saved().utm_campaign, 'a tag with an email is not kept');
w.identifyUser('A');
ok(w.scripts === 1 && !saved().aid, 'identify takes aid out, adds no script');
ok(w.signupSource('A').utm_source === 'magazine', 'A claims at sign-up');
ok(w.signupSource('B').utm_source === undefined, 'B gets nothing at sign-up');
ls.setItem('synsynk.auth', JSON.stringify({ user: { id: 'B' } }));
ok(w.signupSource().utm_source === undefined, "B's payment gets nothing");
w.dropSignupSource();
ok(saved(), "B's payment doesn't drop A's");
ls.setItem('synsynk.auth', JSON.stringify({ user: { id: 'A' } }));
ok(w.signupSource().utm_source === 'magazine', "A's payment gets it");
w.dropSignupSource(true);
ok(saved(), 'a claimed source stays on a plain sign-in');
w.dropSignupSource();
ok(!saved(), "A's payment drops it");
ls.removeItem('synsynk.auth');
const t1 = run('?utm_source=poster&aid=11111111-2222-3333-4444-555555555555');
ok(saved().utm_source === 'poster', 'a signed-out arrival is kept');
run('').signupSource('C'); t1.identifyUser('C');
ok(saved().user === 'C', 'an older tab does not undo a claim');
if (failed) process.exit(1);
console.log('signup source: all passed');
