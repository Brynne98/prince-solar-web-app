import { browser, sleep } from "/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-ae730d52045decf4/research_notes/solar-700/tools/c.mjs";
import { readFileSync, writeFileSync } from "node:fs";
const S = process.argv[2]; const rename = readFileSync(S + "/rename.js", "utf8");
const b = await browser(9331); const p = (await b.tabs())[0]; const pg = await b.page(p.targetId);
await pg.size(1440, 900, false); await pg.dark(true);
await pg.go("https://app.princesolarhub.co.za/?tab=live&plant=538820"); await sleep(9000);
let gotLive = process.argv[3] === "batt", gotBatt = false; const end = Date.now() + 110 * 60e3;
while (Date.now() < end && !(gotLive && gotBatt)) {
  const st = await pg.ev(`(() => { const t = document.body.innerText; const h = t.match(/\\nHome\\n([\\d.]+)\\s*(k?W)/);
    const w = h ? (+h[1]) * (h[2] === 'kW' ? 1000 : 1) : 0; return { home: w, empty: /Empty in/.test(t), live: /\\nLive\\n/.test(t) || t.includes('Live') }; })()`);
  const now = new Date().toISOString().slice(11, 19);
  if (!gotLive && st.home >= 250) {
    await pg.ev(rename); await sleep(300); await pg.shot(S + "/live3.png"); gotLive = true; console.log(now, "live shot, home", st.home);
    await pg.go("https://app.princesolarhub.co.za/?tab=live&plant=538820"); await sleep(9000);
  } else if (!gotBatt && st.empty) {
    await pg.ev(rename);
    const r = await pg.ev("(()=>{const h=[...document.querySelectorAll('*')].find(e=>e.childElementCount===0&&e.textContent.trim()==='POWER FLOW'||e.textContent.trim()==='Power flow'&&e.childElementCount===0); let c=h; while(c&&c.offsetHeight<300) c=c.parentElement; const x=c.getBoundingClientRect(); return {x:x.left,y:x.top+scrollY,w:x.width,h:x.height}})()");
    const shot = await pg.s("Page.captureScreenshot", { format: "png", clip: { x: r.x, y: r.y, width: r.w, height: r.h, scale: 1280 / r.w }, captureBeyondViewport: true });
    writeFileSync(S + "/batt3.png", Buffer.from(shot.data, "base64")); gotBatt = true; console.log(now, "battery shot", JSON.stringify(r));
    await pg.go("https://app.princesolarhub.co.za/?tab=live&plant=538820"); await sleep(9000);
  } else console.log(now, JSON.stringify(st));
  await sleep(60e3);
}
b.close(); process.exit(0);
