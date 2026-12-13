// tiny CDP client over the browser socket, flattened sessions
export async function browser(port = 9327) {
  const v = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
  const ws = new WebSocket(v.webSocketDebuggerUrl);
  await new Promise(r => ws.addEventListener('open', r, { once: true }));
  let id = 0; const wait = new Map(); const evs = [];
  ws.addEventListener('message', m => { const d = JSON.parse(m.data); if (d.id && wait.has(d.id)) { const [ok, no] = wait.get(d.id); wait.delete(d.id); d.error ? no(new Error(JSON.stringify(d.error))) : ok(d.result); } else evs.forEach(f => f(d)); });
  const send = (method, params = {}, sessionId) => new Promise((ok, no) => { const i = ++id; wait.set(i, [ok, no]); ws.send(JSON.stringify({ id: i, method, params, sessionId })); });
  const on = f => evs.push(f);
  async function page(targetId) {
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    const s = (m, p) => send(m, p, sessionId);
    await s('Page.enable'); await s('Runtime.enable');
    return {
      targetId, sessionId, s,
      ev: async (expr) => { const r = await s('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }); if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text); return r.result.value; },
      shot: async (file) => { const r = await s('Page.captureScreenshot', { format: 'png' }); (await import('node:fs')).writeFileSync(file, Buffer.from(r.data, 'base64')); },
      size: (w, h, mobile) => s('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: mobile ? 2 : 1, mobile: !!mobile }),
      dark: (on) => s('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: on ? 'dark' : 'light' }] }),
      go: (url) => s('Page.navigate', { url }),
    };
  }
  async function newTab(url = 'about:blank') { const { targetId } = await send('Target.createTarget', { url }); return page(targetId); }
  async function tabs() { return (await send('Target.getTargets')).targetInfos.filter(t => t.type === 'page'); }
  return { ws, send, on, page, newTab, tabs, close: () => ws.close() };
}
export const sleep = ms => new Promise(r => setTimeout(r, ms));
