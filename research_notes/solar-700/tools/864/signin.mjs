import { browser, sleep } from "/Users/brynneprince/.t3/worktrees/prince-solar-web-app/t3-solar-700-redesign-2-ae730d52045decf4/research_notes/solar-700/tools/c.mjs";
import { execSync } from "node:child_process";
const keys = JSON.parse(execSync("supabase projects api-keys --project-ref pmakzojwhouamawgszrc --reveal -o json 2>/dev/null"));
const K = keys.find((k) => k.type === "secret").api_key;
const r = await fetch("https://pmakzojwhouamawgszrc.supabase.co/auth/v1/admin/generate_link", { method: "POST",
  headers: { apikey: K, Authorization: "Bearer " + K, "content-type": "application/json" },
  body: JSON.stringify({ type: "magiclink", email: process.env.SHOT_EMAIL, options: { redirect_to: "https://app.princesolarhub.co.za/" } }) });
const j = await r.json(); const link = j.action_link || j.properties?.action_link;
if (!link) { console.log("no link", r.status); process.exit(1); }
const b = await browser(9331); const p = (await b.tabs())[0]; const pg = await b.page(p.targetId);
await pg.size(1280, 800, false); await pg.dark(true); await pg.go(link); await sleep(8000);
console.log("at", (await pg.ev("location.host + location.pathname")), "signed", await pg.ev("!!document.querySelector('.sidebar, nav, [class*=side]')"));
b.close(); process.exit(0);
