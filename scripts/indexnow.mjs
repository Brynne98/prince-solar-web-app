// IndexNow ping (SOLAR-860): tells Bing, Yandex and the others which pages to fetch again.
// The key is public by design: public/<key>.txt holds it so the engines can check we own the site.
// Run by scripts/release.mjs after the live checks; a failure is a warning, never a stop.
import fs from 'node:fs';

export const HOST = 'princesolarhub.co.za';
export const KEY = '3a78210578220569d65f869394ad155b';
export const ENDPOINT = 'https://api.indexnow.org/indexnow';

export function indexNowBody(sitemapXml) {
  const urlList = [...sitemapXml.matchAll(/<loc>([^<]+)<\/loc>/g)].map((m) => m[1].trim());
  return { host: HOST, key: KEY, keyLocation: `https://${HOST}/${KEY}.txt`, urlList };
}

// 200 or 202 is accepted. Returns one line for the release log.
export async function pingIndexNow(sitemapPath, send = fetch) {
  try {
    const body = indexNowBody(fs.readFileSync(sitemapPath, 'utf8'));
    const r = await send(ENDPOINT, { method: 'POST', headers: { 'Content-Type': 'application/json; charset=utf-8' }, body: JSON.stringify(body), signal: AbortSignal.timeout(15_000) });
    return `IndexNow: ${[200, 202].includes(r.status) ? 'sent' : 'REFUSED'} ${r.status}, ${body.urlList.length} urls`;
  } catch (e) {
    return `IndexNow: not sent (${String(e?.message ?? e).replace(/\s+/g, ' ').slice(0, 120)})`;
  }
}
