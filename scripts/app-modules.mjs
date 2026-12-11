// The app's modules (public/*.jsx) for the node tests, loaded through Vite as the browser gets
// them, with React, react-dom and supabase-js stubbed (scripts/app-stubs/) and a browser made of
// stubs. config.js runs first, as on the page.
//   const app = await loadApp();               every module's exports in one object
//   const app = await loadApp({ fresh: true }); new module state (a new loader)
//   globalThis.sbStub = { rpc, auth: {...} }  what sb answers; globalThis.reactStub = { useState, ... }
import fs from 'node:fs';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';
import { createServer } from 'vite';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
export const stub = () => new Proxy(function () {}, { get: (t, k) => (k === Symbol.toPrimitive ? () => '' : k === 'then' ? undefined : stub()), apply: () => stub(), construct: () => stub() });

// A page's globals, stubs unless set. Replaces what was set before.
export function browser(extra = {}) {
  const g = { React: stub(), document: stub(), localStorage: stub(), sessionStorage: stub(), navigator: stub(), posthog: stub(),
    fetch: () => new Promise(() => {}), addEventListener() {}, removeEventListener() {}, dispatchEvent() {},
    location: { search: '', hash: '', pathname: '/', origin: 'http://localhost', hostname: 'localhost', href: 'http://localhost/' },
    history: { replaceState() {}, pushState() {}, state: null },
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }), ...extra };
  for (const [k, v] of Object.entries(g)) Object.defineProperty(globalThis, k, { value: v, writable: true, configurable: true });
  globalThis.window = globalThis;
  vm.runInThisContext(fs.readFileSync(ROOT + 'public/config.js', 'utf8'), { filename: 'config.js' });
  // the build's own copy of the version (vite.config.mjs define), here as on a fresh page
  globalThis.__BUILT_VERSION__ = globalThis.APP_VERSION;
}

const FILES = ['auth.jsx', 'link.jsx', 'data.jsx', 'components.jsx', 'app.jsx', 'flow.jsx', 'chart.jsx', 'tabs.jsx'];
let server = null;
export async function loadApp({ fresh = false, files = FILES } = {}) {
  if (fresh || !server) {
    await server?.close();
    server = await createServer({
      configFile: false, root: ROOT, logLevel: 'error', appType: 'custom', optimizeDeps: { noDiscovery: true, include: [] },
      server: { middlewareMode: true, hmr: false, ws: false, watch: null },
      resolve: { alias: {
        'react-dom/client': ROOT + 'scripts/app-stubs/react-dom-client.mjs',
        react: ROOT + 'scripts/app-stubs/react.mjs',
        '@supabase/supabase-js': ROOT + 'scripts/app-stubs/supabase-js.mjs',
      } },
    });
  }
  // the text catalog's AccountText too, as the screens import it
  const all = { AccountText: (await server.ssrLoadModule('/supabase/functions/_shared/text.ts')).AccountText };
  for (const f of files) Object.assign(all, await server.ssrLoadModule('/public/' + f));
  return all;
}
export const closeApp = () => server?.close();

// A tab drawn once with its hooks stubbed, the period picker on `period`: every element it makes,
// flat, so a card's props are what it shows (figure-cards-test, figures-across)
export function drawTab(Tab, snap, period = 'today') {
  globalThis.reactStub = { useState: (v) => [v === 'today' ? period : typeof v === 'function' ? v() : v, () => {}], useEffect() {}, useLayoutEffect() {},
    useRef: (v) => ({ current: v }), useMemo: (f) => f(), useCallback: (f) => f };
  globalThis.localStorage = { getItem: () => null, setItem() {} };
  const out = [];
  const walk = (el) => { if (Array.isArray(el)) el.forEach(walk); else if (el?.props) { out.push(el); walk(el.props.children); } };
  try {
    let el = Tab({ snap, today: null, refreshKey: 0, onOpenSettings() {} });
    if (['GridBody', 'GridOff'].includes(el?.type?.name)) el = el.type(el.props);
    walk(el);
  } finally { delete globalThis.reactStub; }
  return out;
}
