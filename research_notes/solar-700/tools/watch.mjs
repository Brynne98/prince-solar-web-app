import { browser, sleep } from './c.mjs';
import fs from 'node:fs';
const AWAY = +process.argv[2] || 180000;
const cycles = [['Live','Solar'],['Solar','Live'],['Home','Grid'],['Grid','Home']];
const obs = fs.readFileSync('obs.js','utf8');
const b = await browser(); const [t0] = await b.tabs();
const ph = await b.page(t0.targetId); await ph.size(390, 844, true); await ph.dark(true);
const dk = await b.newTab('https://app.princesolarhub.co.za/'); await dk.size(1280, 900); await dk.dark(false);
await ph.go('https://app.princesolarhub.co.za/'); await sleep(12000);
const blank = await b.newTab('about:blank');
const log = (...a) => { const l = new Date().toISOString().slice(11,19) + ' ' + a.join(' '); console.log(l); fs.appendFileSync('w1/run.log', l + '\n'); };
for (const [i, [pp, dp]] of cycles.entries()) {
  for (const [p, n] of [[ph, pp], [dk, dp]]) { await b.send('Target.activateTarget', { targetId: p.targetId }); await p.ev(`(${'()=>{' + obs + '}'})(), window._go(${JSON.stringify(n)})`).catch(e=>log('go err',e.message)); }
  await sleep(15000);
  for (const [p, nm] of [[ph,'ph'],[dk,'dk']]) { await b.send('Target.activateTarget', { targetId: p.targetId }); await sleep(800); await p.shot(`w1/c${i}-${nm}-before.png`); fs.writeFileSync(`w1/c${i}-${nm}-before.txt`, await p.ev('document.body.innerText')); await p.ev('window._log.length=0'); }
  log(`cycle ${i} phone=${pp} desk=${dp} away ${AWAY/1000}s`);
  await b.send('Target.activateTarget', { targetId: blank.targetId });
  await sleep(500); for (const p of [ph, dk]) await p.s('Page.setWebLifecycleState', { state: 'frozen' });
  await sleep(AWAY);
  for (const [p, nm] of [[ph,'ph'],[dk,'dk']]) {
    await p.s('Page.setWebLifecycleState', { state: 'active' });
    await b.send('Target.activateTarget', { targetId: p.targetId });
    const t = Date.now();
    for (const ms of [0, 300, 700, 1200, 2000, 3500, 6000, 12000, 25000]) { const w = t + ms - Date.now(); if (w > 0) await sleep(w); await p.shot(`w1/c${i}-${nm}-${String(ms).padStart(5,'0')}.png`); }
    fs.writeFileSync(`w1/c${i}-${nm}-after.txt`, await p.ev('document.body.innerText'));
    fs.writeFileSync(`w1/c${i}-${nm}-log.json`, JSON.stringify(await p.ev('window._log'), null, 0).replace(/\],\[/g, '],\n['));
    log(`cycle ${i} ${nm} back, ${await p.ev('window._log.length')} changes`);
    await b.send('Target.activateTarget', { targetId: blank.targetId });
  }
}
log('done'); b.close();
